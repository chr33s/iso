import Foundation
import IsoConfiguration
import IsoCore
import Synchronization

/// The concrete Apple Containerization backend, accessed through `iso-sandbox`.
/// Read probes establish runtime state; lifecycle extensions perform mutations.
package final class AppleBackend: Sendable {
  package static let name = "apple-container"

  package let config: IsoConfig
  package let environment: [String: String]
  package let diagnostics: Diagnostics
  let executable: String?
  /// Resolved and qualified once per process; a resolution failure is not
  /// cached, so the next call retries.
  private let cachedRuntime = Mutex<SandboxRuntime?>(nil)
  private let runtimeFactory: @Sendable () throws(RuntimeError) -> SandboxRuntime
  /// Set only for the host service: the sole writer of service-managed instances.
  let serviceWriter: Bool
  /// How long a booted Core AI sandbox waits for a guest report that covers
  /// the requested kinds (the owner re-probes meanwhile).
  let coreAIProbeWait: Duration

  package init(
    config: IsoConfig, environment: [String: String], executable: String?,
    diagnostics: Diagnostics = Diagnostics(verbosity: 0),
    coreAIProbeWait: Duration = .seconds(20)
  ) {
    self.config = config
    self.environment = environment
    self.diagnostics = diagnostics
    self.executable = executable
    serviceWriter = false
    self.coreAIProbeWait = coreAIProbeWait
    runtimeFactory = { () throws(RuntimeError) in
      try SandboxRuntime.open(config, environment: environment, executable: executable)
    }
  }

  init(
    config: IsoConfig, environment: [String: String],
    diagnostics: Diagnostics = Diagnostics(verbosity: 0), serviceWriter: Bool = false,
    coreAIProbeWait: Duration = .seconds(20),
    runtime: @escaping @Sendable () throws(RuntimeError) -> SandboxRuntime
  ) {
    self.config = config
    self.environment = environment
    self.diagnostics = diagnostics
    executable = nil
    self.serviceWriter = serviceWriter
    self.coreAIProbeWait = coreAIProbeWait
    runtimeFactory = runtime
  }

  /// This backend as the host service's: the only writer allowed to mutate
  /// instances the service has adopted.
  package func asServiceWriter() -> AppleBackend {
    let base = self
    return AppleBackend(
      config: config, environment: environment, diagnostics: diagnostics, serviceWriter: true,
      coreAIProbeWait: coreAIProbeWait, runtime: { () throws(RuntimeError) in try base.runtime() })
  }

  func requireWriter(_ instance: Instance) throws {
    guard !serviceWriter else { return }
    let adopted: InstanceID?
    do { adopted = try ServiceAdoption.load(instance) } catch {
      throw ContextError(
        "Instance '\(instance.name)' has an unreadable host-control marker; refusing to change it outside the host service",
        cause: error)
    }
    guard let adopted else { return }
    throw HostError(
      "Instance '\(instance.name)' is managed by the host service (instance \(adopted)); use `iso host vm <start|stop|destroy|resize|commit|restore> local \(instance.name)`"
    )
  }

  /// The same runtime (resolved and qualified at most once per process)
  /// under a command's overridden configuration.
  package func reconfigured(_ config: IsoConfig) -> AppleBackend {
    let base = self
    return AppleBackend(
      config: config, environment: environment, diagnostics: diagnostics,
      serviceWriter: serviceWriter, coreAIProbeWait: coreAIProbeWait,
      runtime: { () throws(RuntimeError) in try base.runtime() })
  }

  package func runtime() throws(RuntimeError) -> SandboxRuntime {
    if let runtime = cachedRuntime.withLock({ $0 }) { return runtime }
    let runtime = try runtimeFactory()
    cachedRuntime.withLock { $0 = runtime }
    return runtime
  }

  /// A running, gate-verified instance with its pinned SSH target.
  package struct Running: Sendable {
    package let instance: Instance
    package let sidecar: MachineSidecar
    package let ready: IsolationGate.Ready
    package let target: SSHTarget
    let handoffIdentity: WorkloadHandoff.Identity?
    /// The owner's computer-use counts when it was observed running, for
    /// the audit `iso stop` records.
    package let computerUse: ComputerUseCounts

    init(
      instance: Instance, sidecar: MachineSidecar, ready: IsolationGate.Ready, target: SSHTarget,
      handoffIdentity: WorkloadHandoff.Identity?, computerUse: ComputerUseCounts = .none
    ) {
      self.instance = instance
      self.sidecar = sidecar
      self.ready = ready
      self.target = target
      self.handoffIdentity = handoffIdentity
      self.computerUse = computerUse
    }
  }

  package func ownedSidecar(_ instance: Instance) throws -> MachineSidecar {
    let owner = try Owner.load(config)
    if let journal = try Journal.loadIfPresent(instance) {
      throw RuntimeError.operationUncertain(
        "instance '\(instance.name)' has an unfinished \(journal.op.describe); \(journal.op.recoveryHint(instance.name))"
      )
    }
    guard let sidecar = try MachineSidecar.loadIfPresent(instance) else {
      throw HostError(
        "Instance '\(instance.name)' has no Apple sandbox record at \(MachineSidecar.path(instance))"
      )
    }
    try sidecar.checkOwner(owner)
    return sidecar
  }

  /// For listings: true only for a running sandbox; a missing record is
  /// stopped; a pending journal or a booting sandbox is an error.
  package func probeRunning(_ instance: Instance) throws -> Bool {
    if let journal = try Journal.loadIfPresent(instance) {
      throw RuntimeError.operationUncertain(
        "instance '\(instance.name)' has an unfinished \(journal.op.describe)")
    }
    guard let sidecar = try MachineSidecar.loadIfPresent(instance) else { return false }
    switch try runtime().namespace(sidecar.kind).status(sidecar.machineID) {
    case .running: return true
    case .stopped, .crashed: return false
    case .booting: throw RuntimeError.operationUncertain("sandbox \(sidecar.machineID) is booting")
    }
  }

  /// For listings: `probeRunning` plus, for a running filtered sandbox, the host-side
  /// half of its readiness proof (boot, policy, owner, companion, broker and tunnel
  /// processes, signed replies). Never connects to the guest; `asRunning` adds
  /// the guest-loopback proofs.
  package func probeHealth(_ instance: Instance) throws -> InstanceHealth {
    guard try probeRunning(instance) else { return .stopped }
    try NetworkPolicy.enforce(instance, config: config)
    guard config.egress == .filtered else { return .running }
    let sidecar = try ownedSidecar(instance)
    let runtime = try runtime()
    let observed = try observe(runtime, sidecar)
    guard observed.status == .running else {
      throw RuntimeError.operationUncertain(
        "sandbox \(sidecar.machineID) is \(observed.status.rawValue)")
    }
    do {
      _ = try filteredIdentity(
        instance, sidecar: sidecar, runtime: runtime, observed: observed,
        scope: .host, proof: .composite)
      return .running
    } catch let failure as ReadinessFailure {
      return .unhealthy(InstanceUnhealthy(instance.name, cause: failure.cause))
    }
  }

  package func isRunning(_ instance: Instance) -> Bool {
    guard let sidecar = try? MachineSidecar.loadIfPresent(instance),
      let runtime = try? runtime(),
      let status = try? runtime.namespace(sidecar.kind).status(sidecar.machineID)
    else { return false }
    return status == .running
  }

  /// Nil when stopped; a running sandbox must pass qualification and the
  /// isolation gate before its SSH target is handed out.
  package func asRunning(_ instance: Instance) throws -> Running? {
    try asRunning(instance, proof: .composite)
  }

  /// Intentional bootstrap may establish/replace brokers. It still retains and
  /// rechecks the original boot, policy, owner, target and egress signer.
  package func asBootstrapRunning(_ instance: Instance) throws -> Running? {
    try asRunning(instance, proof: .transport)
  }

  package func completeBootstrap(_ preparation: Running) throws -> Running {
    try preparation.target.requireHandoff()
    guard let running = try asRunning(preparation.instance) else {
      throw HostError("FILTERED_HANDOFF_NOT_READY: instance stopped during preparation")
    }
    try WorkloadHandoff.requireTransport(preparation, running)
    return running
  }

  enum HandoffProof: Sendable {
    case composite, transport

    func brokerKeys(_ prove: () throws -> [ProxyProvider: String]) rethrows -> [ProxyProvider:
      String]
    {
      switch self {
      case .composite: try prove()
      case .transport: [:]
      }
    }
  }

  private func asRunning(_ instance: Instance, proof: HandoffProof) throws -> Running? {
    try HandoffFence.require(instance)
    let sidecar = try ownedSidecar(instance)
    let runtime = try runtime()
    let observed = try observe(runtime, sidecar)
    auditEndedBoots(
      instance, createdWithGuestComputerUse: sidecar.guestComputerUse != nil,
      observed.endedBoots)
    switch observed.status {
    case .stopped: return nil
    case .crashed, .booting:
      throw RuntimeError.operationUncertain(
        "sandbox \(sidecar.machineID) is \(observed.status.rawValue)")
    case .running: break
    }
    do {
      let policy = try NetworkPolicy.enforce(instance, config: config)
      _ = try runtime.requireQualified()
      let ready = try observed.gate(
        try expected(sidecar, runtime, networkPolicy: policy.brokeredDigest))
      let target = try pinnedTarget(instance, ready, user: sidecar.guestUser, runtime: runtime)
      let handoffIdentity = try filteredIdentity(
        instance, sidecar: sidecar, runtime: runtime, observed: observed,
        scope: .guest(target), proof: proof)
      let expected = Running(
        instance: instance, sidecar: sidecar, ready: ready, target: target,
        handoffIdentity: handoffIdentity, computerUse: observed.computerUse)
      let checkedTarget = WorkloadHandoff.bind(expected) {
        try self.asRunning(instance, proof: proof)
      }
      return Running(
        instance: instance, sidecar: sidecar, ready: ready, target: checkedTarget,
        handoffIdentity: handoffIdentity, computerUse: observed.computerUse)
    } catch let failure as ReadinessFailure {
      throw InstanceUnhealthy(instance.name, cause: failure.cause)
    } catch {
      throw Self.unreachable(instance.name, cause: error)
    }
  }

  static func unreachable(_ instance: InstanceName, cause: any Error) -> ContextError {
    ContextError(
      "Instance '\(instance)' is running but cannot be reached safely; `iso stop \(instance)` stops it without connecting to the guest",
      cause: cause)
  }

  /// The filtered half of the handoff proof; nil for other egress modes.
  /// Readiness failures are `ReadinessFailure`, so callers can report the
  /// instance unhealthy; an unreadable boot-policy record is not one.
  private func filteredIdentity(
    _ instance: Instance, sidecar: MachineSidecar, runtime: SandboxRuntime,
    observed: Observed, scope: FilteredReadiness.Scope, proof: HandoffProof
  ) throws -> WorkloadHandoff.Identity? {
    guard config.egress == .filtered else { return nil }
    let sandboxDir = runtime.namespace(sidecar.kind).directory(sidecar.machineID)
    let bootPolicy = try FilteredHandoff.recordedPolicy(instance)
    let live = EgressLease.liveIdentity(at: sandboxDir + "/live.json")
    return try ReadinessFailure.wrapping {
      if let failure = FilteredHandoff.prove(
        filtered: true,
        recordedBootID: bootPolicy?.bootID,
        liveBootID: observed.bootID,
        ownerLockHeld: EgressLease.ownerLockHeld(at: sandboxDir + "/owner.lock"),
        companionAlive: ProxyLauncher.recordedProcessAlive(
          ProxyLauncher.pidPath(instance, "egress"), expect: .egress),
        tunnelAlive: TunnelIdentity.verify(instance, "egress", address: scope.address),
        advertisedProtocol: runtime.advertisedProtocol,
        recordedPolicyHash: bootPolicy?.policyHash,
        wantedPolicyHash: NetworkPolicy.make(config).policyHash,
        ownerMatches: live?.bootID == observed.bootID
          && live?.pid == sidecar.lastObservedOwnerPID && live?.pid == observed.ownerPID
      ) {
        throw HostError(
          "FILTERED_EGRESS_NOT_READY: \(failure) for '\(instance.name)'. The VM is still running; `iso stop \(instance.name)` does not connect to the guest."
        )
      }
      guard let bootPolicy else {
        throw HostError("FILTERED_EGRESS_NOT_READY: missing boot policy; restart the instance")
      }
      let egressKey =
        switch scope {
        case .host: try FilteredReadiness.requireDirect(instance, policy: bootPolicy)
        case .guest(let target):
          try FilteredReadiness.require(
            instance, target: target, environment: environment, policy: bootPolicy)
        }
      let brokerKeys = try proof.brokerKeys {
        try BrokerReadiness.requireAll(
          instance, config: config, scope: scope, environment: environment, policy: bootPolicy)
      }
      if case .composite = proof {
        try ModelTunnelReadiness.require(instance, config: config, scope: scope)
      }
      return .init(policy: bootPolicy, egressKey: egressKey.encoded, brokerKeys: brokerKeys)
    }
  }

  /// The pinned target of an instance whatever its state:
  /// qualification and the isolation gate still apply, so a
  /// stopped sandbox yields an error rather than a target.
  package func sshTarget(_ instance: Instance) throws -> SSHTarget {
    let (runtime, sidecar, ready) = try gated(instance)
    return try pinnedTarget(instance, ready, user: sidecar.guestUser, runtime: runtime)
  }

  /// A fresh gate pass for an instance's current boot (no guest connection).
  private func gated(_ instance: Instance) throws
    -> (runtime: SandboxRuntime, sidecar: MachineSidecar, ready: IsolationGate.Ready)
  {
    let sidecar = try ownedSidecar(instance)
    let runtime = try runtime()
    let observed = try observe(runtime, sidecar)
    _ = try runtime.requireQualified()
    let recorded = try NetworkPolicy.load(instance)
    let ready = try observed.gate(
      try expected(sidecar, runtime, networkPolicy: recorded?.brokeredDigest))
    return (runtime, sidecar, ready)
  }

  /// `sshTarget` for giving a client access to the guest: refused while the
  /// instance is fenced, like every other workload handoff.
  package func accessTarget(_ instance: Instance) throws -> SSHTarget {
    try HandoffFence.require(instance)
    return try sshTarget(instance)
  }

  /// The gate-approved address of a vmnet instance's current boot (no
  /// guest connection); a brokered boot has none.
  package func vmnetAddress(_ instance: Instance) throws -> IPv4Address {
    guard case .vmnet(let address) = try gated(instance).ready.route else {
      throw RuntimeError.networkIsolation("instance '\(instance.name)' is not on vmnet")
    }
    return address
  }

  /// `iso status NAME` text for a running instance, without the usage line.
  package func describe(_ running: Running) throws -> String {
    let sidecar = try ownedSidecar(running.instance)
    let runtime = try runtime()
    let identity: String
    switch runtime.qualification {
    case .success(let value): identity = value
    case .failure(let error): identity = "unqualified (\(error))"
    }
    if sidecar.kind == .macos {
      return try macDescribe(running, runtime: runtime, identity: identity)
    }
    let inspection = try runtime.inspect(sidecar.machineID)
    if case .brokered(let route) = running.ready.route {
      let view = try brokeredView(running)
      let policy = view?.policy
      return """
        Instance '\(running.instance.name)' (\(inspection.status.rawValue))
          Backend: apple-container (iso-sandbox)
          Runtime: \(identity)
          Sandbox: \(sidecar.machineID)
          Network: brokered (\(route.networkDevices) network devices; host reaches the guest only over its vsock SSH stream)
          Network policy: \(route.networkPolicy) (channel \(route.channelPolicy))
          Egress: \(policy.map { $0.publicEgress.map { "\($0.profile) to \($0.allowedHosts.count) approved hosts on port 443" } ?? "none" } ?? "unavailable")
          Provider brokers: \(policy.map { $0.providerGrants.isEmpty ? "none" : $0.providerGrants.joined(separator: ", ") } ?? "unavailable")
          Local services: \(policy.map { $0.localServices.isEmpty ? "none" : $0.localServices.map { "\($0.name) (guest 127.0.0.1:\($0.guestPort) -> host \($0.hostAddress):\($0.hostPort))" }.joined(separator: ", ") } ?? "unavailable")
          vCPUs: \(inspection.record.cpus)
          Memory: \(inspection.record.memoryBytes / (1 << 20)) MiB
          Disk: \(Self.gib(inspection.disk.logicalBytes)) GiB (\(Self.gib(inspection.disk.allocatedBytes)) GiB allocated)
          Address: none (host key \(sidecar.hostKeyFingerprint))
          Workspace: copied (no live mounts)
        """
    }
    let ip = inspection.ipv4?.description ?? "unavailable"
    let network =
      inspection.effective?.interfaces.first.map { sanitizeForDisplay($0.network) } ?? "unavailable"
    return """
      Instance '\(running.instance.name)' (\(inspection.status.rawValue))
        Backend: apple-container (iso-sandbox)
        Runtime: \(identity)
        Sandbox: \(sidecar.machineID)
        Network: \(network) (dedicated)
        vCPUs: \(inspection.record.cpus)
        Memory: \(inspection.record.memoryBytes / (1 << 20)) MiB
        Disk: \(Self.gib(inspection.disk.logicalBytes)) GiB (\(Self.gib(inspection.disk.allocatedBytes)) GiB allocated)
        Address: \(ip) (host key \(sidecar.hostKeyFingerprint))
        Workspace: copied (no live mounts)
      """
  }

  /// Longest guest console line passed on.
  package static let maxLogLine = 64 << 10

  /// Guest console output, one sanitized line per call. A snapshot is
  /// spooled (runtime stdout and stderr together) and printed only after the
  /// runtime succeeds; following streams stdout lines and forwards stderr.
  package func streamLogs(
    _ running: Running, follow: Bool, line emit: (String) throws -> Void, stderr: (String) -> Void
  ) throws {
    let sidecar = try ownedSidecar(running.instance)
    guard sidecar.kind == .linux else {
      throw HostError(
        "`iso logs` reads the Linux guest console; macOS guests have none. Use `iso exec \(running.instance.name) -- log show --last 10m` instead"
      )
    }
    let runtime = try runtime()
    let decode = { (bytes: [UInt8]) in sanitizeForDisplay(String(decoding: bytes, as: UTF8.self)) }
    try running.target.requireHandoff()
    if follow {
      var out = BoundedLineSplitter(limit: Self.maxLogLine)
      var err = BoundedLineSplitter(limit: Self.maxLogLine)
      let termination = try runtime.logs(sidecar.machineID, follow: true) { stream, bytes in
        if stream == .stdout {
          try out.feed(bytes) { try emit(decode($0)) }
        } else {
          err.feed(bytes) { stderr(decode($0)) }
        }
      }
      try out.finish { try emit(decode($0)) }
      err.finish { stderr(decode($0)) }
      guard termination == .exited(0) else {
        throw HostError("`iso-sandbox logs` \(Self.exitDescription(termination))")
      }
      return
    }
    var spool: [UInt8] = []
    let termination = try runtime.logs(sidecar.machineID, follow: false) { _, bytes in
      spool.append(contentsOf: bytes)
    }
    guard termination == .exited(0) else {
      throw HostError("`iso-sandbox logs` failed: \(decode(Array(spool.suffix(2048))))")
    }
    var splitter = BoundedLineSplitter(limit: Self.maxLogLine)
    try splitter.feed(spool[...]) { try emit(decode($0)) }
    try splitter.finish { try emit(decode($0)) }
  }

  static func exitDescription(_ termination: ProcessRunner.Termination) -> String {
    switch termination {
    case .exited(let code): "exited with status \(code)"
    case .signaled: "was terminated by a signal"
    }
  }

  /// The running instance a command acts on: the named one (which must be
  /// running), or the only running instance.
  package func resolveRunning(_ name: InstanceName?, instances: [Instance]) throws -> Running {
    if let name {
      guard let instance = instances.first(where: { $0.name == name }) else {
        throw HostFailure(
          .instanceNotFound,
          "No instance named '\(name)'.\nCreate one with: iso up . --name \(name)")
      }
      guard let running = try asRunning(instance) else {
        throw HostFailure(
          .instanceNotRunning(name),
          "Instance '\(name)' is not running.\nStart it with: iso start \(name)")
      }
      return running
    }
    let running = instances.filter { isRunning($0) }
    let stopped = instances.filter { !running.contains($0) }
    switch running.count {
    case 1:
      guard let target = try asRunning(running[0]) else {
        throw HostError("Instance stopped unexpectedly while resolving")
      }
      return target
    case 0 where stopped.count == 1:
      let name = stopped[0].name
      throw HostFailure(
        .instanceNotRunning(name),
        "Instance '\(name)' exists but is stopped.\nStart it with: iso start \(name)")
    case 0 where stopped.isEmpty:
      throw HostFailure(
        .instanceNotFound,
        "No instances found.\nCreate one with: iso up\n(Run `iso setup` first if you haven't built an image yet.)"
      )
    case 0:
      throw HostFailure(
        .instanceNotRunning(nil),
        "No running instances. Stopped: \(stopped.map(\.name.rawValue).joined(separator: ", "))\nStart one with: iso start <name>"
      )
    default:
      throw HostFailure(
        .ambiguousInstance(candidates: running.map(\.name), resolution: "<NAME>"),
        "Multiple running instances. Specify one: \(running.map(\.name.rawValue).joined(separator: ", "))"
      )
    }
  }

  /// Tenths of a GiB, truncated: `12.3`.
  static func gib(_ bytes: UInt64) -> String {
    let tenths = bytes.multipliedFullWidth(by: 10)
    let value = UInt64((UInt128(tenths.high) << 64 | UInt128(tenths.low)) / (1 << 30))
    return "\(value / 10).\(value % 10)"
  }
}

