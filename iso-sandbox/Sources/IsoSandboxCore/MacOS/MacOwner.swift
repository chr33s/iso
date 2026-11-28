import AppKit
import Containerization
import ContainerizationExtras
import Foundation
import IsoMacProtocol
import Synchronization
import Virtualization

/// Control protocol of a macOS owner (same socket conventions as Linux
/// owners: 0600, owning uid only, one request per connection).
package struct MacControlRequest: Codable, Sendable {
  package enum Op: String, Codable, Sendable {
    case ping, inspect, status, stop
    case cuSession = "cu-session"
    case cuFrame = "cu-frame"
    case cuAct = "cu-act"
    case cuHold = "cu-hold"
    case cuRelease = "cu-release"
    case cuWait = "cu-wait"
    /// Start the live view (or return the running one's URL) and stop it.
    case cuStream = "cu-stream"
    case cuStreamStop = "cu-stream-stop"
  }
  package var op: Op
  package var session: String? = nil
  package var action: CUActionRequest? = nil
  package var basedOnFrame: String? = nil
  /// `cu-hold`: how long, in seconds.
  package var seconds: Int? = nil
  /// `cu-wait`: the same fields as the guest's `wait`.
  package var since: UInt64? = nil
  package var idleMs: Int? = nil
  package var timeoutMs: Int? = nil
  package var until: GuestCUWaitUntil? = nil
  package var region: GuestCURegion? = nil

  package init(
    op: Op, session: String? = nil, action: CUActionRequest? = nil, basedOnFrame: String? = nil,
    seconds: Int? = nil
  ) {
    self.op = op
    self.session = session
    self.action = action
    self.basedOnFrame = basedOnFrame
    self.seconds = seconds
  }

  package var wait: GuestCUWaitFields {
    GuestCUWaitFields(
      since: since, idleMs: idleMs, timeoutMs: timeoutMs, until: until, region: region)
  }

  /// Who answers this request: the owner itself, or the computer-use
  /// service both guest families share.
  package enum Route: Sendable {
    case owner(OwnerOp)
    case computerUse(CURequest)
  }
  package enum OwnerOp: Sendable { case ping, inspect, status, stop }

  package var route: Route {
    switch op {
    case .ping: .owner(.ping)
    case .inspect: .owner(.inspect)
    case .status: .owner(.status)
    case .stop: .owner(.stop)
    case .cuSession: .computerUse(CURequest(.session, self))
    case .cuFrame: .computerUse(CURequest(.frame, self))
    case .cuAct: .computerUse(CURequest(.act, self))
    case .cuHold: .computerUse(CURequest(.hold, self))
    case .cuRelease: .computerUse(CURequest(.release, self))
    case .cuWait: .computerUse(CURequest(.wait, self))
    case .cuStream: .computerUse(CURequest(.stream, self))
    case .cuStreamStop: .computerUse(CURequest(.streamStop, self))
    }
  }
}

/// A computer-use request: a ``MacControlRequest`` whose operation is one
/// ``CUService`` answers.
/// Made only by ``MacControlRequest/route``, so an owner operation (`stop`, `inspect`) cannot reach
/// the service.
package struct CURequest: Sendable {
  package enum Op: Sendable, CaseIterable {
    case session, frame, act, hold, release, wait, stream, streamStop
  }
  package let op: Op
  package let fields: MacControlRequest

  fileprivate init(_ op: Op, _ fields: MacControlRequest) {
    self.op = op
    self.fields = fields
  }
}

package struct MacStatus: Codable, Sendable {
  package var vmState: String
  package var vmInstance: String
  package var bootId: String
  package var enrollment: MacEnrollment
  package var helperConnected: Bool
  package var guestBoot: String?
  package var guestBuild: String?
  /// Bumps on every accepted hello and every loss of the active connection.
  package var helperGeneration: Int
  package var sshHostKey: String?
  /// Whether the guest just reported that same key over the authenticated channel.
  package var sshHostKeyConfirmed: Bool
  package var ipv4: String
  package var topology: String
  package var guestComputerUse: MacGuestCUCounters? = nil
  /// The guest's last Core AI report; nil when Core AI is off or the guest
  /// has not answered yet.
  package var coreAI: MacCoreAIProbe? = nil
  package var liveView: MacLiveViewCounters? = nil
}

