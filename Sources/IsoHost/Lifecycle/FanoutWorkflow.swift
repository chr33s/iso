import Dispatch
import Foundation
import IsoConfiguration
import IsoCore
import Synchronization

/// `iso run <agent> --fanout N`: one immutable workspace input, N disposable
/// branch instances, one headless agent per branch, an optional guest check,
/// and one stage per branch for human review. Nothing is applied here.
package struct FanoutWorkflow {
  package let run: RunWorkflow
  package let count: Int
  /// The `--check` guest command as an argv; nil when none was given.
  package let check: [String]?
  /// Starts the audited invocation of one branch.
  package let beginAudit: (FanoutSessionID, FanoutBranchIndex) -> AuditInvocation?

  package init(
    run: RunWorkflow, count: Int, check: [String]?,
    beginAudit: @escaping (FanoutSessionID, FanoutBranchIndex) -> AuditInvocation?
  ) {
    self.run = run
    self.count = count
    self.check = check
    self.beginAudit = beginAudit
  }

  var lifecycle: ProjectLifecycle { run.lifecycle }
  var context: CommandContext { run.context }
  var config: IsoConfig { context.config }
  var diagnostics: Diagnostics { context.diagnostics }

  /// The guest file each branch's shell records its process id in.
  static let agentPIDFile = "/tmp/iso-fanout-agent.pid"
  static let checkPIDFile = "/tmp/iso-fanout-check.pid"

  package enum Event {
    case admission(FanoutAdmission)
    case started(FanoutSessionRecord)
    case booted(FanoutBranch)
    case failed(FanoutBranch)
    case launched(Int)
    case finished(FanoutBranch)
    case interrupted(FanoutSessionRecord)
    case completed(FanoutSessionRecord)
  }

  /// Plan, headless compatibility and admission: everything checked before
  /// any side effect. The returned plan is reused by `execute`.
  package func preflight() throws -> (AgentLaunchPlan, FanoutAdmission) {
    let planned = try run.plan()
    if let refusal = AgentDispatch.headlessRefusal(planned, passthrough: run.forwarded) {
      throw FanoutUsageError(refusal)
    }
    let maximum = Int(config.run.fanout.max)
    guard (2...maximum).contains(count) else {
      throw FanoutUsageError("--fanout takes 2 to \(maximum) (run.fanout.max); got \(count)")
    }
    let admission = FanoutHostProbe.admission(config, requested: count)
    return (planned, admission)
  }

  package func execute(
    confirmPreparation: (String) -> Bool, report: (Event) -> Void
  ) throws -> FanoutSessionRecord {
    let (planned, admission) = try preflight()
    report(.admission(admission))
    guard admission.admitted else {
      throw HostError(
        (["Not enough host capacity for \(count) branches; nothing was started."]
          + admission.shortfalls.map { "  " + $0 }
          + [
            admission.largestFit >= 2
              ? "Retry with --fanout \(admission.largestFit), or lower run.fanout.reserve or vm sizes."
              : "Fewer than 2 branches fit; stop other VMs or lower run.fanout.reserve or vm sizes."
          ]).joined(separator: "\n"))
    }
    let directory = try run.projectDirectory()
    try run.authorizePreparation(planned, confirm: confirmPreparation)

    // SIGHUP as well: a closed terminal stops the agents and keeps the
    // instances and stages, like Ctrl-C.
    let shutdown = Shutdown.install(.closedTerminalToo)
    defer { shutdown.restore() }

    let owner = try Owner.loadOrInit(config)
    let sessionID = try FanoutStore.newID()
    let sessionDirectory = FanoutStore.sessionDirectory(config, sessionID)
    try StateStore.ensurePrivateDirectory(sessionDirectory)
    // Step 1: one immutable input for every branch, captured once.
    let input = try SharedWorkspaceInput.capture(
      root: directory, input: config.workspaceInput, stateDirectory: sessionDirectory)
    defer { input.remove() }
    diagnostics.log(.info, "Captured workspace input \(input.id) (\(input.selected) entries)")

    var branches: [FanoutBranch] = []
    for value in 1...count {
      let index = try FanoutBranchIndex(value)
      let name = try FanoutStore.instanceName(
        project: (directory as NSString).lastPathComponent, session: sessionID, branch: index)
      let runSession = try RunSessionStore.create(
        config, name: name, workspace: directory, owner: owner)
      branches.append(
        FanoutBranch(
          index: index, instance: name, runSession: runSession.sessionID, state: .pending))
    }
    var record = FanoutSessionRecord(
      schemaVersion: FanoutSessionRecord.schemaVersion, backend: StateSchema.backend,
      sessionID: sessionID, ownerID: owner.id, createdAt: Self.timestamp(), workspace: directory,
      agent: planned.definition.id.rawValue, image: planned.environment.image.rawValue,
      check: check, branches: branches, appliedBranch: nil)
    try FanoutStore.save(record, config: config)
    report(.started(record))

    var launches: [Launch] = []
    for branch in record.branches {
      // Partial failure never stops the other branches.
      guard !Shutdown.isRequested else {
        try transition(&record, branch.index, .fail(.interrupted), report: report)
        continue
      }
      let audit = beginAudit(sessionID, branch.index)
      do {
        if let launch = try boot(
          branch, planned: planned, directory: directory, input: input, audit: audit,
          record: &record, report: report)
        {
          launches.append(launch)
        } else {
          audit?.preparationFailed(.start)
        }
      } catch {
        audit?.preparationFailed(.start)
        try? fail(&record, branch.index, Self.bootFailure, error, report: report)
      }
    }

    if !launches.isEmpty && !Shutdown.isRequested {
      report(.launched(launches.count))
      let outcomes = runAgents(launches, session: sessionID)
      for outcome in outcomes {
        try record.update(outcome.index) { branch in
          branch.agentExit = outcome.agent.map(Self.code)
          branch.checkExit = outcome.check.map(Self.code)
          branch.detail = outcome.error
        }
        if outcome.interrupted {
          try transition(&record, outcome.index, .fail(.interrupted), report: report)
        } else if let agent = outcome.agent {
          try transition(&record, outcome.index, .agentExited(Self.code(agent)), report: report)
          if let check = outcome.check {
            try transition(&record, outcome.index, .checked(Self.code(check)), report: report)
          }
        } else {
          try transition(&record, outcome.index, .fail(.agent), report: report)
        }
        try markRunSession(record.branch(outcome.index), agent: outcome.agentText)
      }
    }

    if Shutdown.isRequested {
      for launch in launches {
        InteractiveSSH.stopCaptured(context.ssh, launch.running.target, pidFile: Self.agentPIDFile)
        InteractiveSSH.stopCaptured(context.ssh, launch.running.target, pidFile: Self.checkPIDFile)
        if case .running = try record.branch(launch.index).state {
          try transition(&record, launch.index, .fail(.interrupted), report: report)
        }
      }
      report(.interrupted(record))
      throw HostError(
        "Interrupted: agents stopped; branch instances and stages were kept. Clean up with `iso fanout cleanup \(sessionID)`."
      )
    }

    for launch in launches {
      switch try record.branch(launch.index).state {
      case .exited, .checked:
        stage(
          &record, launch.index, instance: launch.running.instance,
          target: launch.running.target, report: report)
      default: break
      }
      report(.finished(try record.branch(launch.index)))
    }
    try FanoutStore.save(record, config: config)
    report(.completed(record))
    return record
  }

  // MARK: Boot

  struct Launch {
    let index: FanoutBranchIndex
    let running: AppleBackend.Running
    let session: WorkloadSession
    let invocation: AgentInvocation
    let audit: AuditInvocation?
  }

  /// Boots one branch exactly as `iso run --rm` boots its instance, with the
  /// shared input; returns nil when the branch failed (recorded, not thrown).
  func boot(
    _ branch: FanoutBranch, planned: AgentLaunchPlan, directory: String,
    input: SharedWorkspaceInput, audit: AuditInvocation?, record: inout FanoutSessionRecord,
    report: (Event) -> Void
  ) throws -> Launch? {
    try transition(&record, branch.index, .boot, report: report)
    guard var session = try RunSessionStore.load(config, branch.runSession) else {
      throw HostError("run session \(branch.runSession) of branch \(branch.index) is missing")
    }
    let allocated: Instance
    do {
      allocated = try Instance.allocate(
        config, name: branch.instance, image: planned.environment.image, workspacePath: directory)
      try RunSessionStore.writeMarker(allocated, session)
      session.state = .creating
      try RunSessionStore.save(session, config: config)
    } catch {
      try fail(&record, branch.index, Self.bootFailure, error, report: report)
      return nil
    }
    var options = CreationRequest(boot: try run.bootOptions())
    options.boot.skipAgentBootstrap = planned.adapter.id == .none
    options.workspaceDirectory = directory
    options.sharedInput = input
    do {
      try lifecycle.agents.requireSelectedProvider(allocated, adapter: planned.adapter)
      try lifecycle.startInstance(allocated, options)
      guard let sidecar = try MachineSidecar.loadIfPresent(allocated) else {
        throw HostError("branch instance '\(allocated.name)' has no sandbox record")
      }
      try sidecar.markingDisposable().save(allocated)
      session.sandboxID = sidecar.machineID.rawValue
      session.state = .ready
      try RunSessionStore.save(session, config: config)
    } catch {
      lifecycle.agents.proxies.stopAll(allocated)
      session.state = .cleanupPending
      do {
        try lifecycle.backend.destroyInstance(allocated)
        session.cleanupOutcome = "start failed"
        session.state = .completed
      } catch let cleanup {
        diagnostics.warn(
          "Could not destroy branch instance '\(allocated.name)' after its start failed: \(cleanup); run `iso run-cleanup --session \(session.sessionID)`"
        )
        session.cleanupOutcome = "destroy failed"
      }
      try? RunSessionStore.save(session, config: config)
      try fail(&record, branch.index, Self.bootFailure, error, report: report)
      return nil
    }
    report(.booted(try record.branch(branch.index)))
    // Bootstrap of the workload session: the same checks `iso run` makes.
    do {
      guard let running = try context.backend.asRunning(allocated) else {
        throw HostError("branch instance '\(allocated.name)' is not running after start")
      }
      try lifecycle.agents.requireSelectedProvider(allocated, adapter: planned.adapter)
      var ssh = try lifecycle.agents.workloadSession(for: running, backend: context.backend)
      var defaults: [String] = []
      for item in planned.defaults where !ssh.env.contains(item.name.rawValue) {
        ssh.env.set(item.name.rawValue, Secret(item.value))
        defaults.append(item.name.rawValue)
      }
      if let audit {
        audit.exclude(variables: defaults)
        audit.environment(
          lifecycle.agents.auditEnvironment(
            running, action: .created,
            agent: AuditFacts.Agent(
              definitionID: planned.definition.id.rawValue,
              source: planned.source == .builtin ? .builtin : .installed,
              definitionHash: planned.definitionHash, adapterID: planned.adapter.id.rawValue,
              adapterContractVersion: planned.adapter.contractVersion),
            session: branch.runSession))
      }
      let codexAccount =
        config.codexAuth == .chatgpt && planned.adapter.id.rawValue == AgentAdapterID.codex.rawValue
      let invocation = try AgentDispatch.invocation(
        plan: planned, passthrough: run.forwarded, guestUser: running.sidecar.guestUser,
        codexAccount: codexAccount, stdinIsTerminal: false, stdoutIsTerminal: false,
        headless: true)
      try transition(&record, branch.index, .start, report: report)
      session.state = .running
      try RunSessionStore.save(session, config: config)
      return Launch(
        index: branch.index, running: running, session: ssh, invocation: invocation, audit: audit)
    } catch {
      session.state = .retained
      session.cleanupOutcome = "bootstrap failed"
      try? RunSessionStore.save(session, config: config)
      try fail(&record, branch.index, .bootstrap, error, report: report)
      return nil
    }
  }

  // MARK: Agents

  struct Outcome: Sendable {
    let index: FanoutBranchIndex
    var agent: ProcessRunner.Termination?
    var check: ProcessRunner.Termination?
    var interrupted = false
    var error: String?

    var agentText: String {
      if interrupted { return "interrupted" }
      switch agent {
      case .exited(let code)?: return "exited \(code)"
      case .signaled(let signal)?: return "signaled \(signal)"
      case nil: return "not started"
      }
    }
  }

  /// Runs every branch's agent, then its check, concurrently. Output goes to
  /// the session's bounded logs; nothing waits on a terminal.
  func runAgents(_ launches: [Launch], session: FanoutSessionID) -> [Outcome] {
    let results = Mutex<[Outcome]>([])
    let client = context.ssh
    let config = self.config
    let check = self.check
    let sessionLogs = launches.map { launch in
      (
        FanoutStore.logPath(config, session, launch.index, .agent),
        FanoutStore.logPath(config, session, launch.index, .check)
      )
    }
    DispatchQueue.concurrentPerform(iterations: launches.count) { position in
      let launch = launches[position]
      var outcome = Outcome(index: launch.index)
      do {
        let log = try FanoutLog(path: sessionLogs[position].0)
        outcome.agent = try InteractiveSSH.runCaptured(
          client, launch.session, launch.invocation.argv,
          workingDirectory: launch.invocation.workingDirectory, pidFile: Self.agentPIDFile,
          audit: launch.audit, cancelled: { Shutdown.isRequested },
          sink: { _, bytes in log.append(bytes) })
        if Shutdown.isRequested {
          outcome.interrupted = true
        } else if let check {
          let checkLog = try FanoutLog(path: sessionLogs[position].1)
          outcome.check = try InteractiveSSH.runCaptured(
            client, launch.session, check, workingDirectory: launch.invocation.workingDirectory,
            pidFile: Self.checkPIDFile, cancelled: { Shutdown.isRequested },
            sink: { _, bytes in checkLog.append(bytes) })
          if Shutdown.isRequested { outcome.interrupted = true }
        }
      } catch {
        if Shutdown.isRequested { outcome.interrupted = true }
        outcome.error = String(neutralizeControls("\(error)").prefix(512))
      }
      results.withLock { $0.append(outcome) }
    }
    return results.withLock { $0 }.sorted { $0.index < $1.index }
  }

  /// Guest exit statuses as recorded: a signal is 128 + its number.
  static func code(_ termination: ProcessRunner.Termination) -> Int32 {
    switch termination {
    case .exited(let code): code
    case .signaled(let signal): 128 + signal
    }
  }

  // MARK: Stage

  /// Stages one branch through the existing staged-pull path; each instance
  /// keeps its single selected stage.
  func stage(
    _ record: inout FanoutSessionRecord, _ index: FanoutBranchIndex, instance: Instance,
    target: SSHTarget, report: (Event) -> Void
  ) {
    do {
      let transfer = WorkspaceTransfer(client: context.ssh, diagnostics: diagnostics)
      let manifest = try transfer.stage(
        instance: instance, target: target, directory: nil, limits: config.workspacePull.limits,
        configuredPolicy: config.policy)
      try transition(&record, index, .staged(manifest.id), report: report)
    } catch {
      try? fail(&record, index, .stage, error, report: report)
    }
  }

  /// Marks the branch's run session retained: its instance has a stage or is
  /// kept for review, so `run-cleanup` leaves it until `iso fanout cleanup`.
  func markRunSession(_ branch: FanoutBranch, agent: String) throws {
    guard var session = try RunSessionStore.load(config, branch.runSession) else { return }
    session.agentOutcome = agent
    session.state = .retained
    try RunSessionStore.save(session, config: config)
  }

  // MARK: Record

  func transition(
    _ record: inout FanoutSessionRecord, _ index: FanoutBranchIndex, _ event: FanoutEvent,
    report: (Event) -> Void
  ) throws {
    try record.update(index) { try $0.apply(event) }
    try FanoutStore.save(record, config: config)
    if case .fail = event { report(.failed(try record.branch(index))) }
  }

  func fail(
    _ record: inout FanoutSessionRecord, _ index: FanoutBranchIndex, _ reason: FanoutFailure,
    _ error: any Error, report: (Event) -> Void
  ) throws {
    try record.update(index) {
      $0.detail = String(neutralizeControls("\(error)").prefix(512))
    }
    try transition(&record, index, .fail(reason), report: report)
  }

  /// A boot a signal cut short is `interrupted`, not a boot failure.
  static var bootFailure: FanoutFailure { Shutdown.isRequested ? .interrupted : .boot }

  static func timestamp() -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.string(from: Date())
  }
}

/// A fan-out request that is wrong before anything starts (exit 2).
package struct FanoutUsageError: Error, CustomStringConvertible {
  package let description: String
  package init(_ description: String) { self.description = description }
}