/// An error with added context, rendered like anyhow's `{:?}`:
/// the context, then `Caused by:` and the cause.
package struct ContextError: Error, CustomStringConvertible {
  package let context: String
  package let cause: any Error

  package init(_ context: String, cause: any Error) {
    self.context = context
    self.cause = cause
  }

  package var description: String {
    var causes: [String] = []
    var next: (any Error)? = cause
    while let error = next {
      if let wrapped = error.contextError {
        causes.append(wrapped.context)
        next = wrapped.cause
      } else {
        causes.append("\(error)")
        next = nil
      }
    }
    if causes.count == 1 { return "\(context)\n\nCaused by:\n    \(causes[0])" }
    return "\(context)\n\nCaused by:\n"
      + causes.enumerated().map { "    \($0.offset): \($0.element)" }.joined(separator: "\n")
  }

  /// anyhow `{:#}`: context and causes joined by `: `.
  package var alternate: String {
    var parts = [context]
    var next: (any Error)? = cause
    while let error = next {
      if let wrapped = error.contextError {
        parts.append(wrapped.context)
        next = wrapped.cause
      } else {
        parts.append("\(error)")
        next = nil
      }
    }
    return parts.joined(separator: ": ")
  }
}

/// An instance whose failed restart could not be confirmed stopped
/// (LIFE-01): no workload handoff is made to it until a confirmed stop (or
/// destroy) reconciles it. The marker is host-owned control state.
package enum HandoffFence {
  static func path(_ instance: Instance) -> String { instance.directory + "/handoff-fence.json" }

  struct Record: Codable {
    var schema = 1
    let reason: String
    let at: String
  }

  package static func set(_ instance: Instance, reason: String) throws(HostError) {
    try StateStore.writeInstanceFile(Record(reason: reason, at: utcTimestamp()), to: path(instance))
  }

  package static func clear(_ instance: Instance) throws(HostError) {
    try StateStore.removeIfPresent(path(instance))
  }

  package static func require(_ instance: Instance) throws {
    guard let bytes = try StateStore.readControlFile(path(instance)) else { return }
    let reason =
      (try? StateStore.decode(Record.self, bytes, path: path(instance)))?.reason
      ?? "unreadable fence record"
    throw HostError(
      "Instance '\(instance.name)' is fenced: a failed start could not be confirmed stopped (\(neutralizeControls(reason))). Run `iso stop \(instance.name)` to reconcile it before using it."
    )
  }
}