/// What the guest helper reported for `coreai_status`. Guest-authored: the
/// protocol bounds the kinds; nothing here is trusted beyond display and audit.
package struct MacCoreAIProbe: Codable, Equatable, Sendable {
  package var availableKinds: [String]
  package var delegateEnabled: Bool
  /// The guest boot that answered.
  package var guestBoot: String?
}

/// The latest Core AI probe result. The helper link probes on every
/// authenticated connection, so a guest reboot gets a fresh report.
final class MacCoreAIProbeBox: @unchecked Sendable {
  private let lock = NSLock()
  private var value: MacCoreAIProbe?
  weak var link: MacHelperLink?

  var current: MacCoreAIProbe? { lock.withLock { value } }

  /// The guest's paravirtual drivers can register after its helper
  /// connects: a report short of `expecting` is retried this often.
  static let retries = 12
  static let retryInterval: TimeInterval = 5

  /// Runs on the helper link's network thread, until the report covers
  /// `expecting`, the retries run out, or the guest boot changes. A helper
  /// that reconnects meanwhile has its network applied after this returns.
  func probe(expecting: [MacAccelerator], log: (String) -> Void) {
    guard let link else { return }
    let boot = link.guestBoot
    let wanted = expecting.map { $0 == .neuralEngine ? "neuralEngine" : $0.rawValue }
    for attempt in 0...Self.retries {
      if attempt > 0 { Thread.sleep(forTimeInterval: Self.retryInterval) }
      guard link.guestBoot == boot else { return }
      let probe = link.coreAIStatus()
      lock.withLock { value = probe }
      log(
        "core ai probe: \(probe.map { "kinds \($0.availableKinds) delegate \($0.delegateEnabled)" } ?? "no reply")"
      )
      if let probe, probe.delegateEnabled, wanted.allSatisfy(probe.availableKinds.contains) {
        return
      }
    }
  }
}

private func ownerLogLine(_ s: String) { MacOwner.log(s) }

package struct MacFrameInfo: Codable, Sendable {
  package var frameId: String
  package var seq: Int
  package var width: Int
  package var height: Int
  package var bootId: String
  package var guestBoot: String
  package var vmInstance: String
  package var sha256: String
  package var timestamp: Date
  package var png: Data
  /// Nil from an owner that predates screen sync.
  package var damageSeq: UInt64? = nil
}

package struct MacControlResponse: Codable, Sendable {
  package var ok: Bool
  package var error: String? = nil
  package var inspect: MacEffectiveConfig? = nil
  package var status: MacStatus? = nil
  package var session: String? = nil
  package var binding: CUBinding? = nil
  package var frame: MacFrameInfo? = nil
  /// Input events handed to the view. Submission, not proof of delivery.
  package var submitted: Int? = nil
  /// For a refused computer-use request: why, and for `cu-act` whether it
  /// was refused before any input was sent.
  package var refusal: CURefusal? = nil
  package var beforeInput: Bool? = nil
  /// `cu-hold` and `cu-release`: who drives the display afterwards.
  package var controller: GuestCUController? = nil
  package var holdRemainingSeconds: Int? = nil
  /// `cu-frame`, `cu-act` and `cu-wait`: the display's damage sequence.
  package var damageSeq: UInt64? = nil
  package var wait: GuestCUWaitResult? = nil
  /// `cu-stream`: the viewer URL, with the stream token in its fragment.
  /// Sent only over the 0600 control socket; never logged.
  package var streamURL: String? = nil
  package var stopPath: String? = nil

  package init(ok: Bool, error: String? = nil) {
    self.ok = ok
    self.error = error
  }
}

final class MacRecordStore: MacEnrollmentStore, @unchecked Sendable {
  let paths: MacSandboxPaths
  let net: HelperNetwork
  private let lock = NSLock()
  private var record: MacSandboxRecord

  init(paths: MacSandboxPaths, record: MacSandboxRecord, network: HelperNetwork) {
    self.paths = paths
    self.record = record
    self.net = network
  }

