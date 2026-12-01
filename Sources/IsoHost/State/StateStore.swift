// Derived from trailofbits/coop.
// Modified by chr33s: ported/adapted for the Swift implementation.
// SPDX-License-Identifier: Apache-2.0

import Foundation
import IsoConfiguration
import IsoCore

/// Persistent state for host-owned records under
/// `<data_dir>/backends/apple-container-v1`: versioned JSON, read without
/// following symlinks, written atomically, never wider than owner-only; schema
/// and ownership checks reject incompatible records. Runtime-owned storage is
/// never touched here.
package enum StateStore {
  static let maxControlFile = 1 << 20

  /// Read a managed control file without following a symlink at its path.
  /// Nil when the file does not exist.
  package static func readControlFile(_ path: String) throws(HostError) -> [UInt8]? {
    let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    if fd < 0 {
      let code = errno
      if code == ENOENT { return nil }
      throw .posix("Failed to open", path, code)
    }
    defer { close(fd) }
    var status = stat()
    guard fstat(fd, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else {
      throw HostError("Failed to read \(path): not a regular file")
    }
    return try readBounded(
      fd, path: path, limit: maxControlFile, tooLarge: "\(path) is larger than 1 MiB")
  }

  /// Reads `fd` to end of file, retrying on `EINTR`, and fails once more
  /// than `limit` bytes have arrived.
  package static func readBounded(_ fd: Int32, path: String, limit: Int, tooLarge: String)
    throws(HostError)
    -> [UInt8]
  {
    var bytes: [UInt8] = []
    var chunk = [UInt8](repeating: 0, count: 64 << 10)
    while true {
      let count = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
      if count < 0 {
        if errno == EINTR { continue }
        throw .posix("Failed to read", path)
      }
      if count == 0 { return bytes }
      bytes.append(contentsOf: chunk[0..<count])
      guard bytes.count <= limit else { throw HostError(tooLarge) }
    }
  }

  package static func writeControlFile(
    _ value: some Encodable, to path: String, parents: AtomicFile.Parents = .createMissing
  ) throws(HostError) {
    try AtomicFile.write(
      try encode(value, path: path), to: path, mode: .atMost(0o600), parents: parents)
  }

  /// State inside an instance directory: the directory must still exist, so a
  /// write racing `destroy` fails instead of recreating a half instance that
  /// would block every later allocation.
  package static func writeInstanceFile(_ value: some Encodable, to path: String)
    throws(HostError)
  {
    try writeControlFile(value, to: path, parents: .mustExist)
  }

  package static func encode(_ value: some Encodable, path: String) throws(HostError) -> [UInt8] {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    do {
      return Array(try encoder.encode(value)) + [UInt8(ascii: "\n")]
    } catch {
      throw HostError("Failed to serialize \(path)")
    }
  }

  package static func decode<T: Decodable>(_ type: T.Type, _ bytes: [UInt8], path: String)
    throws(HostError)
    -> T
  {
    do {
      return try JSONDecoder().decode(T.self, from: Data(bytes))
    } catch {
      throw HostError("Failed to parse \(path): \(RuntimeProtocol.describe(error))")
    }
  }

  package static func ensurePrivateDirectory(_ path: String) throws(HostError) {
    try AtomicFile.createMissingDirectories(path)
    guard chmod(path, 0o700) == 0 else { throw .posix("Failed to restrict", path) }
  }

  package static func removeIfPresent(_ path: String) throws(HostError) {
    if unlink(path) != 0 && errno != ENOENT { throw .posix("Failed to remove", path) }
  }
}

/// Header shared by every versioned record.
package enum StateSchema {
  package static let backend = "apple-container"
  /// Current instance record, journal, and image manifest contract.
  package static let version: UInt32 = 2
  /// Current owner record contract.
  package static let ownerVersion: UInt32 = 1
  /// The owner record after host-service activation. Builds that predate the
  /// host service reject it, so an old binary cannot write an activated root.
  package static let fencedOwnerVersion: UInt32 = 2

  struct Header: Decodable {
    let schemaVersion: UInt32
    let backend: String

    enum CodingKeys: String, CodingKey {
      case schemaVersion = "schema_version"
      case backend
    }
  }

  static func check(_ header: Header, path: String, want: UInt32) throws(RuntimeError) {
    guard header.backend == backend else {
      throw .identityConflict(
        "\(path) belongs to backend \(debugQuoted(header.backend)), not \(backend); refusing to use it"
      )
    }
    guard header.schemaVersion == want else {
      throw .identityConflict(
        "\(path) has schema version \(header.schemaVersion); this build understands \(want)")
    }
  }

  /// Check the header before decoding the rest, so a record from another
  /// schema fails with its own explanation rather than a field error.
  package static func decode<T: Decodable>(
    _ type: T.Type, _ bytes: [UInt8], path: String, want: UInt32 = version
  )
    throws -> T
  {
    try check(StateStore.decode(Header.self, bytes, path: path), path: path, want: want)
    return try StateStore.decode(T.self, bytes, path: path)
  }

  static func decodeSidecar(_ bytes: [UInt8], path: String) throws -> MachineSidecar {
    try decode(MachineSidecar.self, bytes, path: path)
  }

}

// MARK: - Owner

/// `owner.json`: the installation's identity, embedded in runtime names.
package struct Owner: Sendable, Equatable, Codable {
  package let schemaVersion: UInt32
  package let backend: String
  package let ownerID: OwnerID

  package var id: OwnerID { ownerID }

  package static func path(_ config: IsoConfig) -> String {
    config.stateRoot.appending("owner.json").path
  }

  /// Load the installation's owner record, refusing a foreign backend's.
  package static func load(_ config: IsoConfig) throws -> Owner {
    let path = path(config)
    guard let bytes = try StateStore.readControlFile(path) else {
      throw HostError(
        "No Apple sandbox backend state at \(config.stateRoot). Run `iso setup` first.")
    }
    let header = try StateStore.decode(StateSchema.Header.self, bytes, path: path)
    let want =
      header.schemaVersion == StateSchema.fencedOwnerVersion
      ? StateSchema.fencedOwnerVersion : StateSchema.ownerVersion
    return try StateSchema.decode(Owner.self, bytes, path: path, want: want)
  }

  /// Rewrites the owner record's schema: `fencedOwnerVersion` on activation,
  /// `ownerVersion` on rollback. Identity is unchanged.
  package static func setFence(_ config: IsoConfig, fenced: Bool) throws {
    let owner = try load(config)
    let record = Owner(
      schemaVersion: fenced ? StateSchema.fencedOwnerVersion : StateSchema.ownerVersion,
      backend: owner.backend, ownerID: owner.ownerID)
    try StateStore.writeControlFile(record, to: path(config))
  }

  package var isFenced: Bool { schemaVersion == StateSchema.fencedOwnerVersion }

  /// Load when present; nil for an installation that has never run setup.
  package static func loadIfPresent(_ config: IsoConfig) throws -> Owner? {
    guard try StateStore.readControlFile(path(config)) != nil else { return nil }
    return try load(config)
  }

  enum CodingKeys: String, CodingKey {
    case backend
    case schemaVersion = "schema_version"
    case ownerID = "owner_id"
  }
}

// MARK: - Machine record

package enum InstanceLifecycle: String, Sendable, Codable {
  case reusable
  case disposable
  /// A fan-out branch `iso fanout cleanup --keep` handed over: an ordinary
  /// instance used by name, never adopted by project affinity (it shares
  /// the project directory with the instance that owns it).
  case kept
}

/// `apple-machine.json`, written once creation has completed.
package struct MachineSidecar: Sendable, Equatable, Codable {
  package var schemaVersion: UInt32
  package var backend: String
  package var ownerID: OwnerID
  /// `iso-sandbox` id; its vmnet network is internal to the sandbox.
  package var machineID: MachineName
  package var imageRef: String
  package var imageDigest: String
  package var imageManifestID: String
  package var guestUser: GuestUser
  package var requestedCPUs: UInt32
  package var requestedMemoryBytes: UInt64
  package var hostKeyFingerprint: String
  package var lastObservedOwnerPID: Int32?
  package var lastObservedIP: IPv4Address?
  /// Set once iso itself replaced the disk (`restore`).
  package var reenrollHostKey: Bool
  package var createdAt: String
  package var runtimeIdentity: String
  package var lifecycle: InstanceLifecycle = .reusable
  /// Absent for Linux guests, so their records are unchanged.
  package var guestOS: GuestOS? = nil
  /// macOS guests and Linux guests with a display: guest-driven computer use as the
  /// sandbox was created; absent when off. Bootstrap and stop follow this, not the
  /// current configuration.
  package var guestComputerUse: MacGuestComputerUse? = nil
  /// Linux guests: the display the sandbox was created with; absent when
  /// headless, so a headless instance's record is unchanged.
  package var display: LinuxGuestDisplay? = nil
  /// macOS guests: paravirtualized Core AI as the sandbox was created;
  /// absent when off.
  package var coreAI: MacCoreAIRecord? = nil

  package var isDisposableRun: Bool { lifecycle == .disposable }

  /// Takes the sandbox record's guest computer-use setting; true when it
  /// changed, so the caller saves the sidecar.
  package mutating func syncGuestComputerUse(from record: MacRecord) -> Bool {
    guard guestComputerUse != record.guestComputerUse else { return false }
    guestComputerUse = record.guestComputerUse
    return true
  }

  /// Takes the sandbox record's Core AI setting; true when it changed.
  package mutating func syncCoreAI(from record: MacRecord) -> Bool {
    guard coreAI != record.coreAI else { return false }
    coreAI = record.coreAI
    return true
  }
  package var kind: GuestOS { guestOS ?? .linux }

  package static func path(_ instance: Instance) -> String {
    instance.directory + "/apple-machine.json"
  }

  package static func loadIfPresent(_ instance: Instance) throws -> MachineSidecar? {
    let path = path(instance)
    guard let bytes = try StateStore.readControlFile(path) else { return nil }
    return try StateSchema.decodeSidecar(bytes, path: path)
  }

  package func markingDisposable() -> MachineSidecar {
    var copy = self
    copy.lifecycle = .disposable
    return copy
  }

  /// `iso fanout cleanup --keep K`: the kept branch becomes an ordinary
  /// instance, used by name.
  package func markingKept() -> MachineSidecar {
    var copy = self
    copy.lifecycle = .kept
    return copy
  }

  /// Refuse a record that is not this installation's, or whose runtime name
  /// was not generated for it.
  package func checkOwner(_ owner: Owner) throws(RuntimeError) {
    guard ownerID == owner.id, machineID.belongs(to: owner.id) else {
      throw .identityConflict("machine \(machineID) is not owned by this installation")
    }
  }

  package var resources: Resources {
    Resources(cpus: requestedCPUs, memoryBytes: requestedMemoryBytes)
  }

  enum CodingKeys: String, CodingKey {
    case backend
    case schemaVersion = "schema_version"
    case ownerID = "owner_id"
    case machineID = "machine_id"
    case imageRef = "image_ref"
    case imageDigest = "image_digest"
    case imageManifestID = "image_manifest_id"
    case guestUser = "guest_user"
    case requestedCPUs = "requested_cpus"
    case requestedMemoryBytes = "requested_memory_bytes"
    case hostKeyFingerprint = "host_key_fingerprint"
    case lastObservedOwnerPID = "last_observed_owner_pid"
    case lastObservedIP = "last_observed_ip"
    case reenrollHostKey = "reenroll_host_key"
    case createdAt = "created_at"
    case runtimeIdentity = "runtime_identity"
    case lifecycle
    case guestOS = "guest_os"
    case guestComputerUse = "guest_computer_use"
    case coreAI = "coreai"
    case display
  }

  /// Persist explicit nulls for optional observations.
  package func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(schemaVersion, forKey: .schemaVersion)
    try c.encode(backend, forKey: .backend)
    try c.encode(ownerID, forKey: .ownerID)
    try c.encode(machineID, forKey: .machineID)
    try c.encode(imageRef, forKey: .imageRef)
    try c.encode(imageDigest, forKey: .imageDigest)
    try c.encode(imageManifestID, forKey: .imageManifestID)
    try c.encode(guestUser, forKey: .guestUser)
    try c.encode(requestedCPUs, forKey: .requestedCPUs)
    try c.encode(requestedMemoryBytes, forKey: .requestedMemoryBytes)
    try c.encode(hostKeyFingerprint, forKey: .hostKeyFingerprint)
    try c.encode(lastObservedOwnerPID, forKey: .lastObservedOwnerPID)
    try c.encode(lastObservedIP, forKey: .lastObservedIP)
    try c.encode(reenrollHostKey, forKey: .reenrollHostKey)
    try c.encode(createdAt, forKey: .createdAt)
    try c.encode(runtimeIdentity, forKey: .runtimeIdentity)
    try c.encode(lifecycle, forKey: .lifecycle)
    try c.encodeIfPresent(guestOS, forKey: .guestOS)
    try c.encodeIfPresent(guestComputerUse, forKey: .guestComputerUse)
    try c.encodeIfPresent(coreAI, forKey: .coreAI)
    try c.encodeIfPresent(display, forKey: .display)
  }
}

