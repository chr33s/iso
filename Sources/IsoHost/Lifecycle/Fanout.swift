import Darwin
import Foundation
import IsoConfiguration
import IsoCore

/// Why a fan-out branch failed. Kept typed so review and cleanup can tell a
/// branch that never booted from one whose agent or stage failed.
package enum FanoutFailure: String, Sendable, Equatable, Codable, CaseIterable {
  case admission
  case boot
  case bootstrap
  case agent
  case stage
  /// SIGINT or terminal loss stopped the agent; the instance is retained.
  case interrupted
  /// An apply wrote part of the stage, then failed; the session's one
  /// apply is spent.
  case apply
}

/// One branch's lifecycle (docs/workspaces.md#fan-out-runs):
///
///     pending → booting → running → exited(code) → checked(code) → staged(id) → applied(id)
///     any (but destroyed) → kept: `cleanup --keep K` made it an ordinary instance
///             ↘ failed(reason)
///     any     → destroyed
///
/// Exit codes are guest-reported, advisory values.
package enum FanoutBranchState: Sendable, Equatable {
  case pending
  case booting
  case running
  case exited(Int32)
  case checked(Int32)
  case staged(String)
  case applied(String)
  case failed(FanoutFailure)
  case destroyed
  case kept

  package var name: String {
    switch self {
    case .pending: "pending"
    case .booting: "booting"
    case .running: "running"
    case .exited: "exited"
    case .checked: "checked"
    case .staged: "staged"
    case .applied: "applied"
    case .failed: "failed"
    case .destroyed: "destroyed"
    case .kept: "kept"
    }
  }

  /// `staged(id)` or `applied(id)`.
  package var stageID: String? {
    switch self {
    case .staged(let id), .applied(let id): id
    default: nil
    }
  }

  package var label: String {
    switch self {
    case .exited(let code): "exited(\(code))"
    case .checked(let code): "checked(\(code))"
    case .staged(let id): "staged(\(id))"
    case .applied(let id): "applied(\(id))"
    case .failed(let reason): "failed(\(reason.rawValue))"
    default: name
    }
  }

  /// The one transition table. A refused transition is a host bug or a
  /// stale record, never guest input.
  package func next(_ event: FanoutEvent) throws(FanoutTransitionError) -> FanoutBranchState {
    switch (self, event) {
    case (.kept, _), (.destroyed, _): break
    case (_, .destroy): return .destroyed
    case (_, .keep): return .kept
    case (.pending, .boot): return .booting
    case (.booting, .start): return .running
    case (.running, .agentExited(let code)): return .exited(code)
    case (.exited, .checked(let code)): return .checked(code)
    // Review may stage again; a branch whose stage failed may be retried.
    case (.exited, .staged(let id)), (.checked, .staged(let id)), (.staged, .staged(let id)),
      (.failed(.stage), .staged(let id)):
      return .staged(id)
    case (.staged(let current), .applied(let id)) where current == id: return .applied(id)
    case (.applied, _): break
    case (_, .fail(let reason)): return .failed(reason)
    default: break
    }
    throw FanoutTransitionError(from: self, event: event)
  }
}

package enum FanoutEvent: Sendable, Equatable {
  case boot
  case start
  case agentExited(Int32)
  case checked(Int32)
  case staged(String)
  case applied(String)
  case fail(FanoutFailure)
  case destroy
  case keep
}

package struct FanoutTransitionError: Error, Equatable, CustomStringConvertible {
  package let from: FanoutBranchState
  package let event: FanoutEvent
  package var description: String { "branch cannot go from \(from.label) on \(event)" }
}

extension FanoutBranchState: Codable {
  enum CodingKeys: String, CodingKey {
    case state, code, reason
    case stageID = "stage_id"
  }

  package init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    let name = try values.decode(String.self, forKey: .state)
    switch name {
    case "pending": self = .pending
    case "booting": self = .booting
    case "running": self = .running
    case "exited": self = .exited(try values.decode(Int32.self, forKey: .code))
    case "checked": self = .checked(try values.decode(Int32.self, forKey: .code))
    case "staged": self = .staged(try Self.stage(values))
    case "applied": self = .applied(try Self.stage(values))
    case "failed": self = .failed(try values.decode(FanoutFailure.self, forKey: .reason))
    case "destroyed": self = .destroyed
    case "kept": self = .kept
    default:
      throw DecodingError.dataCorruptedError(
        forKey: .state, in: values, debugDescription: "unknown branch state")
    }
  }

  static func stage(_ values: KeyedDecodingContainer<CodingKeys>) throws -> String {
    let id = try values.decode(String.self, forKey: .stageID)
    guard StageLocation.validID(id) else {
      throw DecodingError.dataCorruptedError(
        forKey: .stageID, in: values, debugDescription: "malformed stage id")
    }
    return id
  }

  package func encode(to encoder: any Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    try values.encode(name, forKey: .state)
    switch self {
    case .exited(let code), .checked(let code): try values.encode(code, forKey: .code)
    case .staged(let id), .applied(let id): try values.encode(id, forKey: .stageID)
    case .failed(let reason): try values.encode(reason, forKey: .reason)
    default: break
    }
  }
}

