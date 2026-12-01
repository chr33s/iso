import ArgumentParser
import Foundation
import IsoConfiguration
import IsoCore
import IsoHost

struct RunCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "run",
    abstract: "Ensure a project environment is running, then launch an agent",
    discussion: """
      Reuses `up`'s project affinity. A running match is not pushed, rebuilt, or
      bootstrapped again. Guest output is not copied back. `--rm` always creates
      a new disposable instance and does not adopt an existing one.

      Network hints on a definition are shown and are not grants: approve hosts
      for a filtered instance with `--egress filtered --allow-host HOST` or the
      configuration's `egress_filter.allowed_hosts`.

      `iso host run` is different: it runs a plain command (not an agent) in a
      disposable VM on an enrolled host and collects ~/iso-results.

      `--fanout N` runs the same headless task in N disposable branches from one
      workspace snapshot, stages each branch's result, and stops: review with
      `iso fanout review`, apply one branch with `iso fanout apply`. The prompt
      goes after `--`; with `--check`, the guest check command comes first:
      `iso run claude --fanout 3 --check -- npm test -- "fix the flaky test"`.
      """)

  @OptionGroup var global: GlobalOptions
  @Argument(help: "Agent id (`claude`, `codex`, `antigravity`, or an installed definition)")
  var agent: String
  @Option(
    name: .long, help: "Project directory (default: current directory)", completion: .directory)
  var workspace: String?
  @Option(help: "Instance name", transform: parseInstanceName) var name: InstanceName?
  @Option(
    help: "Named image when creating a new instance", transform: parseImageName)
  var image: ImageName?
  @Option(
    help: "Profile list when creating a new instance (repeatable or comma-separated)",
    transform: parseProfileList)
  var profile: [[String]] = []
  @Flag(
    name: .customLong("rm"),
    help: "Create a disposable instance and destroy it after the agent exits")
  var remove = false
  @Flag(help: "Ask the adapter for permission prompts instead of its default bypass") var ask =
    false
  @Flag(
    name: .customLong("dry-run"), help: "Print the prospective launch without starting anything")
  var dryRun = false
  @Flag(help: "With --dry-run, emit versioned preview JSON on stdout") var json = false
  @Flag(help: "Authorize image preparation, which uses the host network and no project credentials")
  var prepare = false
  @OptionGroup var egressOptions: EgressOptions
  @Option(
    help: ArgumentHelp(
      "Run N disposable branches of one headless task (2 to run.fanout.max)", valueName: "N"))
  var fanout: Int?
  @Flag(
    help:
      "With --fanout, run a guest check after each agent: `--check -- CMD... -- AGENT_ARGS...`")
  var check = false
  @Argument(
    parsing: .postTerminator,
    help: "Arguments forwarded to the agent, unchanged. Put them after `--`."
  )
  var args: [String] = []

  func validate() throws {
    if json && !dryRun {
      throw UsageError("the following required arguments were not provided:\n  --dry-run")
    }
    if image != nil && !profile.isEmpty {
      throw UsageError("the argument '--image' cannot be used with '--profile'")
    }
    _ = try AgentDefinitionID(agent)
    if fanout != nil {
      if name != nil { throw UsageError("--fanout names its own branch instances; omit --name") }
      if remove { throw UsageError("--fanout branches are always disposable; omit --rm") }
      if ask { throw UsageError("--fanout runs agents headless, so --ask cannot prompt") }
      if check && Self.splitCheck(args) == nil {
        throw UsageError(
          "--check needs a command and the agent arguments: `--check -- CMD... -- AGENT_ARGS...`")
      }
    } else if check {
      throw UsageError("--check requires --fanout")
    }
  }

  /// `CMD... -- AGENT_ARGS...` after the terminator: the first `--` ends the
  /// check command. Both stay argv arrays; nothing is shell-parsed.
  static func splitCheck(_ args: [String]) -> (check: [String], agent: [String])? {
    guard let separator = args.firstIndex(of: "--"), separator > 0 else { return nil }
    return (Array(args[..<separator]), Array(args[(separator + 1)...]))
  }

  var profiles: [String] { profile.flatMap { $0 } }

  var loadIntent: LoadIntent { dryRun ? .preview : .normal }

  /// iso's own `--ask`, and the agent's arguments: exactly `args`, never
  /// re-read for iso flags.
  var launch: (ask: Bool, forwarded: [String]) { (ask, args) }

  func run() throws {
    try IsoCLI.run {
      let context = try CommandContext.load(
        global,
        override: { try applyEgressOverride($0, egressOptions) },
        intent: loadIntent)
      if let fanout {
        return try runFanout(context, count: fanout)
      }
      // A dry run creates no audit state.
      let audit =
        dryRun
        ? nil
        : context.beginAudit(
          .init(
            command: .run, role: .managed, lifecycle: remove ? .disposable : .persistent,
            requestedAgent: self.agent, requestedInstance: name?.rawValue,
            permissionMode: launch.ask ? .ask : .bypass, isoVersion: IsoVersion.string))
      let flow = RunWorkflow(
        lifecycle: ProjectLifecycle(context, noGitHub: false),
        agent: try AgentDefinitionID(self.agent), workspace: workspace,
        name: name,
        image: image, profiles: profiles, remove: remove, ask: launch.ask, prepare: prepare,
        forwarded: launch.forwarded, configPath: global.config, audit: audit)
      if dryRun {
        try flow.preview(json: json)
      } else {
        try flow.execute(confirmPreparation: TerminalPrompt.confirm, report: flow.render)
      }
    }
  }
}