package struct Resources: Sendable, Equatable, Codable, CustomStringConvertible {
  package let cpus: UInt32
  package let memoryBytes: UInt64
  package var description: String { "\(cpus) vCPUs / \(memoryBytes / (1 << 20)) MiB" }

  enum CodingKeys: String, CodingKey {
    case cpus
    case memoryBytes = "memory_bytes"
  }
}

// MARK: - Journal

package enum CreateStage: String, Sendable, Codable, Comparable {
  case reserved
  case creatingMachine = "creating-machine"
  case machineCreated = "machine-created"
  static let order: [CreateStage] = [.reserved, .creatingMachine, .machineCreated]
  package static func < (a: Self, b: Self) -> Bool {
    order.firstIndex(of: a)! < order.firstIndex(of: b)!
  }
}

package enum DestroyStage: String, Sendable, Codable, Comparable {
  case reserved
  case deletingMachine = "deleting-machine"
  case machineDeleted = "machine-deleted"
  static let order: [DestroyStage] = [.reserved, .deletingMachine, .machineDeleted]
  package static func < (a: Self, b: Self) -> Bool {
    order.firstIndex(of: a)! < order.firstIndex(of: b)!
  }
}

/// A journaled operation with exactly what reconciling it needs
/// (serde `tag = "kind"`, kebab-case).
package enum JournalOp: Sendable, Equatable, Codable {
  case create(stage: CreateStage)
  case setResources(operation: OperationID, prior: Resources)
  case restoreDisk(operation: OperationID, priorGeneration: UInt64)
  case destroy(stage: DestroyStage)

  enum CodingKeys: String, CodingKey {
    case kind, stage, operation, prior
    case priorGeneration = "prior_generation"
  }

  package init(from decoder: any Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    switch try c.decode(String.self, forKey: .kind) {
    case "create": self = .create(stage: try c.decode(CreateStage.self, forKey: .stage))
    case "set-resources":
      self = .setResources(
        operation: try c.decode(OperationID.self, forKey: .operation),
        prior: try c.decode(Resources.self, forKey: .prior))
    case "restore-disk":
      self = .restoreDisk(
        operation: try c.decode(OperationID.self, forKey: .operation),
        priorGeneration: try c.decode(UInt64.self, forKey: .priorGeneration))
    case "destroy": self = .destroy(stage: try c.decode(DestroyStage.self, forKey: .stage))
    case let other:
      throw DecodingError.dataCorrupted(
        .init(
          codingPath: c.codingPath + [CodingKeys.kind], debugDescription: "unknown kind \(other)"))
    }
  }

  package func encode(to encoder: any Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .create(let stage):
      try c.encode("create", forKey: .kind)
      try c.encode(stage, forKey: .stage)
    case .setResources(let operation, let prior):
      try c.encode("set-resources", forKey: .kind)
      try c.encode(operation, forKey: .operation)
      try c.encode(prior, forKey: .prior)
    case .restoreDisk(let operation, let generation):
      try c.encode("restore-disk", forKey: .kind)
      try c.encode(operation, forKey: .operation)
      try c.encode(generation, forKey: .priorGeneration)
    case .destroy(let stage):
      try c.encode("destroy", forKey: .kind)
      try c.encode(stage, forKey: .stage)
    }
  }

  package var describe: String {
    switch self {
    case .create: "create"
    case .setResources: "resource change"
    case .restoreDisk: "restore"
    case .destroy: "destroy"
    }
  }

  /// The one command that reconciles it.
  package func recoveryHint(_ name: InstanceName) -> String {
    switch self {
    case .setResources, .restoreDisk: "run `iso start \(name)` to finish it"
    case .create: "run `iso destroy \(name)` to remove what it created, then `iso up` again"
    case .destroy: "run `iso destroy \(name)` to finish it"
    }
  }
}

