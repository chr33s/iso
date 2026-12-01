import Darwin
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
  static let pidFiles = [agentPIDFile, checkPIDFile]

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
    // Held from admission until every branch has booted (and holds its
    // lease): two fan-outs started together never both count the same
    // free capacity.
    let admissionLock = try FanoutStore.lockAdmission(config) {
      diagnostics.log(.info, "Waiting for another fan-out run to finish booting its branches")
    }
    defer { admissionLock.release() }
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
    // Held until this process exits: review, apply and cleanup refuse a
    // session that is still running.
    let active = try FanoutStore.holdActive(config, sessionID)
    defer { active.release() }
    let (record, input) = try begin(
      sessionID, owner: owner, planned: planned, directory: directory)
    defer { input.remove() }
    var session = record
    report(.started(session))

    var launches: [Launch] = []
    for branch in session.branches {
      // Partial failure never stops the other branches.
      guard !Shutdown.isRequested else {
        try transition(&session, branch.index, .fail(.interrupted), report: report)
        continue
      }
      let audit = beginAudit(sessionID, branch.index)
      if let launch = try boot(
        branch, planned: planned, directory: directory, input: input, audit: audit,
        record: &session, report: report)
      {
        launches.append(launch)
      }
    }

    // Every branch has its copy; the agents run for a long time after.
    input.remove()
    admissionLock.release()
    if !launches.isEmpty && !Shutdown.isRequested {
      report(.launched(launches.count))
      for outcome in runAgents(launches, session: sessionID) {
        try recordOutcome(outcome, in: &session, report: report)
      }
    }

    if Shutdown.isRequested {
      // Every branch at once, each bounded: an interrupt waits for one stop.
      let client = context.ssh
      let targets = launches.map(\.running.target)
      DispatchQueue.concurrentPerform(iterations: targets.count) { position in
        InteractiveSSH.stopCaptured(client, targets[position], pidFiles: Self.pidFiles)
      }
      for launch in launches {
        if case .running = try session.branch(launch.index).state {
          try transition(&session, launch.index, .fail(.interrupted), report: report)
        }
      }
      report(.interrupted(session))
      throw HostError(
        "Interrupted: agents stopped; branch instances were kept. Review finished branches with `iso fanout review \(sessionID)`, or remove them with `iso fanout cleanup \(sessionID)`."
      )
    }

    for launch in launches {
      switch try session.branch(launch.index).state {
      case .exited, .checked:
        stage(
          &session, launch.index, instance: launch.running.instance,
          target: launch.running.target, report: report)
      default: break
      }
      report(.finished(try session.branch(launch.index)))
    }
    try FanoutStore.save(session, config: config)
    report(.completed(session))
    return session
  }

  /// Captures the input, creates each branch's run session and saves the
  /// first record. A failure removes everything it created, so nothing is
  /// left without a record that names it.
  func begin(
    _ sessionID: FanoutSessionID, owner: Owner, planned: AgentLaunchPlan, directory: String
  ) throws -> (FanoutSessionRecord, SharedWorkspaceInput) {
    let sessionDirectory = FanoutStore.sessionDirectory(config, sessionID)
    var runSessions: [RunSessionID] = []
    var input: SharedWorkspaceInput?
    do {
      try StateStore.ensurePrivateDirectory(sessionDirectory)
      // One immutable input for every branch, captured once.
      let captured = try SharedWorkspaceInput.capture(
        root: directory, input: config.workspaceInput, stateDirectory: sessionDirectory)
      input = captured
      diagnostics.log(
        .info, "Captured workspace input \(captured.id) (\(captured.selected) entries)")
      var branches: [FanoutBranch] = []
      for value in 1...count {
        let index = try FanoutBranchIndex(value)
        let name = try FanoutStore.instanceName(
          project: (directory as NSString).lastPathComponent, session: sessionID, branch: index)
        let runSession = try RunSessionStore.create(
          config, name: name, workspace: directory, owner: owner)
        runSessions.append(runSession.sessionID)
        branches.append(
          FanoutBranch(
            index: index, instance: name, runSession: runSession.sessionID, state: .pending))
      }
      let record = FanoutSessionRecord(
        schemaVersion: FanoutSessionRecord.schemaVersion, backend: StateSchema.backend,
        sessionID: sessionID, ownerID: owner.id, createdAt: Self.timestamp(),
        workspace: directory, agent: planned.definition.id.rawValue,
        image: planned.environment.image.rawValue, check: check, branches: branches,
        appliedBranch: nil)
      try FanoutStore.save(record, config: config)
      return (record, captured)
    } catch {
      input?.remove()
      for id in runSessions { try? StateStore.removeIfPresent(RunSessionStore.path(config, id)) }
      try? FanoutStore.remove(config, sessionID)
      throw error
    }
  }

  // MARK: Boot

  struct Launch {
    let index: FanoutBranchIndex
    let running: AppleBackend.Running
    let session: WorkloadSession
    let invocation: AgentInvocation
    let audit: AuditInvocation?
  }

  /// Boots one branch through `iso run --rm`'s creation path, with the
  /// shared input and no configured port forwards (sibling branches cannot
  /// all bind them). Returns nil when the branch failed (recorded, audited,
  /// not thrown).
  func boot(
    _ branch: FanoutBranch, planned: AgentLaunchPlan, directory: String,
    input: SharedWorkspaceInput, audit: AuditInvocation?, record: inout FanoutSessionRecord,
    report: (Event) -> Void
  ) throws -> Launch? {
    try transition(&record, branch.index, .boot, report: report)
    var session: RunSessionRecord
    let allocated: Instance
    do {
      guard let created = try RunSessionStore.load(config, branch.runSession) else {
        throw HostError("run session \(branch.runSession) of branch \(branch.index) is missing")
      }
      (allocated, session) = try run.createDisposable(
        created, planned: planned, directory: directory, sharedInput: input,
        configuredForwards: false, audit: audit)
    } catch {
      audit?.preparationFailed(.start)
      try fail(&record, branch.index, Self.bootFailure, error, report: report)
      return nil
    }
    report(.booted(try record.branch(branch.index)))
    do {
      guard let running = try context.backend.asRunning(allocated) else {
        throw HostError("branch instance '\(allocated.name)' is not running after start")
      }
      let (ssh, invocation) = try run.workload(
        planned, running: running, action: .created, session: branch.runSession, audit: audit,
        headless: true)
      try transition(&record, branch.index, .start, report: report)
      session.state = .running
      try RunSessionStore.save(session, config: config)
      return Launch(
        index: branch.index, running: running, session: ssh, invocation: invocation, audit: audit)
    } catch {
      audit?.preparationFailed(.connect)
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
    /// A signal stopped the agent or the check.
    var interrupted = false
    var error: String?

    var agentText: String {
      switch agent {
      case .exited(let code)?: "exited \(code)"
      case .signaled(let signal)?: "signaled \(signal)"
      case nil: interrupted ? "interrupted" : "not completed"
      }
    }
  }

  /// Applies one branch's outcome. An agent that finished stays reviewable
  /// even when the check after it was interrupted.
  func recordOutcome(
    _ outcome: Outcome, in session: inout FanoutSessionRecord, report: (Event) -> Void
  ) throws {
    try session.update(outcome.index) { branch in
      branch.agentExit = outcome.agent.map(Self.code)
      branch.checkExit = outcome.check.map(Self.code)
      branch.detail = Self.detail(for: outcome, checkRequested: check != nil)
    }
    for event in Self.events(for: outcome) {
      try transition(&session, outcome.index, event, report: report)
    }
    try markRunSession(session.branch(outcome.index), agent: outcome.agentText)
  }

  /// What the record says about an outcome beyond its exit codes.
  static func detail(for outcome: Outcome, checkRequested: Bool) -> String? {
    if let error = outcome.error { return error }
    guard outcome.interrupted, outcome.agent != nil, checkRequested, outcome.check == nil else {
      return nil
    }
    return "interrupted before the check finished"
  }

  /// The transitions one outcome makes: a finished agent is `exited`, and
  /// `checked` only when its check also finished.
  static func events(for outcome: Outcome) -> [FanoutEvent] {
    guard let agent = outcome.agent else {
      return [.fail(outcome.interrupted ? .interrupted : .agent)]
    }
    return [.agentExited(code(agent))] + (outcome.check.map { [.checked(code($0))] } ?? [])
  }

  /// Runs every branch's agent, then its check, concurrently. Output goes to
  /// the session's bounded logs; nothing waits on a terminal. A guest
  /// command whose ssh ended without an exit status (a lost readiness
  /// proof, an interrupt) is stopped in the guest, process group and all.
  func runAgents(_ launches: [Launch], session: FanoutSessionID) -> [Outcome] {
    let results = Mutex<[Outcome]>([])
    let client = context.ssh
    let config = self.config
    let check = self.check
    DispatchQueue.concurrentPerform(iterations: launches.count) { position in
      let launch = launches[position]
      var outcome = Outcome(index: launch.index)
      defer {
        let done = FanoutStore.donePath(config, session, launch.index)
        let fd = open(done, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd >= 0 { close(fd) }
        results.withLock { $0.append(outcome) }
      }
      func run(_ argv: [String], _ kind: FanoutLogKind, pidFile: String, audit: AuditInvocation?)
        throws -> ProcessRunner.Termination
      {
        let log = try FanoutLog(path: FanoutStore.logPath(config, session, launch.index, kind))
        do {
          return try InteractiveSSH.runCaptured(
            client, launch.session, argv, workingDirectory: launch.invocation.workingDirectory,
            pidFile: pidFile, audit: audit, cancelled: { Shutdown.isRequested },
            sink: { _, bytes in log.append(bytes) })
        } catch {
          InteractiveSSH.stopCaptured(client, launch.running.target, pidFiles: [pidFile])
          throw error
        }
      }
      do {
        outcome.agent = try run(
          launch.invocation.argv, .agent, pidFile: Self.agentPIDFile, audit: launch.audit)
        guard !Shutdown.isRequested else {
          outcome.interrupted = true
          return
        }
        if let check {
          outcome.check = try run(check, .check, pidFile: Self.checkPIDFile, audit: nil)
        }
      } catch {
        outcome.interrupted = Shutdown.isRequested
        outcome.error = String(neutralizeControls("\(error)").prefix(512))
      }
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