extension RunCommand {
  func runFanout(_ context: CommandContext, count: Int) throws {
    let split = check ? Self.splitCheck(args)! : (check: [String](), agent: args)
    let requested = agent
    let run = RunWorkflow(
      lifecycle: ProjectLifecycle(context, noGitHub: false), agent: try AgentDefinitionID(agent),
      workspace: workspace, name: nil, image: image, profiles: profiles, remove: true, ask: false,
      prepare: prepare, forwarded: split.agent, configPath: global.config)
    let flow = FanoutWorkflow(
      run: run, count: count, check: check ? split.check : nil,
      beginAudit: { session, branch in
        // A dry run creates no audit state.
        dryRun
          ? nil
          : context.beginAudit(
            .init(
              command: .run, role: .managed, lifecycle: .disposable, requestedAgent: requested,
              requestedInstance: nil, permissionMode: .bypass, isoVersion: IsoVersion.string,
              fanout: .init(sessionID: session, branch: branch)))
      })
    do {
      if dryRun {
        try previewFanout(flow, context: context)
      } else {
        let record = try flow.execute(
          confirmPreparation: TerminalPrompt.confirm, report: { renderFanout($0, context) })
        context.output.out(record.sessionID.rawValue)
        guard record.branches.contains(where: { $0.state.stageID != nil }) else {
          throw HostError(
            "No branch produced a stage; see `iso fanout status \(record.sessionID)`.")
        }
      }
    } catch let usage as FanoutUsageError {
      throw UsageError(usage.description)
    }
  }

  func previewFanout(_ flow: FanoutWorkflow, context: CommandContext) throws {
    let (planned, admission) = try flow.preflight()
    let directory = try flow.run.projectDirectory()
    let project = (directory as NSString).lastPathComponent
    let instances = try (1...flow.count).map {
      FanoutStore.plannedName(project: project, branch: try FanoutBranchIndex($0))
    }
    if json {
      try context.output.writeJSON(
        FanoutPreview(
          agent: planned.definition.id.rawValue, adapter: planned.adapter.id.rawValue,
          image: planned.environment.image.rawValue, workspace: directory, instances: instances,
          check: flow.check != nil, admission: admission))
      return
    }
    context.output.error(
      "Fan-out: \(flow.count) headless \(planned.definition.id) branch(es) on image \(planned.environment.image)"
    )
    for name in instances { context.output.error("  \(name)") }
    if let check = flow.check {
      context.output.error(
        "  check: \(neutralizeControls(check.map(shellEscape).joined(separator: " ")))")
    }
    admission.lines.forEach(context.output.error)
    context.output.error(
      "Preview only. No VM, snapshot, image build, credential, or update check was performed.")
  }

  func renderFanout(_ event: FanoutWorkflow.Event, _ context: CommandContext) {
    switch event {
    case .admission(let admission): admission.lines.forEach(context.output.error)
    case .started(let record):
      context.output.error(
        "Fan-out session \(record.sessionID): \(record.branches.count) branches of \(record.agent)")
    case .booted(let branch):
      context.output.error("  b\(branch.index): '\(branch.instance)' started")
    case .failed(let branch):
      context.output.error(
        "  b\(branch.index): \(branch.state.label)\(branch.detail.map { " — \($0)" } ?? "")")
    case .launched(let count):
      context.output.error(
        "Running \(count) agent(s) headless; output goes to `iso fanout logs`. Ctrl-C stops them and keeps the instances."
      )
    case .finished(let branch):
      let agent = branch.agentExit.map { " agent exit \($0)*" } ?? ""
      let check = branch.checkExit.map { ", check exit \($0)*" } ?? ""
      context.output.error("  b\(branch.index): \(branch.state.label)\(agent)\(check)")
    case .interrupted(let record):
      context.output.error(
        "Interrupted. Session \(record.sessionID) kept its instances and stages; remove them with `iso fanout cleanup \(record.sessionID)`."
      )
    case .completed(let record):
      context.output.error("* reported by the guest; advisory.")
      context.output.error(
        "Review with `iso fanout review \(record.sessionID)`, apply one branch with `iso fanout apply \(record.sessionID) --branch K --stage-id ID`, then `iso fanout cleanup \(record.sessionID)`."
      )
    }
  }
}

