import Darwin
import Foundation
import IsoConfiguration
import IsoCore

/// Memory, vCPUs and disk, in the units admission compares.
package struct FanoutResources: Sendable, Equatable {
  package var memoryMiB: UInt64
  package var vcpus: UInt64
  package var diskGiB: UInt64

  package init(memoryMiB: UInt64, vcpus: UInt64, diskGiB: UInt64) {
    self.memoryMiB = memoryMiB
    self.vcpus = vcpus
    self.diskGiB = diskGiB
  }

  package static let zero = FanoutResources(memoryMiB: 0, vcpus: 0, diskGiB: 0)

  /// What one branch asks for: the configured VM size, with the template
  /// size as disk headroom for its copy-on-write clone.
  package static func perBranch(_ config: IsoConfig) -> FanoutResources {
    FanoutResources(
      memoryMiB: UInt64(config.vm.memory.mib.value), vcpus: UInt64(config.vm.vcpuCount),
      diskGiB: UInt64(config.vm.templateSize.value))
  }

  package init(_ reserve: FanoutReserve) {
    self.init(
      memoryMiB: UInt64(reserve.memoryMiB), vcpus: UInt64(reserve.vcpus),
      diskGiB: UInt64(reserve.diskGiB))
  }
}

/// All-or-nothing admission for `iso run --fanout N` (no partial admission):
/// N branches fit only if `N × per-branch ≤ host − leased − reserve` for
/// memory, vCPUs and disk alike.
package struct FanoutAdmission: Sendable, Equatable {
  package let requested: Int
  package let perBranch: FanoutResources
  package let host: FanoutResources
  package let leased: FanoutResources
  package let reserve: FanoutResources

  package init(
    requested: Int, perBranch: FanoutResources, host: FanoutResources, leased: FanoutResources,
    reserve: FanoutResources
  ) {
    self.requested = requested
    self.perBranch = perBranch
    self.host = host
    self.leased = leased
    self.reserve = reserve
  }

  /// Capacity left for fan-out; never negative.
  package var available: FanoutResources {
    func left(_ total: UInt64, _ used: UInt64, _ held: UInt64) -> UInt64 {
      let (afterUse, under) = total.subtractingReportingOverflow(used)
      if under { return 0 }
      let (afterReserve, short) = afterUse.subtractingReportingOverflow(held)
      return short ? 0 : afterReserve
    }
    return FanoutResources(
      memoryMiB: left(host.memoryMiB, leased.memoryMiB, reserve.memoryMiB),
      vcpus: left(host.vcpus, leased.vcpus, reserve.vcpus),
      diskGiB: left(host.diskGiB, leased.diskGiB, reserve.diskGiB))
  }

  /// The largest N that fits on every resource.
  package var largestFit: Int {
    let free = available
    func fit(_ free: UInt64, _ each: UInt64) -> UInt64 { each == 0 ? .max : free / each }
    let fits = min(
      fit(free.memoryMiB, perBranch.memoryMiB), fit(free.vcpus, perBranch.vcpus),
      fit(free.diskGiB, perBranch.diskGiB))
    return Int(min(fits, UInt64(FanoutBranchIndex.maximum)))
  }

  package var admitted: Bool { requested <= largestFit }

  /// Which resources the request exceeds, for the refusal message.
  package var shortfalls: [String] {
    let free = available
    let n = UInt64(requested)
    var out: [String] = []
    func check(_ name: String, _ each: UInt64, _ free: UInt64, _ unit: String) {
      let (need, overflow) = each.multipliedReportingOverflow(by: n)
      if overflow || need > free {
        out.append(
          "\(name): need \(requested) × \(each) = \(overflow ? "overflow" : "\(need)") \(unit), \(free) \(unit) free"
        )
      }
    }
    check("memory", perBranch.memoryMiB, free.memoryMiB, "MiB")
    check("vCPUs", perBranch.vcpus, free.vcpus, "")
    check("disk", perBranch.diskGiB, free.diskGiB, "GiB")
    return out
  }

  package var lines: [String] {
    [
      "Admission: \(requested) branch(es) × \(perBranch.memoryMiB) MiB, \(perBranch.vcpus) vCPUs, \(perBranch.diskGiB) GiB disk",
      "  host:     \(host.memoryMiB) MiB, \(host.vcpus) vCPUs, \(host.diskGiB) GiB disk free",
      "  leased:   \(leased.memoryMiB) MiB, \(leased.vcpus) vCPUs (running VMs)",
      "  reserve:  \(reserve.memoryMiB) MiB, \(reserve.vcpus) vCPUs, \(reserve.diskGiB) GiB disk (run.fanout.reserve)",
      "  decision: \(admitted ? "admit" : "refuse") (largest N that fits: \(largestFit))",
    ]
  }
}