/// One branch: a disposable instance owned through its own run session, so
/// `iso run-cleanup` applies the same identity checks it applies to `--rm`.
package struct FanoutBranch: Sendable, Equatable, Codable {
  package let index: FanoutBranchIndex
  package let instance: InstanceName
  package let runSession: RunSessionID
  package var state: FanoutBranchState
  /// Guest-reported exit statuses; nil until observed. A signal is recorded
  /// as 128 + signal number.
  package var agentExit: Int32?
  package var checkExit: Int32?
  /// A short host-side diagnostic for a failed branch (neutralized).
  package var detail: String?

  enum CodingKeys: String, CodingKey {
    case index, instance, state, detail
    case runSession = "run_session"
    case agentExit = "agent_exit"
    case checkExit = "check_exit"
  }

  package mutating func apply(_ event: FanoutEvent) throws(FanoutTransitionError) {
    state = try state.next(event)
  }
}

/// Host-authored record of one `iso run --fanout` session,
/// `<stateRoot>/fanout/<SESSION>.json`, written with `AtomicFile`.
package struct FanoutSessionRecord: Sendable, Equatable, Codable {
  package static let schemaVersion: UInt32 = 1
  package var schemaVersion: UInt32
  package var backend: String
  package let sessionID: FanoutSessionID
  package let ownerID: OwnerID
  package let createdAt: String
  package let workspace: String
  package let agent: String
  package let image: String
  /// The guest command `--check` runs after each agent, as an argv.
  package let check: [String]?
  package var branches: [FanoutBranch]
  /// Set before a branch's apply writes anything, and kept unless the apply
  /// was refused before writing: a second branch is never applied over a
  /// first, even a partial one.
  package var appliedBranch: FanoutBranchIndex?

  enum CodingKeys: String, CodingKey {
    case backend, workspace, agent, image, check, branches
    case schemaVersion = "schema_version"
    case sessionID = "session_id"
    case ownerID = "owner_id"
    case createdAt = "created_at"
    case appliedBranch = "applied_branch"
  }

  package func branch(_ index: FanoutBranchIndex) throws -> FanoutBranch {
    guard let branch = branches.first(where: { $0.index == index }) else {
      throw HostError("fan-out session \(sessionID) has no branch \(index)")
    }
    return branch
  }

  package mutating func update(
    _ index: FanoutBranchIndex, _ body: (inout FanoutBranch) throws -> Void
  ) throws {
    guard let position = branches.firstIndex(where: { $0.index == index }) else {
      throw HostError("fan-out session \(sessionID) has no branch \(index)")
    }
    try body(&branches[position])
  }

  /// Refuses an apply when another branch of this session was applied.
  package func checkApply(_ index: FanoutBranchIndex) throws {
    if let applied = appliedBranch {
      throw HostError(
        applied == index
          ? "branch \(index) of fan-out session \(sessionID) was already applied, or its apply failed partway; review the workspace"
          : "fan-out session \(sessionID) already applied branch \(applied); a session applies one branch"
      )
    }
  }
}