struct EgressLeaseCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "egress-lease",
    abstract: "Renew a filtered-egress companion until its recorded boot identity changes",
    shouldDisplay: false)

  @Argument var instanceDirectory: String
  @Argument var machineID: String
  @Argument var ownerPID: Int32
  @Argument var bootID: String
  @Argument var livePath: String

  func run() {
    EgressLease.run(
      directory: instanceDirectory, machineID: machineID, ownerPID: ownerPID, bootID: bootID,
      livePath: livePath)
  }
}

struct RunCleanup: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "run-cleanup",
    abstract: "Reconcile an abandoned disposable run without deleting unproven objects")

  @OptionGroup var global: GlobalOptions
  @Flag(name: .customLong("dry-run"), help: "Show what would be destroyed") var dryRun = false
  @Option(help: "Run session id, or a fan-out session id, to reconcile") var session: String?

  func validate() throws {
    if session == nil && !dryRun {
      throw UsageError("pass --session <ID> to reconcile, or --dry-run to list")
    }
  }

  func run() throws {
    try IsoCLI.run {
      let context = try CommandContext.load(global, intent: .preview)
      if dryRun && session == nil {
        let records = try RunSessionStore.list(context.config)
        if records.isEmpty { context.output.out("No run sessions.") }
        for record in records {
          let decision = try RunSessionStore.reconcile(
            context.config, session: record, dryRun: true)
          context.output.out(
            "\(record.sessionID) \(record.state.rawValue) \(RunWorkflow.describe(decision))")
        }
        let fanouts = FanoutStore.list(context.config) { id, error in
          context.output.error("fan-out session \(id): unreadable record: \(error)")
        }
        for record in fanouts {
          context.output.out(
            "fanout \(record.sessionID) \(record.branches.count) branches: `iso run-cleanup --session \(record.sessionID)` or `iso fanout cleanup \(record.sessionID)`"
          )
        }
        return
      }
      // A fan-out session id reconciles each branch through its run session.
      if let fanout = try? FanoutSessionID(session ?? "") {
        let sessions = FanoutSessions(lifecycle: ProjectLifecycle(context, noGitHub: true))
        let results = try sessions.reconcile(fanout, dryRun: dryRun)
        try FanoutCleanup.report(results, record: nil, context: context)
        return
      }
      let id = try RunSessionID(session ?? "")
      guard var record = try RunSessionStore.load(context.config, id) else {
        throw HostError("No run session \(id)")
      }
      if let owner = try FanoutStore.activeSession(context.config, owning: id) {
        throw HostError(
          "run session \(id) is a branch of fan-out session \(owner), which is still running; not deleted"
        )
      }
      if record.state == .running || record.state == .creating || record.state == .ready {
        record.state = .cleanupPending
      }
      let decision = try RunSessionStore.reconcile(context.config, session: record, dryRun: dryRun)
      // Linked to the original run through its recorded session id.
      let audit = AuditStore(config: context.config)
      switch decision {
      case .leave(let reason, let message):
        context.output.error(message)
        if !dryRun && record.state == .cleanupPending {
          record.cleanupOutcome = message
          if reason == .pendingStage { record.state = .retained }
          try RunSessionStore.save(record, config: context.config)
          audit.recordOrWarn(
            .cleanupReconciled(.init(sessionID: record.sessionID, outcome: .deferred)),
            diagnostics: context.diagnostics)
        }
      case .destroy(let name):
        guard !dryRun else { return }
        do {
          try RunSessionStore.destroy(
            name, record: &record, lifecycle: ProjectLifecycle(context, noGitHub: true))
        } catch {
          audit.recordOrWarn(
            .cleanupReconciled(.init(sessionID: record.sessionID, outcome: .destroyFailed)),
            diagnostics: context.diagnostics)
          throw error
        }
        audit.recordOrWarn(
          .cleanupReconciled(.init(sessionID: record.sessionID, outcome: .destroyed)),
          diagnostics: context.diagnostics)
        context.output.error("Destroyed disposable instance '\(name)'.")
      }
    }
  }
}

extension RunWorkflow {
  func preview(json: Bool) throws {
    let planned = try plan()
    let resolution = try resolve(planned)
    let preview = makePreview(planned, resolution)
    if json {
      try context.output.writeJSON(preview)
    } else {
      for line in SessionSummary.lines(
        facts(planned, resolution, instanceName: resolution.instanceName))
      {
        context.output.error(line)
      }
      if let reason = resolution.blockedReason { context.output.error(reason) }
      context.output.error(
        "Preview only. No VM, image build, credential, or update check was performed.")
    }
  }

