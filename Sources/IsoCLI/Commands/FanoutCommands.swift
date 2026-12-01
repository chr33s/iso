import ArgumentParser
import Foundation
import IsoConfiguration
import IsoCore
import IsoHost

func parseFanoutSession(_ text: String) throws -> FanoutSessionID {
  try FanoutSessionID(text)
}

func parseFanoutBranch(_ text: String) throws -> FanoutBranchIndex {
  guard let value = Int(text) else { throw UsageError("--branch takes a number, got '\(text)'") }
  return try FanoutBranchIndex(value)
}

struct FanoutCommand: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "fanout",
    abstract: "Review, apply and clean up `iso run --fanout` sessions",
    discussion: """
      Exit codes, check results and changes shown here are reported by the
      guest and advisory. Selecting and applying a branch stay human actions:
      `apply` uses the same staged-pull installer, policy and sensitive-path
      grants as `iso pull --apply`, and a session applies one branch.
      """,
    subcommands: [
      FanoutList.self, FanoutStatus.self, FanoutLogs.self, FanoutReview.self, FanoutApply.self,
      FanoutCleanup.self,
    ])
}

struct FanoutList: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "list", abstract: "List fan-out sessions, newest first")

  @OptionGroup var global: GlobalOptions

  func run() throws {
    try IsoCLI.run {
      let context = try CommandContext.load(global, intent: .preview)
      let records = try FanoutStore.list(context.config)
      if records.isEmpty { context.output.error("No fan-out sessions.") }
      for record in records {
        let states = record.branches.map { "b\($0.index)=\($0.state.label)" }
        context.output.out(
          "\(record.sessionID)  \(record.createdAt)  \(record.agent)  \(states.joined(separator: " "))"
        )
      }
    }
  }
}

struct FanoutStatus: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "status", abstract: "Show one fan-out session's branches")

  @OptionGroup var global: GlobalOptions
  @Argument(help: "Fan-out session id", transform: parseFanoutSession) var session: FanoutSessionID
  @Flag(help: "Emit the versioned session record as JSON on stdout") var json = false

  func run() throws {
    try IsoCLI.run {
      let context = try CommandContext.load(global, intent: .preview)
      let record = try FanoutStore.require(context.config, session)
      if json {
        try context.output.writeJSON(FanoutStatusOutput(record))
        return
      }
      context.output.out(
        "Fan-out session \(record.sessionID): \(record.agent) on image \(record.image), \(neutralizeControls(record.workspace))"
      )
      context.output.out("Created \(record.createdAt)")
      for branch in record.branches {
        let agent = branch.agentExit.map { " agent=\($0)*" } ?? ""
        let check = branch.checkExit.map { " check=\($0)*" } ?? ""
        context.output.out(
          "  b\(branch.index)  \(branch.instance)  \(branch.state.label)\(agent)\(check)")
        if let detail = branch.detail { context.output.out("      \(neutralizeControls(detail))") }
      }
      if let applied = record.appliedBranch { context.output.out("Applied: b\(applied)") }
      context.output.error("* reported by the guest; advisory.")
    }
  }
}

struct FanoutStatusOutput: Encodable {
  let record: FanoutSessionRecord
  init(_ record: FanoutSessionRecord) { self.record = record }

  enum CodingKeys: String, CodingKey {
    case kind, session
    case schemaVersion = "schema_version"
  }

  func encode(to encoder: any Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    try values.encode(1, forKey: .schemaVersion)
    try values.encode("fanout_status", forKey: .kind)
    try values.encode(record, forKey: .session)
  }
}

struct FanoutLogs: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "logs", abstract: "Show one branch's captured agent and check output")

  @OptionGroup var global: GlobalOptions
  @Argument(help: "Fan-out session id", transform: parseFanoutSession) var session: FanoutSessionID
  @Option(help: "Branch number", transform: parseFanoutBranch) var branch: FanoutBranchIndex
  @Flag(help: "Keep printing new output while the branch is running") var follow = false

  func run() throws {
    try IsoCLI.run {
      let context = try CommandContext.load(global, intent: .preview)
      let record = try FanoutStore.require(context.config, session)
      _ = try record.branch(branch)
      let agent = FanoutStore.logPath(context.config, session, branch, .agent)
      let check = FanoutStore.logPath(context.config, session, branch, .check)
      guard follow else {
        FanoutLog.tail(agent, lines: .max).forEach(context.output.out)
        if FileManager.default.fileExists(atPath: check) {
          context.output.out("--- check ---")
          FanoutLog.tail(check, lines: .max).forEach(context.output.out)
        }
        return
      }
      let shutdown = Shutdown.install()
      defer { shutdown.restore() }
      var follower = LogFollower(agent: agent, check: check)
      while !Shutdown.isRequested {
        // This branch is done once its marker exists, or the session left
        // it in a state where nothing more is written.
        let done =
          FileManager.default.fileExists(
            atPath: FanoutStore.donePath(context.config, session, branch))
          || {
            switch (try? FanoutStore.require(context.config, session).branch(branch))?.state {
            case .pending?, .booting?, .running?: false
            default: true
            }
          }()
        follower.poll(final: done).forEach(context.output.out)
        if done { return }
        usleep(500_000)
      }
    }
  }
}

/// Prints the agent log as it grows, then the check log; a line is printed
/// once complete, or at the end.
struct LogFollower {
  let agent: String
  let check: String
  var printedAgent = 0
  var printedCheck = 0
  var checkStarted = false