/// `operation.json` — present only while a journaled mutation is pending.
package struct Journal: Sendable, Equatable, Codable {
  package let schemaVersion: UInt32
  package let backend: String
  package let ownerID: OwnerID
  package let machineID: MachineName
  package var op: JournalOp

  package static func path(_ instance: Instance) -> String {
    instance.directory + "/operation.json"
  }

  /// Written before each runtime call of a journaled mutation.
  package static func begin(_ instance: Instance, owner: Owner, op: JournalOp, machine: MachineName)
    throws -> Journal
  {
    let journal = Journal(
      schemaVersion: StateSchema.version, backend: StateSchema.backend, ownerID: owner.id,
      machineID: machine, op: op)
    try StateStore.writeInstanceFile(journal, to: path(instance))
    return journal
  }

  package mutating func advance(_ instance: Instance, _ op: JournalOp) throws {
    self.op = op
    try StateStore.writeInstanceFile(self, to: Self.path(instance))
  }

  package static func complete(_ instance: Instance) throws {
    do { try StateStore.removeIfPresent(path(instance)) } catch {
      throw ContextError("Failed to clear operation journal", cause: error)
    }
  }

  package static func loadIfPresent(_ instance: Instance) throws -> Journal? {
    let path = path(instance)
    guard let bytes = try StateStore.readControlFile(path) else { return nil }
    try StateSchema.check(
      StateStore.decode(StateSchema.Header.self, bytes, path: path), path: path,
      want: StateSchema.version)
    do {
      return try JSONDecoder().decode(Journal.self, from: Data(bytes))
    } catch {
      throw HostError(
        "Failed to parse \(path); inspect the sandbox and recover the pending operation before retrying"
      )
    }
  }

  enum CodingKeys: String, CodingKey {
    case backend, op
    case schemaVersion = "schema_version"
    case ownerID = "owner_id"
    case machineID = "machine_id"
  }
}