/// What this Mac has and what running VMs hold, read from host facts only.
package enum FanoutHostProbe {
  package static func capacity(stateRoot: String) -> FanoutResources {
    let memory = ProcessInfo.processInfo.physicalMemory >> 20
    let cpus = UInt64(max(0, ProcessInfo.processInfo.activeProcessorCount))
    var disk: UInt64 = 0
    var info = statfs()
    // The nearest existing ancestor of the state root holds the clones.
    var path = stateRoot
    while statfs(path, &info) != 0, path != "/" {
      path = (path as NSString).deletingLastPathComponent
    }
    if statfs(path, &info) == 0 {
      disk = (UInt64(info.f_bavail) * UInt64(info.f_bsize)) >> 30
    }
    return FanoutResources(memoryMiB: memory, vcpus: cpus, diskGiB: disk)
  }

  /// The invoking user's `~/.iso/run/leases`, as iso-sandbox writes it.
  package static var leaseDirectory: String {
    let home = getpwuid(getuid()).flatMap { $0.pointee.pw_dir.map { String(cString: $0) } }
    return (home ?? NSHomeDirectory()) + "/.iso/run/leases"
  }

  /// Memory and vCPUs held by live leases (`iso.vm-lease/v1`): only a lease
  /// whose lock another process holds counts; stale or malformed ones do not.
  package static func leased(directory: String = leaseDirectory) -> FanoutResources {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
      return .zero
    }
    var total = FanoutResources.zero
    for name in names.filter({ $0.hasSuffix(".json") }).sorted().prefix(8_192) {
      guard let lease = live(directory + "/" + name) else { continue }
      total.memoryMiB += lease.memoryMiB
      total.vcpus += lease.vcpus
    }
    return total
  }

  static func live(_ path: String) -> FanoutResources? {
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var status = stat()
    guard fstat(fd, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG,
      status.st_uid == getuid()
    else { return nil }
    // Only contention proves a holder; a successful probe is released.
    if flock(fd, LOCK_SH | LOCK_NB) == 0 {
      _ = flock(fd, LOCK_UN)
      return nil
    }
    guard errno == EWOULDBLOCK,
      let bytes = try? StateStore.readBounded(fd, path: path, limit: 4_096, tooLarge: "")
    else { return nil }
    return parse(bytes)
  }

  package static func parse(_ bytes: [UInt8]) -> FanoutResources? {
    guard bytes.count <= 4_096,
      let object = try? JSONSerialization.jsonObject(with: Data(bytes)) as? [String: Any],
      object["schema"] as? String == "iso.vm-lease/v1",
      let cpus = object["cpus"] as? Int, (0...1_024).contains(cpus),
      let memory = object["memory_mib"] as? Int, (0...(1 << 24)).contains(memory)
    else { return nil }
    return FanoutResources(memoryMiB: UInt64(memory), vcpus: UInt64(cpus), diskGiB: 0)
  }

  package static func admission(_ config: IsoConfig, requested: Int) -> FanoutAdmission {
    FanoutAdmission(
      requested: requested, perBranch: .perBranch(config),
      host: capacity(stateRoot: config.stateRoot.path), leased: leased(),
      reserve: FanoutResources(config.run.fanout.reserve))
  }
}

/// `iso run --fanout N --dry-run --json` (`kind: fanout_preview`).
package struct FanoutPreview: Sendable, Equatable, Encodable {
  package static let schemaVersion = 1
  package let agent: String
  package let adapter: String
  package let image: String
  package let workspace: String
  package let instances: [String]
  package let check: Bool
  package let admission: FanoutAdmission

  package init(
    agent: String, adapter: String, image: String, workspace: String, instances: [String],
    check: Bool, admission: FanoutAdmission
  ) {
    self.agent = agent
    self.adapter = adapter
    self.image = image
    self.workspace = workspace
    self.instances = instances
    self.check = check
    self.admission = admission
  }

  struct Resources: Encodable {
    let memoryMiB: UInt64
    let vcpus: UInt64
    let diskGiB: UInt64
    init(_ value: FanoutResources) {
      memoryMiB = value.memoryMiB
      vcpus = value.vcpus
      diskGiB = value.diskGiB
    }
    enum CodingKeys: String, CodingKey {
      case vcpus
      case memoryMiB = "memory_mib"
      case diskGiB = "disk_gib"
    }
  }

  enum CodingKeys: String, CodingKey {
    case kind, agent, adapter, image, workspace, instances, check, admitted, host, leased, reserve
    case schemaVersion = "schema_version"
    case branches
    case perBranch = "per_branch"
    case largestFit = "largest_fit"
  }

  package func encode(to encoder: any Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    try values.encode(Self.schemaVersion, forKey: .schemaVersion)
    try values.encode("fanout_preview", forKey: .kind)
    try values.encode(agent, forKey: .agent)
    try values.encode(adapter, forKey: .adapter)
    try values.encode(image, forKey: .image)
    try values.encode(workspace, forKey: .workspace)
    try values.encode(admission.requested, forKey: .branches)
    try values.encode(instances, forKey: .instances)
    try values.encode(check, forKey: .check)
    try values.encode(Resources(admission.perBranch), forKey: .perBranch)
    try values.encode(Resources(admission.host), forKey: .host)
    try values.encode(Resources(admission.leased), forKey: .leased)
    try values.encode(Resources(admission.reserve), forKey: .reserve)
    try values.encode(admission.admitted, forKey: .admitted)
    try values.encode(admission.largestFit, forKey: .largestFit)
  }
}