  mutating func poll(final: Bool) -> [String] {
    var out: [String] = []
    let checkExists = FileManager.default.fileExists(atPath: check)
    // The check starts only after the agent ends: its log is complete then.
    out += take(agent, &printedAgent, complete: final || checkExists)
    if checkExists {
      if !checkStarted {
        out.append("--- check ---")
        checkStarted = true
      }
      out += take(check, &printedCheck, complete: final)
    }
    return out
  }

  func take(_ path: String, _ printed: inout Int, complete: Bool) -> [String] {
    var lines = FanoutLog.tail(path, lines: .max)
    // A trailing newline leaves an empty last element: every line before it
    // is complete. Otherwise the last line may still be growing.
    let endsWithNewline = lines.last == ""
    if endsWithNewline { lines.removeLast() }
    let ready = complete || endsWithNewline ? lines.count : max(0, lines.count - 1)
    guard ready > printed else { return [] }
    defer { printed = ready }
    return Array(lines[printed..<ready])
  }
}

struct FanoutReview: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "review",
    abstract: "Stage any branch not yet staged and compare every branch's result")

  @OptionGroup var global: GlobalOptions
  @Argument(help: "Fan-out session id", transform: parseFanoutSession) var session: FanoutSessionID
  @Flag(help: "Print each branch's change summary after the table") var stat = false
  @Option(help: "Print this branch's full text diffs", transform: parseFanoutBranch)
  var branch: FanoutBranchIndex?

  func run() throws {
    try IsoCLI.run {
      let context = try CommandContext.load(global)
      let sessions = FanoutSessions(lifecycle: ProjectLifecycle(context, noGitHub: true))
      let (record, rows) = try sessions.review(session)
      FanoutSessions.reviewLines(record, rows).forEach(context.output.out)
      for row in rows where stat || row.branch.index == branch {
        guard let selected = sessions.selected(row.branch) else { continue }
        let review = StageReview(selected)
        context.output.out("")
        context.output.out("--- b\(row.branch.index) (guest-reported) ---")
        review.summary(instance: row.branch.instance.rawValue).forEach(context.output.out)
        if row.branch.index == branch { review.textDiffs().forEach(context.output.out) }
      }
      if record.appliedBranch == nil {
        context.output.error(
          "Apply one branch with `iso fanout apply \(record.sessionID) --branch K --stage-id ID`.")
      }
    }
  }
}

struct FanoutApply: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "apply",
    abstract: "Apply one branch's reviewed stage to the workspace (once per session)")

  @OptionGroup var global: GlobalOptions
  @Argument(help: "Fan-out session id", transform: parseFanoutSession) var session: FanoutSessionID
  @Option(help: "Branch number", transform: parseFanoutBranch) var branch: FanoutBranchIndex
  @Option(help: "The stage id shown at review; any other stage is refused") var stageId: String
  @Option(
    help: ArgumentHelp(
      "Approve one execution-sensitive entry shown at review (repeatable; exact path)",
      valueName: "PATH"))
  var approveSensitive: [String] = []

  func run() throws {
    try IsoCLI.run {
      let context = try CommandContext.load(global)
      let sessions = FanoutSessions(lifecycle: ProjectLifecycle(context, noGitHub: true))
      let record = try FanoutStore.require(context.config, session)
      let target = try record.branch(branch)
      let instance = try InstanceStore.resolve(context.config, name: target.instance)
      let (manifest, applied) = try sessions.apply(
        session, branch: branch, stageID: stageId, approveSensitive: approveSensitive,
        confirm: TerminalStageConfirmation.make(global: global, instance: instance))
      context.diagnostics.log(
        .info,
        "Applied \(applied.count) changes from branch \(branch) (stage \(manifest.id)) to \(neutralizeControls(manifest.destination))"
      )
      context.output.error("Clean up the session with `iso fanout cleanup \(session)`.")
    }
  }
}

struct FanoutCleanup: ParsableCommand {
  static let configuration = CommandConfiguration(
    commandName: "cleanup",
    abstract: "Destroy every branch instance and discard unapplied stages")

  @OptionGroup var global: GlobalOptions
  @Argument(help: "Fan-out session id", transform: parseFanoutSession) var session: FanoutSessionID
  @Option(
    help: "Keep this branch as an ordinary named instance for manual follow-up",
    transform: parseFanoutBranch)
  var keep: FanoutBranchIndex?

  func run() throws {
    try IsoCLI.run {
      let context = try CommandContext.load(global)
      let sessions = FanoutSessions(lifecycle: ProjectLifecycle(context, noGitHub: true))
      let results = try sessions.cleanup(session, keep: keep)
      try FanoutCleanup.report(results, record: nil, context: context)
      if results.contains(where: { if case .left = $0.1 { true } else { false } }) {
        throw HostError("Some branches were not destroyed; see above.")
      }
    }
  }

  static func report(
    _ results: [(FanoutBranchIndex, FanoutSessions.BranchCleanup)], record: FanoutSessionRecord?,
    context: CommandContext
  ) throws {
    for (index, outcome) in results {
      let text =
        switch outcome {
        case .destroyed: "destroyed"
        case .kept: "kept as an ordinary instance"
        case .absent: "no instance"
        case .left(let reason): neutralizeControls(reason)
        }
      context.output.error("  b\(index): \(text)")
    }
  }
}
