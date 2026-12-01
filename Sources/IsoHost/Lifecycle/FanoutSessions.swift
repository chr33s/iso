import Foundation
import IsoConfiguration
import IsoCore

/// `iso fanout status | logs | review | apply | cleanup` and the fan-out half
/// of `iso run-cleanup`. Selection and apply stay human actions: nothing here
/// picks a branch, and apply goes through the one staged-pull installer.
/// Every mutating operation refuses a session whose `iso run --fanout` is
/// still running, and holds the session lock.
package struct FanoutSessions {
  package let lifecycle: ProjectLifecycle
  var context: CommandContext { lifecycle.context }
  var config: IsoConfig { context.config }
  var diagnostics: Diagnostics { context.diagnostics }
  var transfer: WorkspaceTransfer {
    WorkspaceTransfer(client: context.ssh, diagnostics: diagnostics)
  }

  package init(lifecycle: ProjectLifecycle) { self.lifecycle = lifecycle }

  /// The session lock, taken only once the session is no longer running.
  func lock(_ id: FanoutSessionID) throws -> FileLock {
    try FanoutStore.requireIdle(config, id)
    try StateStore.ensurePrivateDirectory(FanoutStore.directory(config))
    let lock = try FileLock(path: FanoutStore.lockPath(config, id))
    do { try FanoutStore.requireIdle(config, id) } catch {
      lock.release()
      throw error
    }
    return lock
  }

  func instance(_ branch: FanoutBranch) -> Instance? {
    guard
      let instance = try? Instance.load(
        directory: config.instancesDirectory.appending(branch.instance.rawValue).path),
      instance.name == branch.instance
    else { return nil }
    return instance
  }

  // MARK: Review

  /// One review row. Exit codes and change counts come from the guest.
  package struct Row: Sendable, Equatable {
    package let branch: FanoutBranch
    package let stage: StageSummary?
  }

  package struct StageSummary: Sendable, Equatable {
    package let id: String
    package let added: Int
    package let modified: Int
    package let typeChanges: Int
    package let linesAdded: Int
    package let linesRemoved: Int
    /// False when some changed file was not counted: the line counts are a
    /// lower bound.
    package let linesComplete: Bool
    package let sensitive: Int
    package let applicable: Bool

    package init(_ selected: SelectedStage) {
      let manifest = selected.manifest
      id = manifest.id
      added = manifest.changes.count { $0.operation == .add }
      modified = manifest.changes.count { $0.operation == .modify }
      typeChanges = manifest.changes.count { $0.operation == .typeChange }
      sensitive = manifest.sensitivePaths.count
      applicable = manifest.applicable
      let counts = StageReview(selected).lineCounts()
      linesAdded = counts.added
      linesRemoved = counts.removed
      linesComplete = counts.complete
    }
  }

  /// Stages every branch not yet staged whose instance is running (under the
  /// lock), then summarizes each branch's stage (after releasing it).
  package func review(_ id: FanoutSessionID) throws -> (FanoutSessionRecord, [Row]) {
    var record: FanoutSessionRecord
    do {
      let lock = try lock(id)
      defer { lock.release() }
      record = try FanoutStore.require(config, id)
      for branch in record.branches {
        switch branch.state {
        case .exited, .checked, .failed(.stage): break
        default: continue
        }
        guard let instance = instance(branch),
          let running = try? context.backend.asRunning(instance)
        else { continue }
        do {
          let manifest = try transfer.stage(
            instance: instance, target: running.target, directory: nil,
            limits: config.workspacePull.limits, configuredPolicy: config.policy)
          try record.update(branch.index) {
            try $0.apply(.staged(manifest.id))
            $0.detail = nil
          }
        } catch {
          try record.update(branch.index) {
            $0.detail = String(neutralizeControls("\(error)").prefix(512))
            if case .failed = $0.state {} else { try $0.apply(.fail(.stage)) }
          }
        }
        try FanoutStore.save(record, config: config)
      }
    }
    let rows = record.branches.map { branch in
      Row(branch: branch, stage: selected(branch).map(StageSummary.init))
    }
    return (record, rows)
  }

  /// The branch's current stage when it is the one the record names.
  package func selected(_ branch: FanoutBranch) -> SelectedStage? {
    guard case .staged(let id) = branch.state, let instance = instance(branch),
      let selected = try? StageLocation(instance).loadSelectedLocked(),
      selected.manifest.id == id
    else { return nil }
    return selected
  }

  package static func reviewLines(_ record: FanoutSessionRecord, _ rows: [Row]) -> [String] {
    var lines = [
      "Fan-out session \(record.sessionID): \(record.agent) on \(neutralizeControls(record.workspace))",
      "Exit codes, check results and changes are reported by the guest (*) and advisory: an agent can rewrite the tests `--check` runs or forge its output.",
      "BRANCH  STATE              AGENT*  CHECK*  ADDED*  MODIFIED*  TYPE*  LINES*       SENSITIVE*  STAGE",
    ]
    for row in rows {
      let branch = row.branch
      func code(_ value: Int32?) -> String { value.map(String.init) ?? "-" }
      let stage = row.stage
      let linesText =
        stage.map { "+\($0.linesAdded)/-\($0.linesRemoved)" + ($0.linesComplete ? "" : "+") }
        ?? "-"
      let sensitive = stage.map { $0.sensitive > 0 ? "yes (\($0.sensitive))" : "no" } ?? "-"
      lines.append(
        [
          pad("b\(branch.index)", 6), pad(branch.state.label, 17), pad(code(branch.agentExit), 6),
          pad(code(branch.checkExit), 6), pad(stage.map { "\($0.added)" } ?? "-", 6),
          pad(stage.map { "\($0.modified)" } ?? "-", 9),
          pad(stage.map { "\($0.typeChanges)" } ?? "-", 5), pad(linesText, 11), pad(sensitive, 10),
          stage.map { $0.applicable ? $0.id : "\($0.id) (not applicable)" } ?? "-",
        ].joined(separator: "  "))
      if let detail = branch.detail { lines.append("        \(neutralizeControls(detail))") }
    }
    return lines
  }

  static func pad(_ text: String, _ width: Int) -> String {
    text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
  }

  // MARK: Apply

  /// Applies exactly one branch's exact stage through `iso pull --apply`'s
  /// installer (policy, approval guard, sensitive-path grants). The branch is
  /// recorded as the session's one apply before anything is written; only a
  /// refusal that wrote nothing gives that back.
  package func apply(
    _ id: FanoutSessionID, branch index: FanoutBranchIndex, stageID: String,
    approveSensitive: [String], confirm: StageConfirmation?
  ) throws -> (StageManifest, [String]) {
    let lock = try lock(id)
    defer { lock.release() }
    var record = try FanoutStore.require(config, id)
    try record.checkApply(index)
    let branch = try record.branch(index)
    guard case .staged(let recorded) = branch.state else {
      throw HostError(
        "branch \(index) is \(branch.state.label), not staged; run `iso fanout review \(id)` first")
    }
    guard recorded == stageID else {
      throw HostError(
        "branch \(index)'s stage is \(recorded), not \(neutralizeControls(stageID)); review it again"
      )
    }
    guard let instance = instance(branch) else {
      throw HostError("branch \(index)'s instance '\(branch.instance)' no longer exists")
    }
    record.appliedBranch = index
    try FanoutStore.save(record, config: config)
    let result: (StageManifest, [String])
    do {
      result = try transfer.applyStage(
        instance,
        WorkspaceTransfer.ApplyRequest(
          stageID: stageID, replace: true, sensitive: approveSensitive),
        configuredPolicy: config.policy, confirm: confirm)
    } catch {
      // Without an attempt record nothing was written (a refusal, a declined
      // confirmation, a lock or preflight error): the session may still
      // apply a branch.
      guard WorkspaceTransfer.applyMayHaveWritten(instance, stageID: stageID) else {
        record.appliedBranch = nil
        try FanoutStore.save(record, config: config)
        throw error
      }
      try record.update(index) {
        $0.detail = String(neutralizeControls("\(error)").prefix(512))
        try $0.apply(.fail(.apply))
      }
      try FanoutStore.save(record, config: config)
      throw error
    }
    try record.update(index) { try $0.apply(.applied(stageID)) }
    try FanoutStore.save(record, config: config)
    return result
  }

  // MARK: Cleanup

  package enum BranchCleanup: Sendable, Equatable {
    case destroyed
    case kept
    case absent
    case left(String)

    var isLeft: Bool { if case .left = self { true } else { false } }
  }

  /// `iso fanout cleanup`: discards non-applied stages and destroys every
  /// branch instance, except `keep`, which becomes an ordinary instance, and
  /// any branch an earlier `--keep` already handed over. Each destroy passes
  /// `RunSessionStore.reconcile`'s identity checks.
  package func cleanup(_ id: FanoutSessionID, keep: FanoutBranchIndex?) throws
    -> [(FanoutBranchIndex, BranchCleanup)]
  {
    let lock = try lock(id)
    defer { lock.release() }
    var record = try FanoutStore.require(config, id)
    if let keep { _ = try record.branch(keep) }
    var results: [(FanoutBranchIndex, BranchCleanup)] = []
    for branch in record.branches {
      let outcome: BranchCleanup
      switch branch.state {
      case .kept: outcome = .kept
      case .destroyed: outcome = .absent
      default:
        if branch.index == keep {
          outcome = try keepBranch(branch)
          try record.update(branch.index) { try $0.apply(.keep) }
        } else {
          outcome = try destroy(branch, discardStage: true)
          switch outcome {
          case .destroyed, .absent: try record.update(branch.index) { try $0.apply(.destroy) }
          case .left(let reason): try record.update(branch.index) { $0.detail = reason }
          case .kept: break
          }
        }
      }
      results.append((branch.index, outcome))
    }
    try finish(record, results)
    return results
  }

  /// `iso run-cleanup --session <fan-out id>`: reconciles an abandoned
  /// session. Like `run-cleanup` for one run, it keeps any branch with a
  /// pending stage; `iso fanout cleanup` discards stages.
  package func reconcile(_ id: FanoutSessionID, dryRun: Bool) throws
    -> [(FanoutBranchIndex, BranchCleanup)]
  {
    if dryRun { try FanoutStore.requireIdle(config, id) }
    let lock = try lock(id)
    defer { lock.release() }
    var record = try FanoutStore.require(config, id)
    var results: [(FanoutBranchIndex, BranchCleanup)] = []
    for branch in record.branches {
      switch branch.state {
      case .destroyed:
        results.append((branch.index, .absent))
        continue
      case .kept:
        results.append((branch.index, .kept))
        continue
      default: break
      }
      if dryRun {
        guard var pending = try RunSessionStore.load(config, branch.runSession) else {
          results.append((branch.index, .left("no run session \(branch.runSession)")))
          continue
        }
        if [.running, .creating, .ready].contains(pending.state) {
          pending.state = .cleanupPending
        }
        let decision = try RunSessionStore.reconcile(config, session: pending, dryRun: true)
        results.append((branch.index, .left(RunWorkflow.describe(decision))))
        continue
      }
      // An agent its interrupted run left behind is stopped first.
      if case .running = branch.state, let instance = instance(branch),
        let running = try? context.backend.asRunning(instance)
      {
        InteractiveSSH.stopCaptured(
          context.ssh, running.target, pidFiles: FanoutWorkflow.pidFiles)
      }
      let outcome = try destroy(branch, discardStage: false)
      try record.update(branch.index) {
        switch outcome {
        case .destroyed, .absent: try $0.apply(.destroy)
        case .left(let reason):
          $0.detail = reason
          switch $0.state {
          case .pending, .booting, .running: try $0.apply(.fail(.interrupted))
          default: break
          }
        case .kept: break
        }
      }
      results.append((branch.index, outcome))
    }
    if !dryRun { try finish(record, results) }
    return results
  }

  /// Removes the record once every branch is destroyed or kept.
  func finish(
    _ record: FanoutSessionRecord, _ results: [(FanoutBranchIndex, BranchCleanup)]
  ) throws {
    if results.contains(where: { $0.1.isLeft }) {
      try FanoutStore.save(record, config: config)
    } else {
      try FanoutStore.remove(config, record.sessionID)
    }
  }

  /// Destroys one branch through its run session, as `run-cleanup` does, and
  /// records the outcome in the audit store linked by that session.
  func destroy(_ branch: FanoutBranch, discardStage: Bool) throws -> BranchCleanup {
    guard var session = try RunSessionStore.load(config, branch.runSession) else {
      return instance(branch) == nil
        ? .absent : .left("no run session \(branch.runSession); not deleted")
    }
    if [.running, .creating, .ready, .retained, .finalizing].contains(session.state) {
      session.state = .cleanupPending
    }
    // The stage goes only once the instance is proven to be this branch's.
    if discardStage, let instance = instance(branch),
      Self.provesIdentity(try RunSessionStore.reconcile(config, session: session, dryRun: true))
    {
      _ = try transfer.discardStage(instance)
    }
    let audit = AuditStore(config: config)
    switch try RunSessionStore.reconcile(config, session: session, dryRun: false) {
    case .leave(.noInstance, _):
      return .absent
    case .leave(let reason, let message):
      session.cleanupOutcome = message
      if reason == .pendingStage { session.state = .retained }
      try RunSessionStore.save(session, config: config)
      audit.recordOrWarn(
        .cleanupReconciled(.init(sessionID: session.sessionID, outcome: .deferred)),
        diagnostics: diagnostics)
      return .left(message)
    case .destroy(let name):
      do {
        try RunSessionStore.destroy(name, record: &session, lifecycle: lifecycle)
      } catch {
        audit.recordOrWarn(
          .cleanupReconciled(.init(sessionID: session.sessionID, outcome: .destroyFailed)),
          diagnostics: diagnostics)
        throw error
      }
      audit.recordOrWarn(
        .cleanupReconciled(.init(sessionID: session.sessionID, outcome: .destroyed)),
        diagnostics: diagnostics)
      return .destroyed
    }
  }

  /// Whether a dry-run decision passed every identity check: only its
  /// pending stage, or nothing at all, held the destroy back.
  static func provesIdentity(_ decision: RunSessionStore.CleanupDecision) -> Bool {
    switch decision {
    case .leave(.pendingStage, _), .leave(.dryRun, _): true
    case .leave, .destroy: false
    }
  }

  /// The kept branch leaves the session: its disposable marker is removed
  /// and its sandbox record marked reusable, so it is an ordinary instance.
  func keepBranch(_ branch: FanoutBranch) throws -> BranchCleanup {
    guard let instance = instance(branch) else { return .absent }
    if let sidecar = try MachineSidecar.loadIfPresent(instance) {
      try sidecar.markingKept().save(instance)
    }
    try StateStore.removeIfPresent(DisposableMarker.path(instance))
    if var session = try RunSessionStore.load(config, branch.runSession) {
      session.state = .completed
      session.cleanupOutcome = "kept as an ordinary instance"
      try RunSessionStore.save(session, config: config)
    }
    return .kept
  }
}