  var current: MacSandboxRecord { lock.withLock { record } }
  var isEnrolled: Bool { lock.withLock { record.enrollment == .enrolled } }
  var helperKey: HelperKey? {
    (try? String(contentsOf: paths.helperKey, encoding: .utf8)).flatMap { HelperKey(hex: $0) }
  }
  var authorizedKey: String { lock.withLock { record.authorizedKey } }
  var network: HelperNetwork { net }

  func saveEnrollment(key: HelperKey, sshHostKey: String) throws {
    try lock.withLock {
      guard record.enrollment == .pending else { throw SandboxError("already enrolled") }
      try writeOwnerOnly(paths.helperKey, key.hex + "\n")
      try writeOwnerOnly(paths.sshHostKey, sshHostKey + "\n")
      // Disk first: memory says enrolled only once the record does.
      var updated = record
      updated.enrollment = .enrolled
      try paths.save(updated)
      record = updated
    }
  }

  func markMismatch(_ reason: String) {
    lock.withLock {
      record.enrollment = .identityMismatch
      do {
        try paths.save(record)
      } catch {
        // Memory still refuses this boot; the next boot would not know.
        MacOwner.log("identity mismatch not saved: \(error)")
      }
    }
  }
}

func writeOwnerOnly(_ url: URL, _ text: String) throws {
  let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).tmp")
  let fd = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o600)
  guard fd >= 0 else { throw SandboxError("open \(tmp.path): errno \(errno)") }
  let bytes = Array(text.utf8)
  let ok = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) == $0.count }
  fsync(fd)
  close(fd)
  guard ok, rename(tmp.path, url.path) == 0 else {
    unlink(tmp.path)
    throw SandboxError("write \(url.path) failed")
  }
}