// MARK: - Instances

/// One instance directory: `<state root>/instances/<name>/instance.json`.
package struct Instance: Sendable, Equatable {
  package let name: InstanceName
  package let index: InstanceIndex
  package let directory: String
  /// Golden image this instance was created from.
  package let image: ImageName

  package init(name: InstanceName, index: InstanceIndex, directory: String, image: ImageName) {
    self.name = name
    self.index = index
    self.directory = directory
    self.image = image
  }

  struct Meta: Codable {
    let name: InstanceName
    let index: InstanceIndex
    let image: ImageName?
  }

  package var knownHostsPath: String { directory + "/known_hosts" }
  package var workspaceStatePath: String { directory + "/workspace.json" }
  package var forwardsStatePath: String { directory + "/forwards.json" }
  package var guestEnvironmentStatePath: String { directory + "/guest_env.json" }
  package var modelStatePath: String { directory + "/model.json" }
  package var proxyStatePath: String { directory + "/proxy.json" }
  package var devcontainerStatePath: String { directory + "/devcontainer_state.json" }

  static func load(directory: String) throws -> Instance {
    let path = directory + "/instance.json"
    guard let bytes = try StateStore.readControlFile(path) else {
      throw HostError("Failed to read \(path): No such file or directory")
    }
    let meta = try StateStore.decode(Meta.self, bytes, path: path)
    return Instance(
      name: meta.name, index: meta.index, directory: directory, image: meta.image ?? .default)
  }
}