package enum FanoutStore {
  package static func directory(_ config: IsoConfig) -> String {
    config.stateRoot.appending("fanout").path
  }

  package static func path(_ config: IsoConfig, _ id: FanoutSessionID) -> String {
    directory(config) + "/\(id.rawValue).json"
  }

  /// Logs and the captured input of one session.
  package static func sessionDirectory(_ config: IsoConfig, _ id: FanoutSessionID) -> String {
    directory(config) + "/\(id.rawValue)"
  }

  package static func logPath(
    _ config: IsoConfig, _ id: FanoutSessionID, _ branch: FanoutBranchIndex, _ kind: FanoutLogKind
  ) -> String {
    sessionDirectory(config, id) + "/b\(branch.value)-\(kind.rawValue).log"
  }

  package static func newID() throws -> FanoutSessionID {
    try FanoutSessionID(randomHex(FanoutSessionID.length / 2))
  }

  /// `<project>-fo<session>-b<k>`, the project part shortened to fit.
  package static func instanceName(
    project: String, session: FanoutSessionID, branch: FanoutBranchIndex
  ) throws -> InstanceName {
    try InstanceName(
      projectPart(project, branch: branch) + "-fo\(session.rawValue)-b\(branch.value)")
  }

  /// The name `instanceName` will give, before a session id exists.
  package static func plannedName(project: String, branch: FanoutBranchIndex) -> String {
    projectPart(project, branch: branch) + "-fo<session>-b\(branch.value)"
  }

  static func projectPart(_ project: String, branch: FanoutBranchIndex) -> String {
    let suffix = 3 + FanoutSessionID.length + 2 + String(branch.value).utf8.count
    return String(Instance.sanitizedBasename(project).prefix(InstanceName.maxLength - suffix))
  }

  /// Held (`flock`) by the `iso run --fanout` process for its whole run;
  /// released by the kernel when it exits, however it exits.
  static func activePath(_ config: IsoConfig, _ id: FanoutSessionID) -> String {
    directory(config) + "/\(id.rawValue).active"
  }

  /// Takes the running-session lock, held until released or this process
  /// exits.
  package static func holdActive(_ config: IsoConfig, _ id: FanoutSessionID) throws -> FileLock {
    try StateStore.ensurePrivateDirectory(directory(config))
    guard let lock = try FileLock.attempt(path: activePath(config, id)) else {
      throw HostError("fan-out session \(id) is already running")
    }
    return lock
  }

  /// Whether a live `iso run --fanout` process still holds the session.
  package static func isActive(_ config: IsoConfig, _ id: FanoutSessionID) -> Bool {
    let fd = open(activePath(config, id), O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    if flock(fd, LOCK_SH | LOCK_NB) == 0 {
      _ = flock(fd, LOCK_UN)
      return false
    }
    return errno == EWOULDBLOCK
  }

  /// Refuses an operation that would race the running session.
  package static func requireIdle(_ config: IsoConfig, _ id: FanoutSessionID) throws {
    if isActive(config, id) {
      throw HostError(
        "fan-out session \(id) is still running; wait for it, or stop it with Ctrl-C, first")
    }
  }

  /// The running fan-out session that owns `runSession` as a branch, if any.
  /// Only running sessions' records are read, so an unrelated unreadable
  /// record never blocks the caller; a running one that cannot be read does.
  package static func activeSession(_ config: IsoConfig, owning runSession: RunSessionID) throws
    -> FanoutSessionID?
  {
    for id in ids(config) where isActive(config, id) {
      guard let record = try load(config, id) else { continue }
      if record.branches.contains(where: { $0.runSession == runSession }) { return id }
    }
    return nil
  }

  /// Serializes fan-out admission across this host's runs, from the
  /// capacity check until the admitted branches have booted. `waiting` is
  /// called once if another run holds it.
  package static func lockAdmission(_ config: IsoConfig, waiting: () -> Void) throws -> FileLock {
    try StateStore.ensurePrivateDirectory(directory(config))
    let path = directory(config) + "/admission.lock"
    if let lock = try FileLock.attempt(path: path) { return lock }
    waiting()
    return try FileLock(path: path)
  }

  /// Serializes review, apply, cleanup and reconcile of one session.
  static func lockPath(_ config: IsoConfig, _ id: FanoutSessionID) -> String {
    directory(config) + "/\(id.rawValue).lock"
  }

  /// Written when a branch's agent and check have both finished.
  package static func donePath(
    _ config: IsoConfig, _ id: FanoutSessionID, _ branch: FanoutBranchIndex
  ) -> String {
    sessionDirectory(config, id) + "/b\(branch.value)-done"
  }

  /// Whether nothing more will be written to a branch's logs: its done
  /// marker exists, its record left the running states, or no live process
  /// holds the session (a run that crashed writes nothing more).
  package static func branchFinished(
    _ config: IsoConfig, _ id: FanoutSessionID, _ branch: FanoutBranchIndex
  ) -> Bool {
    if FileManager.default.fileExists(atPath: donePath(config, id, branch)) { return true }
    switch (try? require(config, id).branch(branch))?.state {
    case .pending?, .booting?, .running?: return !isActive(config, id)
    default: return true
    }
  }

  package static func save(_ record: FanoutSessionRecord, config: IsoConfig) throws {
    try StateStore.ensurePrivateDirectory(directory(config))
    try StateStore.writeControlFile(record, to: path(config, record.sessionID))
  }

  package static func load(_ config: IsoConfig, _ id: FanoutSessionID) throws
    -> FanoutSessionRecord?
  {
    let path = path(config, id)
    guard let bytes = try StateStore.readControlFile(path) else { return nil }
    let record = try StateStore.decode(FanoutSessionRecord.self, bytes, path: path)
    guard record.schemaVersion == FanoutSessionRecord.schemaVersion,
      record.backend == StateSchema.backend, record.sessionID == id
    else {
      throw HostError(
        "\(path) is not a version-\(FanoutSessionRecord.schemaVersion) fan-out session")
    }
    return record
  }

  package static func require(_ config: IsoConfig, _ id: FanoutSessionID) throws
    -> FanoutSessionRecord
  {
    guard let record = try load(config, id) else { throw HostError("No fan-out session \(id)") }
    let owner = try Owner.load(config)
    guard record.ownerID == owner.id else {
      throw HostError("fan-out session \(id) is not owned by this installation")
    }
    return record
  }

  /// Every readable record, newest first. A record that cannot be read is
  /// passed to `unreadable` and skipped, so it never hides the others.
  package static func list(
    _ config: IsoConfig, unreadable: (FanoutSessionID, any Error) -> Void = { _, _ in }
  ) -> [FanoutSessionRecord] {
    var records: [FanoutSessionRecord] = []
    for id in ids(config) {
      do {
        if let record = try load(config, id) { records.append(record) }
      } catch {
        unreadable(id, error)
      }
    }
    return records.sorted { $0.createdAt > $1.createdAt }
  }

  /// The session ids with a record file, in name order.
  static func ids(_ config: IsoConfig) -> [FanoutSessionID] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory(config))) ?? []
    return names.sorted().compactMap { name in
      name.hasSuffix(".json") ? try? FanoutSessionID(String(name.dropLast(5))) : nil
    }
  }

  /// Removes the record and its session directory once no branch remains.
  package static func remove(_ config: IsoConfig, _ id: FanoutSessionID) throws {
    try StageLocation.removeTree(sessionDirectory(config, id))
    try StateStore.removeIfPresent(path(config, id))
    try StateStore.removeIfPresent(activePath(config, id))
    try StateStore.removeIfPresent(lockPath(config, id))
  }
}