package enum MacOwner {
  static func log(_ message: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
    FileHandle.standardError.write(Data(line.utf8))
  }

  /// Owns one macOS VM until it stops; never returns normally (the process
  /// exits when the VM stops). Runs the AppKit main loop on the main thread.
  @MainActor
  package static func run(root: SandboxRoot, id: SandboxID) throws -> Never {
    let paths = root.macSandbox(id)
    signal(SIGPIPE, SIG_IGN)
    // Held (never closed) for the owner's life; the kernel releases it at exit.
    _ = try claim(paths)
    try? FileManager.default.removeItem(at: paths.live)
    var record = try paths.loadRecord()
    guard record.enrollment != .identityMismatch else {
      throw SandboxError("\(id) has an identity mismatch; recreate it")
    }
    if let expiresAt = record.expiresAt, expiresAt <= Date() {
      log("session expired at \(expiresAt); not booting")
      exit(0)
    }
    // The template must still exist: its hardware model is read below.
    _ = try root.macTemplate(record.template).load()
    // After the previous owner was killed, its VM service can outlive it briefly,
    // holding the disk images; booting before they are released fails ("Failed to
    // lock auxiliary storage").
    // Its vmnet network can persist longer, in which case the sandbox moves to another subnet.
    try awaitImagesReleased([paths.aux, paths.disk], timeout: 120)
    var network = try makeNetwork(root: root, paths: paths, record: &record)
    guard let iface = try network.createInterface(id.rawValue) as? VmnetNetwork.Interface else {
      throw SandboxError("vmnet returned no interface")
    }
    let device = try iface.device()
    guard let mac = VZMACAddress(string: record.macAddress) else {
      throw SandboxError("bad MAC address \(record.macAddress)")
    }
    device.macAddress = mac
    let address = iface.ipv4Address.address.description
    let helperNet = HelperNetwork(
      address: address, prefix: Int(iface.ipv4Address.prefix.length),
      gateway: iface.ipv4Gateway?.description ?? record.gateway,
      dns: record.network == .shared ? [iface.ipv4Gateway?.description ?? record.gateway] : [])

    // Core AI: the template must carry the guest flag, and the host must be able
    // to load the private entitlement, before any VM is built.
    // The Core AI build reports the host's state on every boot, so the audit shows the weakened
    // window even for sandboxes without Core AI.
    var hostSecurity = MacAccelerators.compiledIn ? MacHostSecurity.current() : nil
    if let coreAI = record.coreAI {
      guard try root.macTemplate(record.template).load().hasCoreAIFeatureFlag else {
        throw SandboxError("template \(record.template) has no Core AI feature flag")
      }
      let read = hostSecurity ?? MacHostSecurity.current()
      let report = try MacHostSecurity.preflight(report: { read })
      hostSecurity = report
      log(
        "host security reduced (\(report.detail)); attaching Core AI accelerators \(coreAI.accelerators.map(\.rawValue))"
      )
    }
    let config = try MacConfig.make(
      hardwareModel: try MacConfig.hardwareModel(root.macTemplate(record.template).hardwareModel),
      machineIdentifier: try MacConfig.machineIdentifier(paths.machineID), aux: paths.aux,
      disk: paths.disk, cpus: record.cpus, memoryBytes: record.memoryBytes, network: device,
      accelerators: record.coreAI?.accelerators ?? [])

    // Held (never closed) for the owner's life, like the claim.
    _ = VMLease.hold(
      sandbox: id.rawValue, guestOS: "macos", cpus: record.cpus, memoryBytes: record.memoryBytes)
    let store = MacRecordStore(paths: paths, record: record, network: helperNet)
    let coreAIProbe = MacCoreAIProbeBox()
    var onActive: (@Sendable () -> Void)?
    if let coreAI = record.coreAI {
      onActive = { @Sendable in coreAIProbe.probe(expecting: coreAI.accelerators, log: ownerLogLine)
      }
    }
    let link = MacHelperLink(store: store, log: { log($0) }, onActive: onActive)
    coreAIProbe.link = link
    let reportedProbe = record.coreAI == nil ? nil : coreAIProbe
    let controlPath = paths.control
    let livePath = paths.live
    let ownerLog: @Sendable (String) -> Void = { log($0) }
    let bootId = makeBootID()
    let counts = BootCountsRecorder(url: paths.bootCounts, bootId: bootId, log: ownerLog)
    let vm = MacVM(configuration: config, label: id.rawValue, log: ownerLog) { reason in
      log("vm stopped: \(reason); owner exiting")
      // A guest poweroff is no stop request: its last counts are written
      // here, within the delay below.
      Task { @MainActor in counts.record() }
      try? FileManager.default.removeItem(at: livePath)
      // The vmnet network lives in this process and ends with it.
      // A short delay lets an in-flight `stop` reply reach its caller; the exit is clean, so
      // launchd does not restart the owner.
      DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
        unlink(controlPath.path)
        exit(0)
      }
    }
    vm.setSocketListener(link, port: HelperProtocol.port)

    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    guard let adaptor = vm.makeViewAdaptor() else { throw SandboxError("no view adaptor") }
    let screen = VMScreen(adaptor: adaptor, capture: .viewCache) {
      guard let guestBoot = link.guestBoot, store.current.enrollment == .enrolled else {
        return nil
      }
      return CUBinding(
        bootId: bootId, vmInstance: vm.instance, guestBoot: guestBoot,
        helperGeneration: link.generation, width: MacDisplay.width, height: MacDisplay.height)
    }
    // Guest-driven computer use: only for sandboxes created with it, and
    // before the effective configuration is read, which reports it.
    let guestLink = record.guestComputerUse.map { guestCU in
      MacGuestCULink(frameRate: guestCU.frameRate, log: ownerLog) { request in
        await MacGuestCULink.serve(request, screen: screen)
      }
    }
    if let guestLink { vm.setSocketListener(guestLink, port: GuestCUProtocol.port) }
    // Off until `cu stream` asks for it.
    let liveView = LiveViewSession(screen: screen, log: ownerLog)
    let effective = MacEffectiveConfig.from(
      config, record: record, vsockPorts: vm.listenerPorts, topology: screen.topology,
      hostSecurity: hostSecurity)

    counts.counts = {
      DesktopStatus(
        guest: guestLink?.counters, preemptions: screen.preemptions, liveView: liveView.counters)
    }
    let endLiveView: @Sendable () async -> Void = {
      await liveView.stop()
      await counts.record()
    }
    // The last resort, as a Linux owner's: the stop sequence did not end the VM
    // in time.
    // Exiting this process ends the VM; a clean exit is not restarted by launchd.
    let forceExit: @Sendable () -> Void = {
      log("vm did not stop: exiting the owner to end the VM")
      try? FileManager.default.removeItem(at: livePath)
      unlink(controlPath.path)
      _exit(0)
    }
    let stopper = MacStopper(vm: vm, link: link, beforeStop: endLiveView, forceExit: forceExit)
    Task { @MainActor in
      do {
        try await vm.start()
      } catch {
        try? Data("\(error)".utf8).write(to: paths.ownerFailed, options: .atomic)
        log("start failed: \(error)")
        exit(0)
      }
      let live = MacLiveState(pid: getpid(), startedAt: Date(), bootId: bootId, ipv4: address)
      try? JSONEncoder.pretty.encode(live).write(to: paths.live, options: .atomic)
      log("started pid=\(live.pid) ipv4=\(address) instance=\(vm.instance)")
      // After live.json: until then `inspect` would take this boot's counts
      // for an ended boot's.
      counts.recordPeriodically()
      // A stop or expiry that arrived while starting runs now.
      await stopper.started()
    }
    if let expiresAt = record.expiresAt {
      Task {
        while Date() < expiresAt {
          try? await Task.sleep(for: .seconds(min(30, max(1, expiresAt.timeIntervalSinceNow))))
        }
        log("session expired at \(expiresAt): stopping")
        _ = await stopper.stop()
      }
      // The task above needs the concurrency pool. This thread does not: if
      // the stop has not ended the owner by the time its own grace has
      // passed, the session still ends.
      ExitTimer.fire(at: expiresAt, after: MacStopper.exitGraceSeconds + 30) {
        log("session expired at \(expiresAt) and the owner is still running")
        forceExit()
      }
    }
    for sig in [SIGTERM, SIGINT] {
      signal(sig, SIG_IGN)
      let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
      src.setEventHandler {
        log("signal \(sig): stopping")
        Task { _ = await stopper.stop() }
      }
      src.resume()
      signalSources.append(src)
    }

    try ControlSocket.serveJSON(at: paths.control) {
      (req: MacControlRequest) async -> MacControlResponse in
      await handle(
        req, vm: vm, link: link, store: store, screen: screen, effective: effective, bootId: bootId,
        address: address, stopper: stopper, guestLink: guestLink,
        coreAI: reportedProbe, liveView: liveView)
    } failure: {
      MacControlResponse(ok: false, error: $0)
    }

    // The listener holds its delegate weakly.
    withExtendedLifetime(guestLink) { app.run() }
    exit(0)
  }

  nonisolated(unsafe) static var signalSources: [any DispatchSourceSignal] = []

  @MainActor
  static func handle(
    _ req: MacControlRequest, vm: MacVM, link: MacHelperLink, store: MacRecordStore,
    screen: VMScreen,
    effective: MacEffectiveConfig, bootId: String, address: String, stopper: MacStopper,
    guestLink: MacGuestCULink? = nil, coreAI: MacCoreAIProbeBox? = nil,
    liveView: LiveViewSession? = nil
  ) async -> MacControlResponse {
    switch req.route {
    case .owner(.ping):
      return MacControlResponse(
        ok: vm.state == "running", error: vm.state == "running" ? nil : vm.state)
    case .owner(.inspect):
      var r = MacControlResponse(ok: true)
      r.inspect = effective
      r.inspect?.liveViewListening = liveView?.listening ?? false
      return r
    case .owner(.status):
      let confirmed = await verifyPin(link: link, store: store)
      let pin = store.paths.loadPinnedHostKey()
      let counts = DesktopStatus(
        guest: guestLink?.counters, preemptions: screen.preemptions,
        liveView: liveView?.counters)
      var r = MacControlResponse(ok: true)
      r.status = MacStatus(
        vmState: vm.state, vmInstance: vm.instance, bootId: bootId,
        enrollment: store.current.enrollment, helperConnected: link.isConnected,
        guestBoot: link.guestBoot, guestBuild: link.guestBuild,
        helperGeneration: link.generation,
        sshHostKey: store.current.enrollment == .enrolled ? pin : nil,
        sshHostKeyConfirmed: confirmed, ipv4: address,
        topology: screen.topology,
        guestComputerUse: counts.guestComputerUse,
        // Only a report from the guest boot now connected.
        coreAI: coreAI?.current.flatMap {
          $0.guestBoot != nil && $0.guestBoot == link.guestBoot ? $0 : nil
        },
        liveView: counts.liveView)
      return r
    case .owner(.stop):
      // The stop sequence ends the live view, as on every other way to it.
      var r = MacControlResponse(ok: true)
      r.stopPath = await stopper.stop()
      return r
    case .computerUse(let request):
      return await CUService.respond(
        request, screen: screen, liveView: liveView,
        streams: .deciding(vmState: vm.state, halting: await stopper.isStopping)
      ) {
        guard await verifyPin(link: link, store: store) else {
          throw SandboxError("guest SSH host key not confirmed against the pin")
        }
        guard store.current.enrollment == .enrolled else {
          throw SandboxError("sandbox is \(store.current.enrollment.rawValue)")
        }
      }
    }
  }

  /// Asks the authenticated guest for its SSH host key; one that differs from the
  /// pin marks the sandbox `identity_mismatch` (authenticated evidence, so it may
  /// change host state).
  @discardableResult
  static func verifyPin(link: MacHelperLink, store: MacRecordStore) async -> Bool {
    guard link.isConnected, store.current.enrollment == .enrolled,
      let pinned = store.paths.loadPinnedHostKey()
    else { return false }
    let reported = await OffPool.run { link.status() }
    guard let reply = reported, reply.type == .statusReply, let got = reply.sshHostKey else {
      return false
    }
    if SSHPublicKey.canonical(got) != pinned {
      store.markMismatch("ssh host key changed")
      return false
    }
    return true
  }

  /// Takes the owner lock for the owner's whole life, under the mutation
  /// guard, as Linux owners do.
  static func claim(_ paths: MacSandboxPaths) throws -> Int32 {
    let guarded = try FileLock.acquire(paths.mutationLock, .exclusive)
    defer { withExtendedLifetime(guarded) {} }
    let fd = open(paths.lock.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw SandboxError("open \(paths.lock.path): errno \(errno)") }
    for _ in 0..<20 {
      if flock(fd, LOCK_EX | LOCK_NB) == 0 { return fd }
      usleep(100_000)
    }
    close(fd)
    throw SandboxError("\(paths.id) already has an owner")
  }

  /// Waits until no process holds an `flock` on any of `images`, as
  /// Virtualization.framework does while a VM runs. True when it had to wait.
  @discardableResult
  static func awaitImagesReleased(_ images: [URL], timeout: TimeInterval) throws -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    var waitedAny = false
    for image in images {
      let fd = open(image.path, O_RDONLY | O_CLOEXEC)
      guard fd >= 0 else { throw SandboxError("open \(image.lastPathComponent): errno \(errno)") }
      defer { close(fd) }
      var waited = false
      while flock(fd, LOCK_EX | LOCK_NB) != 0 {
        guard errno == EWOULDBLOCK, Date() < deadline else {
          throw SandboxError("\(image.lastPathComponent) is still in use by another VM")
        }
        if !waited { log("waiting for the previous VM to release \(image.lastPathComponent)") }
        waited = true
        Thread.sleep(forTimeInterval: 0.5)
      }
      waitedAny = waitedAny || waited
      flock(fd, LOCK_UN)
    }
    return waitedAny
  }

  static func makeNetwork(root: SandboxRoot, paths: MacSandboxPaths, record: inout MacSandboxRecord)
    throws -> any Network
  {
    var current = record
    defer { record = current }
    return try SubnetAllocator(root: root).open(
      from: current.subnetIndex, for: current.id,
      attempt: { index -> any Network in
        let subnet = try CIDRv4(SandboxRecord.subnet(index))
        switch current.network {
        case .shared: return try VmnetNetwork(subnet: subnet)
        case .hostOnly: return try HostOnlyNetwork(subnet: subnet)
        // The brokered transport is qualified for Linux guests only.
        case .brokered: throw SandboxError("macOS sandboxes cannot use the brokered transport")
        }
      },
      commit: { next in
        var updated = current
        updated.subnetIndex = next
        try paths.save(updated)
        current = updated
      },
      refused: { failed, next, error in
        log(
          "subnet \(SandboxRecord.subnet(failed)) unavailable (\(error)); moved to \(SandboxRecord.subnet(next))"
        )
      })
  }
}