/// A warning for an instance directory that cannot be loaded.
package func warnSkipped(_ path: String, _ error: any Error) {
  Diagnostics(verbosity: 0).warn(
    "Skipping corrupted instance dir \(path) (\(error)). Remove it manually or run `destroy --all`."
  )
}

package enum InstanceStore {
  /// Every loadable instance, sorted by index. A directory whose
  /// `instance.json` is missing or corrupt is reported through `skipped`
  /// and left alone (a crashed start leaves one behind).
  package static func list(_ config: IsoConfig, skipped: (String, any Error) -> Void = warnSkipped)
    throws
    -> [Instance]
  {
    let root = config.instancesDirectory.path
    let entries: [String]
    do {
      entries = try FileManager.default.contentsOfDirectory(atPath: root)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
      return []
    } catch {
      throw HostError("Failed to read instances directory")
    }
    var instances: [Instance] = []
    for entry in entries.sorted() {
      let directory = root + "/" + entry
      var status = stat()
      guard lstat(directory, &status) == 0, (status.st_mode & S_IFMT) == S_IFDIR else { continue }
      do {
        instances.append(try Instance.load(directory: directory))
      } catch {
        skipped(directory, error)
      }
    }
    return instances.sorted { $0.index < $1.index }
  }

  /// The strict view allocation uses (ALLOC): every entry occupies its name whatever
  /// its type or readability, and an entry with an unreadable index refuses
  /// allocation instead of looking free. Listing stays tolerant.
  static func reservations(_ config: IsoConfig) throws -> (
    instances: [Instance], names: Set<String>
  ) {
    let root = config.instancesDirectory.path
    var info = stat()
    guard lstat(root, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else {
      throw HostError("\(root) is not a directory this user owns")
    }
    let entries: [String]
    do { entries = try FileManager.default.contentsOfDirectory(atPath: root) } catch {
      throw HostError("Failed to read instances directory")
    }
    var instances: [Instance] = []
    var names = Set<String>()
    var unknown: [String] = []
    for entry in entries.sorted() where !entry.hasPrefix(".") {
      names.insert(reservationKey(entry))
      let directory = root + "/" + entry
      var status = stat()
      guard lstat(directory, &status) == 0, status.st_mode & S_IFMT == S_IFDIR,
        let instance = try? Instance.load(directory: directory)
      else {
        unknown.append(entry)
        continue
      }
      instances.append(instance)
    }
    guard unknown.isEmpty else {
      throw HostError(
        "Cannot allocate a new instance: \(unknown.map(neutralizeControls).joined(separator: ", ")) in \(root) may hold an instance whose slot cannot be read, so its addresses and identity cannot be ruled out. Repair its instance.json, or move the entry out of \(root) by hand after checking nothing still runs from it."
      )
    }
    return (instances, names)
  }

  /// Names as a case-insensitive APFS volume compares them.
  static func reservationKey(_ name: String) -> String {
    name.precomposedStringWithCanonicalMapping.lowercased()
  }

  /// Resolve by name, or the only instance when no name is given.
  package static func resolve(_ config: IsoConfig, name: InstanceName?) throws -> Instance {
    if let name {
      if let instance = try? Instance.load(
        directory: config.instancesDirectory.appending(name.rawValue).path),
        instance.name == name
      {
        return instance
      }
      let instances = try list(config)
      if let match = instances.first(where: { $0.name == name }) { return match }
      let available =
        instances.isEmpty
        ? "No instances exist."
        : "Available: " + instances.map(\.name.rawValue).joined(separator: ", ")
      throw HostFailure(
        .instanceNotFound,
        "No instance named '\(name)'. \(available)\nCreate one with: iso up . --name \(name)")
    }
    let instances = try list(config)
    switch instances.count {
    case 1: return instances[0]
    case 0:
      throw HostFailure(
        .instanceNotFound,
        "No instances found.\nCreate one with: iso up\n(Run `iso setup` first if you haven't built an image yet.)"
      )
    default:
      throw HostFailure(
        .ambiguousInstance(candidates: instances.map(\.name), resolution: "<NAME>"),
        "Multiple instances exist. Specify one: "
          + instances.map(\.name.rawValue).joined(separator: ", "))
    }
  }

  /// Serialize mutations of one instance through its shared lock path. The lock
  /// lives in the instance directory, which `destroy` removes while holding it:
  /// locking never recreates it, and a waiter whose instance was destroyed fails
  /// instead of acting on it.
  package static func lock(_ instance: Instance) throws(HostError) -> FileLock {
    guard let lock = try FileLock.siblingInExistingDirectory(of: MachineSidecar.path(instance))
    else { throw HostError("Instance '\(instance.name)' no longer exists") }
    return lock
  }
}

extension MachineSidecar {
  package func save(_ instance: Instance) throws {
    try StateStore.writeInstanceFile(self, to: Self.path(instance))
  }

  package static func load(_ instance: Instance) throws -> MachineSidecar {
    guard let sidecar = try loadIfPresent(instance) else {
      throw HostError(
        "Instance '\(instance.name)' has no Apple sandbox record at \(path(instance))")
    }
    return sidecar
  }
}

extension Owner {
  /// Only `setup` creates the owner record. A `data_dir` a default (Lima or
  /// Firecracker) build also uses is refused: that build's purge would
  /// delete this backend's ownership records.
  package static func loadOrInit(_ config: IsoConfig) throws -> Owner {
    if try StateStore.readControlFile(path(config)) != nil { return try load(config) }
    let foreign = ["images", "instances", "vm_key", "lima-builder.yaml", "vmlinux", "firecracker"]
    if let name = foreign.first(where: {
      FileManager.default.fileExists(atPath: config.dataDirectory.appending($0).path)
    }) {
      throw RuntimeError.identityConflict(
        "data_dir \(config.dataDirectory) already holds \(name) from a default iso build; refusing to share it. Use a separate data_dir and --config."
      )
    }
    try StateStore.ensurePrivateDirectory(config.stateRoot.path)
    let lock = try FileLock.sibling(of: path(config))
    defer { lock.release() }
    if try StateStore.readControlFile(path(config)) != nil { return try load(config) }
    let owner = Owner(
      schemaVersion: StateSchema.ownerVersion, backend: StateSchema.backend,
      ownerID: try OwnerID(randomHex(16)))
    try StateStore.writeControlFile(owner, to: path(config))
    return owner
  }
}

extension Instance {
  func save() throws {
    let json = OutputJSON.object([
      ("name", .string(name.rawValue)), ("index", .uint(UInt64(index.value))),
      ("image", .string(image.rawValue)),
    ])
    do {
      try AtomicFile.write(
        Array(json.rendered().dropLast().utf8), to: directory + "/instance.json",
        mode: .preserveExisting(default: 0o600))
    } catch {
      throw ContextError("Failed to write instance.json", cause: error)
    }
  }

  /// A new instance record under the instances directory lock: the next index after
  /// the highest (else the lowest free), and the given name, derived from the
  /// workspace basename (`-2`, `-3`… on collision), or the index.
  package static func allocate(
    _ config: IsoConfig, name: InstanceName?, image: ImageName, workspacePath: String?
  ) throws -> Instance {
    let root = config.instancesDirectory.path
    try AtomicFile.createMissingDirectories(root)
    let lock = try FileLock(path: root + "/.lock")
    defer { lock.release() }
    let reservations = try InstanceStore.reservations(config)
    let instances = reservations.instances
    let used = Set(instances.map(\.index))
    var index: InstanceIndex?
    if let highest = instances.map(\.index.value).max(), highest < InstanceIndex.maximum,
      let next = InstanceIndex(highest + 1), !used.contains(next)
    {
      index = next
    } else {
      index = (0...InstanceIndex.maximum).lazy.compactMap { InstanceIndex($0) }
        .first { !used.contains($0) }
    }
    guard let index else { throw HostError("All 253 instance slots are in use") }
    let resolved: InstanceName
    if let name {
      resolved = name
    } else if let workspacePath {
      let basename = URL(fileURLWithPath: workspacePath).standardized.lastPathComponent
      resolved = try uniqueName(
        sanitizedBasename(basename == "/" ? "workspace" : basename), reservations.names)
    } else {
      resolved = try InstanceName(index.description)
    }
    if reservations.names.contains(InstanceStore.reservationKey(resolved.rawValue)) {
      throw HostError("Instance '\(resolved)' already exists")
    }
    let instance = Instance(
      name: resolved, index: index, directory: root + "/" + resolved.rawValue, image: image)
    // Exclusive: an existing entry of any kind is a collision, never reused.
    // Owner-only: the instance holds its pinned key, guest env snapshot and
    // proxy tokens.
    guard mkdir(instance.directory, 0o700) == 0 else {
      throw errno == EEXIST
        ? HostError("Instance '\(resolved)' already exists")
        : HostError.posix("Failed to create directory", instance.directory)
    }
    var created = stat()
    guard lstat(instance.directory, &created) == 0, created.st_mode & S_IFMT == S_IFDIR else {
      throw HostError.posix("Failed to inspect", instance.directory)
    }
    do {
      try instance.save()
    } catch {
      // Remove only the directory this attempt created, and only if empty
      // apart from what it wrote.
      var now = stat()
      if lstat(instance.directory, &now) == 0, now.st_ino == created.st_ino,
        now.st_dev == created.st_dev
      {
        unlink(instance.directory + "/instance.json")
        rmdir(instance.directory)
      }
      throw error
    }
    return instance
  }

  /// `[A-Za-z0-9_-]` kept, anything else `-`, at most 60 bytes.
  package static func sanitizedBasename(_ name: String) -> String {
    var out = ""
    for scalar in name.unicodeScalars {
      let keep =
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
        || ("0"..."9").contains(scalar) || scalar == "-" || scalar == "_"
      out.unicodeScalars.append(keep ? scalar : "-")
    }
    return out.isEmpty ? "workspace" : String(out.prefix(60))
  }

  /// `taken` holds reservation keys (`InstanceStore.reservationKey`).
  static func uniqueName(_ base: String, _ taken: Set<String>) throws -> InstanceName {
    let key = InstanceStore.reservationKey
    if !taken.contains(key(base)) { return try InstanceName(base) }
    for n in 2...99 where !taken.contains(key("\(base)-\(n)")) {
      return try InstanceName("\(base)-\(n)")
    }
    throw HostError("Could not find unique instance name for '\(base)'")
  }

  /// `iso restore`: the lineage follows the restored image.
  package func withImage(_ image: ImageName) throws -> Instance {
    let updated = Instance(name: name, index: index, directory: directory, image: image)
    try updated.save()
    return updated
  }
}

package func randomHex(_ count: Int) -> String {
  var bytes = [UInt8](repeating: 0, count: count)
  arc4random_buf(&bytes, count)
  return bytes.map { String(format: "%02x", $0) }.joined()
}