  func makePreview(_ planned: AgentLaunchPlan, _ resolution: Resolution) -> RunPreview {
    var unresolved = planned.unresolved
    unresolved.append("runtime state was not probed")
    if resolution.action == .unresolved {
      unresolved.append("attach versus restart")
    }
    return RunPreview.make(
      action: resolution.action, instanceName: resolution.instanceName, match: resolution.match,
      definition: planned.definition, source: planned.source,
      definitionHash: planned.definitionHash,
      adapter: planned.adapter, environment: planned.environment,
      workingDirectory: planned.workingDirectory, terminal: planned.terminal,
      preparationRequired: resolution.preparationRequired, egress: context.config.egress,
      approvedHosts: NetworkPolicy.make(context.config).allowedHosts,
      proxyMode: context.config.proxy.mode, pullMode: context.config.workspacePull.mode,
      recordedEgress: nil, networkHints: planned.networkHints, unresolved: unresolved,
      cleanupIntent: remove ? "destroy" : "retain", ask: ask,
      blockedReason: resolution.blockedReason)
  }

  func facts(_ planned: AgentLaunchPlan, _ resolution: Resolution, instanceName: String?)
    -> SessionSummary.Facts
  {
    let raw = rawForwarding()
    var facts = SessionSummary.Facts(
      instanceName: instanceName ?? "(new)", displayName: planned.definition.displayName,
      definitionID: planned.definition.id.rawValue, definitionHash: planned.definitionHash,
      source: planned.source == .builtin ? "builtin" : "installed",
      adapterID: planned.adapter.id.rawValue, contractVersion: planned.adapter.contractVersion,
      image: planned.environment.image.rawValue,
      environmentOrigin: planned.environment.origin.rawValue,
      workspace: resolution.workspace.isEmpty ? "recorded" : "host copy -> /workspace",
      workingDirectory: planned.workingDirectory.rawValue, terminal: planned.terminal.rawValue,
      provider: planned.adapter.providerName ?? "none requested",
      rawForwarding: raw.summary, rawForwardingWarning: raw.warning,
      egress: context.config.egress.rawValue, pullMode: context.config.workspacePull.mode.rawValue,
      lifecycle: remove ? "disposable" : "persistent",
      ttl: context.config.limits.sessionTTL.map {
        "\($0) configured (remaining not recorded locally)"
      }
        ?? "none",
      networkHints: planned.networkHints.map(\.rawValue), discardsGuestChanges: remove)
    // The handoff enforces that a running boot's allowlist is this one.
    facts.approvedHosts = NetworkPolicy.make(context.config).allowedHosts
    return facts
  }

  func rawForwarding() -> (summary: String, warning: String?) {
    if context.config.proxy.mode == .required || context.config.egress == .none {
      return ("none", nil)
    }
    let names = ProxyProvider.allCases.flatMap(\.recognizedVariables)
    return (
      "not proven",
      "proxy.mode is \(context.config.proxy.mode.rawValue); recognized variables \(names.joined(separator: ", ")) may be forwarded if present. Values are not shown."
    )
  }

  func milliseconds(_ duration: Duration) -> UInt64 {
    let (seconds, attoseconds) = duration.components
    let millis = max(0, seconds) * 1000 + attoseconds / 1_000_000_000_000_000
    return UInt64(millis)
  }

  func render(_ event: Event) {
    switch event {
    case .handoff(let planned, let running, let created, let elapsed):
      let resolution = Resolution(
        action: created ? .create : .attach, instance: running.instance,
        instanceName: running.instance.name.rawValue, workspace: "", match: "",
        blockedReason: nil, preparationRequired: false)
      for line in SessionSummary.lines(
        facts(planned, resolution, instanceName: running.instance.name.rawValue))
      {
        context.output.error(line)
      }
      context.output.error(
        PhaseTiming(
          name: "resolution-and-start", status: .measured, milliseconds: milliseconds(elapsed)
        ).line)
      context.output.error(
        PhaseTiming(
          name: "image-build", status: .notSeparatelyMeasured, milliseconds: nil
        ).line)
    case .retained(let termination, let name):
      context.output.error("Agent \(statusText(termination)). Instance '\(name)' is still running.")
      context.output.error(
        "Review guest changes with `iso diff \(name)` and return them with `iso pull \(name)`.")
    case .cleanupDeferred(let message): context.output.error(message)
    case .destroyed(let name):
      context.output.error("Disposable instance '\(name)' destroyed. Guest changes were discarded.")
    case .cleanupFailed(let error): context.output.error("Cleanup failed: \(error)")
    }
  }
}