package enum FanoutLogKind: String, Sendable {
  case agent
  case check
}

/// Guest output written to host state: owner-only, created fresh, capped at
/// `limit` bytes, with C0 controls (except newline and tab) and DEL replaced.
/// Readers neutralize again when they print.
package final class FanoutLog: @unchecked Sendable {
  package static let limit = 4 << 20
  private let fd: Int32
  private let lock = NSLock()
  private var written = 0
  private var truncated = false

  package init(path: String) throws {
    let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw HostError.posix("Failed to create", path) }
    self.fd = fd
  }

  deinit { close(fd) }

  package static func sanitize(_ bytes: ArraySlice<UInt8>) -> [UInt8] {
    bytes.map { byte in
      (byte < 0x20 && byte != 0x0a && byte != 0x09) || byte == 0x7f ? UInt8(ascii: "?") : byte
    }
  }

  package func append(_ bytes: ArraySlice<UInt8>) {
    lock.lock()
    defer { lock.unlock() }
    guard !truncated else { return }
    let room = Self.limit - written
    var clean = Self.sanitize(bytes.prefix(room))
    if bytes.count > room {
      truncated = true
      clean += Array("\n[iso: output truncated at \(Self.limit) bytes]\n".utf8)
    }
    written += min(bytes.count, room)
    clean.withUnsafeBytes { buffer in
      var offset = 0
      while offset < buffer.count {
        let count = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
        if count < 0 && errno == EINTR { continue }
        if count <= 0 { return }
        offset += count
      }
    }
  }

  /// The last `lines` lines of a log, neutralized for display.
  package static func tail(_ path: String, lines: Int) -> [String] {
    let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { return [] }
    defer { close(fd) }
    guard
      let bytes = try? StateStore.readBounded(
        fd, path: path, limit: limit + 4096, tooLarge: "\(path) is larger than its cap")
    else { return [] }
    let text = String(decoding: bytes, as: UTF8.self)
    return text.split(separator: "\n", omittingEmptySubsequences: false).suffix(lines)
      .map { neutralizeControls(String($0)) }
  }
}