/// Runs the stop sequence once, however many callers ask.
/// A stop that arrives while the VM is starting is remembered and runs once `started()` reports it
/// running; the owner is ended if the sequence has not ended it within `exitGrace`.
actor MacStopper {
  /// Longer than the whole sequence in `MacVM.stop` (request 15 s, helper
  /// 20 s, helper wait 120 s, forced stop 30 s).
  static let exitGraceSeconds: TimeInterval = 240

  private let sequence: @Sendable () async -> String
  /// Run first whenever a sequence begins, for what must not outlive a
  /// stop however it was asked for (the live view).
  private let beforeStop: @Sendable () async -> Void
  private let exitGrace: TimeInterval
  private let forceExit: @Sendable () -> Void
  private let exitTimer = ExitTimer()
  private var running = false
  private var pending = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  private var result: Task<String, Never>?

  init(
    exitGrace: TimeInterval = MacStopper.exitGraceSeconds,
    forceExit: @escaping @Sendable () -> Void,
    beforeStop: @escaping @Sendable () async -> Void = {},
    sequence: @escaping @Sendable () async -> String
  ) {
    self.exitGrace = exitGrace
    self.forceExit = forceExit
    self.beforeStop = beforeStop
    self.sequence = sequence
  }

  init(
    vm: MacVM, link: MacHelperLink, beforeStop: @escaping @Sendable () async -> Void = {},
    forceExit: @escaping @Sendable () -> Void
  ) {
    self.init(forceExit: forceExit, beforeStop: beforeStop) {
      await vm.stop {
        await OffPool.run { link.requestShutdown() }
      }
    }
  }

  /// The VM finished starting: a stop requested meanwhile begins now, even
  /// if its caller has gone away.
  func started() {
    guard !running else { return }
    running = true
    if pending { _ = begin() }
    let resumed = waiters
    waiters = []
    for waiter in resumed { waiter.resume() }
  }

  var isStopping: Bool { pending || result != nil }

  /// A sequence that found the VM not running (`none (...)`) is not
  /// remembered, so a later request runs it again.
  func stop() async -> String {
    if !running {
      if !pending {
        pending = true
        // Bounds a start that never completes; `begin` re-arms from the
        // sequence's own start.
        exitTimer.arm(after: exitGrace, forceExit)
      }
      await withCheckedContinuation { waiters.append($0) }
    }
    while true {
      guard let current = result else { return await begin().value }
      let path = await current.value
      if !path.hasPrefix("none") { return path }
      if result == current { result = nil }
    }
  }

  /// Starts the sequence and arms the last-resort exit from now: every step
  /// waits on the guest or the framework, and the VM runs in this process,
  /// so exiting is the one step nothing can block.
  private func begin() -> Task<String, Never> {
    let sequence = self.sequence
    let beforeStop = self.beforeStop
    let t = Task {
      await beforeStop()
      let path = await sequence()
      MacOwner.log("stop path: \(path)")
      return path
    }
    result = t
    exitTimer.arm(after: exitGrace, forceExit)
    return t
  }
}

/// A last-resort timer on its own thread (never the concurrency pool);
/// arming it again supersedes the earlier arming.
final class ExitTimer: Sendable {
  private let generation = Mutex(0)

  func arm(after seconds: TimeInterval, _ fire: @escaping @Sendable () -> Void) {
    let armed = generation.withLock {
      $0 += 1
      return $0
    }
    Thread.detachNewThread { [self] in
      Thread.sleep(forTimeInterval: seconds)
      if generation.withLock({ $0 == armed }) { fire() }
    }
  }

  /// Fires `grace` after the host wall clock is seen to pass `deadline`,
  /// re-read at least every 30 s so host sleep and clock changes count. The
  /// grace runs from that sighting, not from the deadline: after a host
  /// sleep the stop it backs up has only just begun. On a thread of its own:
  /// it does not depend on the concurrency pool.
  static func fire(
    at deadline: Date, after grace: TimeInterval, _ fire: @escaping @Sendable () -> Void
  ) {
    Thread.detachNewThread {
      while Date() < deadline {
        Thread.sleep(forTimeInterval: min(30, max(0.05, deadline.timeIntervalSinceNow)))
      }
      Thread.sleep(forTimeInterval: grace)
      fire()
    }
  }
}
