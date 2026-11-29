import Darwin
import Foundation
import IsoMacProtocol
import Virtualization

/// What the helper link needs from the sandbox's records.
package protocol MacEnrollmentStore: Sendable {
  var isEnrolled: Bool { get }
  var helperKey: HelperKey? { get }
  var authorizedKey: String { get }
  var network: HelperNetwork { get }
  /// Persist a completed enrollment: the helper key and the SSH host key pin.
  func saveEnrollment(key: HelperKey, sshHostKey: String) throws
  func markMismatch(_ reason: String)
}

/// The host side of the helper channel (Gate I), on vsock port 7801.
/// The host speaks first; a connection becomes active only after it authenticates (or enrolls a
/// fresh clone), and an unauthenticated one never replaces the active one.
package final class MacHelperLink: NSObject, VZVirtioSocketListenerDelegate, @unchecked Sendable {
  private let store: any MacEnrollmentStore
  private let log: @Sendable (String) -> Void
  private let lock = NSLock()
  private var pending = 0
  private var nextID = 0
  private var activeID = 0
  private var writeFD: Int32 = -1
  /// The active connection's reader, shut down when it is replaced.
  private var readFD: Int32 = -1
  private var connection: AnyObject?
  private var _guestBoot: String?
  private var _guestBuild: String?
  private var _generation = 0
  /// One request at a time on the active connection; its reply lands here.
  private let requestLock = NSLock()
  private var replySlot: HelperMessage?
  /// The id of the request awaiting a reply.
  private var outstanding = 0
  private var lastRequest = 0
  private let replySignal = DispatchSemaphore(value: 0)
  /// The one thread applying the network; `again` when a connection became
  /// active during its current pass.
  private enum NetworkApply { case idle, applying, again }
  private var networkApply = NetworkApply.idle

  /// Run on the network thread after each network request.
  private let onActive: (@Sendable () -> Void)?
  /// How long one network request waits for its ack.
  private let networkTimeout: TimeInterval

  package init(
    store: any MacEnrollmentStore, log: @escaping @Sendable (String) -> Void,
    onActive: (@Sendable () -> Void)? = nil, networkTimeout: TimeInterval = 30
  ) {
    self.store = store
    self.log = log
    self.onActive = onActive
    self.networkTimeout = networkTimeout
  }

  package var guestBoot: String? { lock.withLock { _guestBoot } }
  package var guestBuild: String? { lock.withLock { _guestBuild } }
  /// Bumps on every accepted hello and every loss of the active connection.
  package var generation: Int { lock.withLock { _generation } }
  package var isConnected: Bool { lock.withLock { activeID != 0 } }

  // MARK: requests on the active connection

  private func request(_ m: HelperMessage, timeout: TimeInterval) -> HelperMessage? {
    // The wait for an earlier request counts against this one's deadline: a
    // guest that answers nothing delays a caller by `timeout`, not by the
    // length of the queue.
    let entered = Date()
    guard requestLock.lock(before: entered.addingTimeInterval(timeout)) else { return nil }
    defer { requestLock.unlock() }
    let timeout = max(0, timeout - Date().timeIntervalSince(entered))
    // A reply that arrived after an earlier request timed out must not
    // answer this one.
    while replySignal.wait(timeout: .now()) == .success {}
    // Written outside `lock`: a guest that stops reading must not stall the
    // owner's other readers of this link.
    var numbered = m
    let (fd, connectionID): (Int32, Int) = lock.withLock {
      replySlot = nil
      lastRequest = lastRequest == Int(Int32.max) ? 1 : lastRequest + 1
      outstanding = lastRequest
      numbered.id = lastRequest
      return (writeFD >= 0 ? dup(writeFD) : -1, activeID)
    }
    // One deadline covers the write and the reply: a guest that stops
    // reading its end makes the write time out, which counts as no reply.
    let deadline = DispatchTime.now() + timeout
    let writeDeadline = ContinuousClock.now + .seconds(timeout)
    guard fd >= 0 else { return nil }
    let sent = BoundedWrite.all(fd, Array(numbered.encodedLine()), deadline: writeDeadline)
    close(fd)
    guard sent else {
      // A partly written line would corrupt the stream: drop the connection.
      // Its reader then ends and clears the active link; the helper reconnects and authenticates
      // again.
      lock.withLock {
        outstanding = 0
        if activeID == connectionID, readFD >= 0 { shutdown(readFD, SHUT_RDWR) }
      }
      log("helper request not sent within \(timeout)s; dropping the connection")
      return nil
    }
    // A signal left by a reply that raced the reset above finds the slot
    // empty: keep waiting for this request's own reply.
    while replySignal.wait(timeout: deadline) == .success {
      if let reply = lock.withLock({ replySlot }) { return reply }
    }
    lock.withLock { outstanding = 0 }
    return nil
  }

  /// Ask the guest to shut itself down; true if it acknowledged.
  package func requestShutdown(timeout: TimeInterval = 10) -> Bool {
    request(HelperMessage(type: .shutdown), timeout: timeout)?.type == .ack
  }

  /// The guest's current SSH host key, which must equal the pin.
  package func status() -> HelperMessage? {
    request(HelperMessage(type: .status), timeout: 10)
  }

  /// The guest's Core AI compute kinds and delegate flag; nil when it did
  /// not answer with a `coreai_status_reply`.
  package func coreAIStatus() -> MacCoreAIProbe? {
    guard let r = request(HelperMessage(type: .coreAIStatus), timeout: 10),
      r.type == .coreAIStatusReply, let kinds = r.availableKinds
    else { return nil }
    return MacCoreAIProbe(
      availableKinds: kinds, delegateEnabled: r.delegateEnabled == true, guestBoot: guestBoot)
  }

  // MARK: listener

  package func listener(
    _ listener: VZVirtioSocketListener, shouldAcceptNewConnection conn: VZVirtioSocketConnection,
    from device: VZVirtioSocketDevice
  ) -> Bool {
    // The listener contract: keep the accepted connection alive while in use.
    accept(fd: dup(conn.fileDescriptor), retaining: conn)
  }

  /// Takes ownership of `fd` (a connected stream) and runs the protocol on it in
  /// its own thread.
  /// False when too many connections are pending; the caller then refuses and `fd` is closed.
  /// `retaining` is kept alive with the active connection.
  @discardableResult
  package func accept(fd: Int32, retaining object: AnyObject?) -> Bool {
    let id: Int? = lock.withLock {
      guard pending < HelperProtocol.maxPending else { return nil }
      pending += 1
      nextID += 1
      return nextID
    }
    guard let id else {
      reject("too many pending connections")
      close(fd)
      return false
    }
    // A peer that went away must not kill the owner on our next write.
    var one: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    nonisolated(unsafe) let object = object
    Thread.detachNewThread { [self] in
      guard let reader = handshake(fd: fd, id: id, retaining: object) else {
        lock.withLock { pending -= 1 }
        close(fd)
        return
      }
      serve(fd: fd, id: id, reader: reader)
    }
    return true
  }

  package var pendingCount: Int { lock.withLock { pending } }

  private var rejections = RejectionBudget()

  /// Logs a rejection, within the budget: a guest must not be able to grow
  /// the host log without bound by reconnecting.
  private func reject(_ why: String) {
    let (emit, suppressed) = lock.withLock { rejections.admit() }
    if suppressed > 0 { log("helper rejections: \(suppressed) more not logged") }
    if emit { log("helper rejected: \(GuestText.printable(why))") }
  }

  private func send(_ fd: Int32, _ m: HelperMessage) -> Bool {
    BoundedWrite.all(
      fd, Array(m.encodedLine()),
      deadline: ContinuousClock.now + .seconds(HelperProtocol.helloDeadline))
  }

  /// Challenge, hello, and (first boot) enrollment. Returns the connection's
  /// reader when it became the active one, nil otherwise.
  private func handshake(fd: Int32, id: Int, retaining object: AnyObject?) -> LineReader? {
    var tv = timeval(tv_sec: Int(HelperProtocol.helloDeadline), tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    let deadline = Date().addingTimeInterval(HelperProtocol.helloDeadline)
    let nonce = HelperProtocol.randomHex(bytes: 16)
    var challenge = HelperMessage(type: .challenge)
    challenge.nonce = nonce
    guard send(fd, challenge) else { return nil }
    var reader = LineReader(fd: fd)
    guard case .line(let line) = reader.next(deadline: deadline) else {
      reject("no hello before the deadline")
      return nil
    }
    guard case .success(let hello) = HelperMessage.parse(line), let boot = hello.boot else {
      reject("malformed hello")
      return nil
    }
    switch Handshake.decide(
      hostEnrolled: store.isEnrolled, hostKey: store.helperKey, hello: hello, nonce: nonce)
    {
    case .reject(let why):
      reject("\(why)")
      return nil
    case .enroll:
      let key = HelperKey.random()
      var enroll = HelperMessage(type: .enroll)
      enroll.key = key.hex
      enroll.authorizedKey = store.authorizedKey
      guard send(fd, enroll) else { return nil }
      // ssh-keygen in the guest may take a while on first boot.
      tv = timeval(tv_sec: 120, tv_usec: 0)
      setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
      guard case .line(let replyLine) = reader.next(deadline: Date().addingTimeInterval(120)),
        case .success(let reply) = HelperMessage.parse(replyLine)
      else {
        reject("enrollment failed: no reply")
        return nil
      }
      switch Handshake.verifyEnrolled(reply, key: key, nonce: nonce, boot: boot) {
      case .failure(let e):
        reject("enrollment failed: \(e)")
        return nil
      case .success(let pin):
        do {
          try store.saveEnrollment(key: key, sshHostKey: pin)
          log("helper enrolled; ssh host key pinned")
        } catch {
          log("helper enrollment not saved: \(error)")
          return nil
        }
      }
    case .authenticated:
      break
    }
    // Active from here: this connection replaces any earlier one.
    tv = timeval(tv_sec: 0, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    let wfd = dup(fd)
    lock.withLock {
      if writeFD >= 0 { close(writeFD) }
      // End the replaced connection's reader (and its thread) too.
      if readFD >= 0 { shutdown(readFD, SHUT_RDWR) }
      writeFD = wfd
      readFD = fd
      connection = object
      activeID = id
      _guestBoot = boot
      _guestBuild = hello.build
      _generation += 1
      pending -= 1
    }
    log(
      "helper connected boot=\(GuestText.printable(boot)) build=\(GuestText.printable(hello.build ?? "?"))"
    )
    // Apply the static network every boot; the reader loop collects the ack.
    applyNetwork()
    return reader
  }

  /// Sends the network request for the connection that is active now, on one
  /// thread however often the guest reconnects: a connection made while a
  /// request is in flight is served by the same thread's next pass.
  private func applyNetwork() {
    let start = lock.withLock { () -> Bool in
      defer { networkApply = networkApply == .idle ? .applying : .again }
      return networkApply == .idle
    }
    guard start else { return }
    Thread.detachNewThread { [self] in
      repeat {
        var net = HelperMessage(type: .network)
        net.network = store.network
        let r = request(net, timeout: networkTimeout)
        log(
          "helper network \(r?.type == .ack ? "applied" : "failed: \(GuestText.printable(String((r?.message ?? "no reply").prefix(200))))")"
        )
        onActive?()
      } while lock.withLock({ () -> Bool in
        let again = networkApply == .again
        networkApply = again ? .applying : .idle
        return again
      })
    }
  }

  /// Reads replies on the active connection until it closes.
  private func serve(fd: Int32, id: Int, reader: LineReader) {
    var reader = reader
    while case .line(let line) = reader.next() {
      guard case .success(let m) = HelperMessage.parse(line),
        [.ack, .error, .statusReply, .coreAIStatusReply].contains(m.type)
      else {
        log("helper sent an unexpected message; closing")
        break
      }
      // Only the active connection answers requests: a late reply from a
      // superseded one must not answer a request made on its replacement.
      // A numbered reply answers only the request with that number.
      let current = lock.withLock { () -> Bool? in
        guard activeID == id else { return nil }
        if let rid = m.id, rid != outstanding { return false }
        replySlot = m
        return true
      }
      guard let current else { break }
      if current { replySignal.signal() }
    }
    // Forget the descriptor before closing it: once closed, its number can
    // be reused by a new connection, which activation must not shut down.
    let wasActive = lock.withLock { () -> Bool in
      guard activeID == id else { return false }
      activeID = 0
      readFD = -1
      _guestBoot = nil
      _generation += 1
      if writeFD >= 0 { close(writeFD) }
      writeFD = -1
      connection = nil
      return true
    }
    close(fd)
    if wasActive { log("helper disconnected") }
  }
}

/// Writes to a descriptor whose peer may stop reading, without blocking past a
/// deadline.
/// Each write polls for writability, then writes at most `chunk` bytes (no more than the send low-
/// water mark, so it cannot block). Darwin ignores `MSG_DONTWAIT` on Unix stream sockets, and
/// `O_NONBLOCK` would change the mode of a `dup`-shared descriptor its reader uses; a caller with a
/// non-blocking descriptor may pass a larger `chunk`.
package enum BoundedWrite {
  static let chunk = 512

  /// True when every byte was written before `deadline`; false on timeout,
  /// error, or a closed peer. A partial write is not undone.
  package static func all(
    _ fd: Int32, _ bytes: [UInt8], deadline: ContinuousClock.Instant,
    chunk: Int = BoundedWrite.chunk
  ) -> Bool {
    var offset = 0
    while offset < bytes.count {
      let remaining = deadline - .now
      guard remaining > .zero else { return false }
      let (seconds, attoseconds) = remaining.components
      let millis = Int32(clamping: seconds * 1000 + attoseconds / 1_000_000_000_000_000 + 1)
      var ready = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
      let polled = poll(&ready, 1, millis)
      if polled < 0 {
        if errno == EINTR { continue }
        return false
      }
      guard polled > 0 else { return false }
      guard ready.revents & Int16(POLLERR | POLLHUP | POLLNVAL) == 0 else { return false }
      let written = bytes.withUnsafeBytes { raw -> Int in
        guard let base = raw.baseAddress else { return -1 }
        return write(fd, base + offset, min(chunk, raw.count - offset))
      }
      if written < 0 {
        if errno == EINTR || errno == EAGAIN { continue }
        return false
      }
      offset += written
    }
    return true
  }

  /// Bytes per write of ``allNonBlocking(_:_:deadline:)``: a guest computer-use frame is megabytes,
  /// which 512-byte writes take thousands of system calls to send.
  package static let replyChunk = 64 * 1024

  /// `all` in ``replyChunk`` writes, with `fd` non-blocking for the call so that a write larger
  /// than the free buffer cannot block past `deadline`. For a descriptor no other thread uses
  /// meanwhile: its mode is restored before return, for this thread's next blocking read, and a
  /// failure to restore it is a failure.
  package static func allNonBlocking(
    _ fd: Int32, _ bytes: [UInt8], deadline: ContinuousClock.Instant
  ) -> Bool {
    let flags = fcntl(fd, F_GETFL)
    guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else { return false }
    let sent = all(fd, bytes, deadline: deadline, chunk: replyChunk)
    let restored = fcntl(fd, F_SETFL, flags) == 0
    return sent && restored
  }
}
