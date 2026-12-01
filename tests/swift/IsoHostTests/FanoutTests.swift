import Foundation
import IsoConfiguration
import IsoCore
import Synchronization
import Testing

@testable import IsoHost

// MARK: Branch state

@Test func fanoutBranchFollowsTheDocumentedLifecycle() throws {
  var state = FanoutBranchState.pending
  for (event, expected) in [
    (FanoutEvent.boot, FanoutBranchState.booting), (.start, .running),
    (.agentExited(1), .exited(1)), (.checked(0), .checked(0)), (.staged("ab12"), .staged("ab12")),
    (.applied("ab12"), .applied("ab12")), (.destroy, .destroyed),
  ] {
    state = try state.next(event)
    #expect(state == expected)
  }
  // A branch without --check stages straight from exited; review may restage.
  #expect(try FanoutBranchState.exited(0).next(.staged("cd")) == .staged("cd"))
  #expect(try FanoutBranchState.staged("cd").next(.staged("ef")) == .staged("ef"))
  #expect(try FanoutBranchState.failed(.stage).next(.staged("ef")) == .staged("ef"))
}

@Test func fanoutBranchRefusesOutOfOrderTransitions() throws {
  let refused: [(FanoutBranchState, FanoutEvent)] = [
    (.pending, .start), (.pending, .agentExited(0)), (.booting, .agentExited(0)),
    (.running, .checked(0)), (.running, .staged("ab")), (.pending, .staged("ab")),
    // Apply needs the exact staged id.
    (.staged("ab"), .applied("cd")), (.checked(0), .applied("ab")),
    // Applied and destroyed are final, except that anything can be destroyed.
    (.applied("ab"), .fail(.agent)), (.applied("ab"), .staged("cd")),
    (.destroyed, .boot), (.destroyed, .fail(.boot)),
    (.failed(.boot), .staged("ab")), (.failed(.agent), .start),
  ]
  for (state, event) in refused {
    #expect(throws: FanoutTransitionError.self, "\(state) on \(event)") {
      try state.next(event)
    }
  }
  for state in [FanoutBranchState.pending, .booting, .running, .exited(3), .checked(1)] {
    for reason in FanoutFailure.allCases {
      #expect(try state.next(.fail(reason)) == .failed(reason))
    }
  }
  #expect(try FanoutBranchState.applied("ab").next(.destroy) == .destroyed)
}

@Test func fanoutBranchStateRoundTripsAndRejectsMalformedRecords() throws {
  for state in [
    FanoutBranchState.pending, .booting, .running, .exited(-1), .checked(137),
    .staged("0123456789abcdef"), .applied("ffffffffffffffff"), .failed(.interrupted), .destroyed,
  ] {
    let data = try JSONEncoder().encode(state)
    #expect(try JSONDecoder().decode(FanoutBranchState.self, from: data) == state)
  }
  for bad in [
    #"{"state":"staged","stage_id":"../x"}"#, #"{"state":"staged"}"#, #"{"state":"won"}"#,
    #"{"state":"failed","reason":"guest"}"#, #"{"state":"exited"}"#,
    #"{"state":"staged","stage_id":"0a1b"}"#,
  ] {
    #expect(throws: (any Error).self, "\(bad)") {
      try JSONDecoder().decode(FanoutBranchState.self, from: Data(bad.utf8))
    }
  }
}

// MARK: Admission

private func admission(
  _ n: Int, each: (UInt64, UInt64, UInt64), host: (UInt64, UInt64, UInt64),
  leased: (UInt64, UInt64) = (0, 0), reserve: (UInt64, UInt64, UInt64) = (0, 0, 0)
) -> FanoutAdmission {
  FanoutAdmission(
    requested: n, perBranch: .init(memoryMiB: each.0, vcpus: each.1, diskGiB: each.2),
    host: .init(memoryMiB: host.0, vcpus: host.1, diskGiB: host.2),
    leased: .init(memoryMiB: leased.0, vcpus: leased.1, diskGiB: 0),
    reserve: .init(memoryMiB: reserve.0, vcpus: reserve.1, diskGiB: reserve.2))
}

@Test func fanoutAdmissionIsAllOrNothingAcrossResources() {
  let fits = admission(3, each: (4096, 2, 8), host: (32768, 10, 100), reserve: (4096, 2, 20))
  #expect(fits.admitted)
  #expect(fits.largestFit == 4)  // vCPUs: (10 - 2) / 2
  #expect(fits.shortfalls.isEmpty)

  let leased = admission(
    3, each: (4096, 2, 8), host: (32768, 10, 100), leased: (16384, 4), reserve: (4096, 2, 20))
  #expect(!leased.admitted)
  #expect(leased.largestFit == 2)
  // Memory exactly fits (32768 - 16384 - 4096 = 3 × 4096); vCPUs do not.
  #expect(leased.shortfalls.count == 1)
  #expect(leased.shortfalls.first?.hasPrefix("vCPUs") == true)
  #expect(leased.lines.last?.contains("refuse") == true)

  // The BranchVM failure: 20 × 1 GiB on a 6 GiB host is refused up front.
  let thrash = admission(16, each: (1024, 1, 1), host: (6144, 64, 1000))
  #expect(!thrash.admitted)
  #expect(thrash.largestFit == 6)

  let disk = admission(4, each: (1024, 1, 50), host: (65536, 64, 120), reserve: (0, 0, 20))
  #expect(!disk.admitted)
  #expect(disk.largestFit == 2)
  #expect(disk.shortfalls.first?.hasPrefix("disk") == true)
}

@Test func fanoutAdmissionNeverUnderflowsWhenReservesExceedTheHost() {
  let starved = admission(
    2, each: (1024, 1, 1), host: (2048, 2, 10), leased: (4096, 4), reserve: (8192, 8, 100))
  #expect(starved.available == .zero)
  #expect(starved.largestFit == 0)
  #expect(!starved.admitted)
  let free = admission(16, each: (0, 0, 0), host: (1, 1, 1))
  #expect(free.largestFit == FanoutBranchIndex.maximum)
}

@Test func fanoutLeasesCountOnlyWellFormedLeases() {
  let good =
    #"{"schema":"iso.vm-lease/v1","sandbox":"s","guest_os":"linux","cpus":4,"memory_mib":8192}"#
  #expect(
    FanoutHostProbe.parse(Array(good.utf8))
      == FanoutResources(memoryMiB: 8192, vcpus: 4, diskGiB: 0))
  for bad in [
    #"{"schema":"iso.vm-lease/v2","cpus":4,"memory_mib":1}"#, #"{"schema":"iso.vm-lease/v1"}"#,
    #"{"schema":"iso.vm-lease/v1","cpus":-1,"memory_mib":1}"#, "not json",
  ] {
    #expect(FanoutHostProbe.parse(Array(bad.utf8)) == nil, "\(bad)")
  }
}

@Test func fanoutLeaseDirectoryIgnoresUnlockedLeases() throws {
  let root = try scratchDirectory("fanout-leases")
  defer { removeScratch(root) }
  let body =
    #"{"schema":"iso.vm-lease/v1","sandbox":"s","guest_os":"linux","cpus":2,"memory_mib":1024}"#
  try writeFile(root + "/stale.json", body, mode: 0o600)
  try writeFile(root + "/live.json", body, mode: 0o600)
  let fd = open(root + "/live.json", O_RDONLY)
  defer { close(fd) }
  // A lease counts only while another open file description holds its lock.
  #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
  #expect(
    FanoutHostProbe.leased(directory: root)
      == FanoutResources(memoryMiB: 1024, vcpus: 2, diskGiB: 0))
}

// MARK: Session record

private func sessionConfig(_ root: String) throws -> IsoConfig {
  let value = try ConfigLoader.parse(
    Array("{\"data_dir\": \"\(root)\"}".utf8), format: .json, path: "c", limits: .configuration)
  return try ConfigLoader.decode(value, path: "c", environment: .empty)
}

private func record(_ config: IsoConfig, owner: Owner, branches: Int) throws
  -> FanoutSessionRecord
{
  let id = try FanoutStore.newID()
  return FanoutSessionRecord(
    schemaVersion: FanoutSessionRecord.schemaVersion, backend: StateSchema.backend, sessionID: id,
    ownerID: owner.id, createdAt: "2026-12-01T00:00:00Z", workspace: "/tmp/proj", agent: "claude",
    image: "default", check: ["make", "test"],
    branches: try (1...branches).map { value in
      let index = try FanoutBranchIndex(value)
      return FanoutBranch(
        index: index,
        instance: try FanoutStore.instanceName(project: "proj", session: id, branch: index),
        runSession: try HexID(randomHex(16)), state: .pending)
    }, appliedBranch: nil)
}

@Test func fanoutSessionRefusesASecondApply() throws {
  let root = try scratchDirectory("fanout-apply")
  defer { removeScratch(root) }
  let config = try sessionConfig(root)
  let owner = try Owner.loadOrInit(config)
  var session = try record(config, owner: owner, branches: 3)
  let first = try FanoutBranchIndex(1)
  let second = try FanoutBranchIndex(2)
  try session.checkApply(first)
  try session.update(first) {
    $0.state = .staged("0123456789abcdef")
    try $0.apply(.applied("0123456789abcdef"))
  }
  session.appliedBranch = first
  #expect(throws: HostError.self) { try session.checkApply(second) }
  #expect(throws: HostError.self) { try session.checkApply(first) }
  // The refusal survives a reload: it is part of the record, not memory.
  try FanoutStore.save(session, config: config)
  let loaded = try #require(try FanoutStore.load(config, session.sessionID))
  #expect(loaded == session)
  #expect(throws: HostError.self) { try loaded.checkApply(second) }
  #expect(FanoutStore.list(config).map(\.sessionID) == [session.sessionID])
  try FanoutStore.remove(config, session.sessionID)
  #expect(try FanoutStore.load(config, session.sessionID) == nil)
}

@Test func fanoutSessionOfAnotherInstallationIsRefused() throws {
  let root = try scratchDirectory("fanout-owner")
  defer { removeScratch(root) }
  let config = try sessionConfig(root)
  _ = try Owner.loadOrInit(config)
  let foreign = Owner(
    schemaVersion: StateSchema.ownerVersion, backend: StateSchema.backend,
    ownerID: try OwnerID(String(repeating: "cd", count: 16)))
  let session = try record(config, owner: foreign, branches: 2)
  try FanoutStore.save(session, config: config)
  #expect(throws: HostError.self) { try FanoutStore.require(config, session.sessionID) }
}

@Test func fanoutInstanceNamesAreValidAndDistinct() throws {
  let id = try FanoutSessionID("0123456789ab")
  let long = String(repeating: "project.with spaces/", count: 8)
  var names = Set<InstanceName>()
  for value in 1...FanoutBranchIndex.maximum {
    let name = try FanoutStore.instanceName(
      project: long, session: id, branch: try FanoutBranchIndex(value))
    #expect(name.rawValue.hasSuffix("-fo0123456789ab-b\(value)"))
    #expect(name.rawValue.utf8.count <= InstanceName.maxLength)
    names.insert(name)
  }
  #expect(names.count == FanoutBranchIndex.maximum)
  #expect(throws: ValidationError.self) { try FanoutSessionID("0123456789AB") }
  #expect(throws: ValidationError.self) { try FanoutBranchIndex(0) }
  #expect(throws: ValidationError.self) { try FanoutBranchIndex(17) }
}

// MARK: Guest output

@Test func fanoutLogReplacesControlsAndStopsAtItsCap() throws {
  let root = try scratchDirectory("fanout-log")
  defer { removeScratch(root) }
  #expect(
    FanoutLog.sanitize(Array("a\u{1b}[2Jb\tc\n\u{7f}".utf8)[...]) == Array("a?[2Jb\tc\n?".utf8))
  let path = root + "/agent.log"
  let log = try FanoutLog(path: path)
  log.append(Array(repeating: UInt8(ascii: "x"), count: FanoutLog.limit - 2)[...])
  log.append(Array("yyyy".utf8)[...])
  log.append(Array("zzzz".utf8)[...])
  let text = try #require(readFile(path))
  #expect(
    text.hasPrefix(
      String(repeating: "x", count: FanoutLog.limit - 2) + "yy\n[iso: output truncated"))
  #expect(!text.contains("z"))
  // A log is created fresh and never follows or reuses an existing path.
  #expect(throws: HostError.self) { try FanoutLog(path: path) }
  var info = stat()
  #expect(stat(path, &info) == 0 && info.st_mode & 0o777 == 0o600)
}

// MARK: Headless launch

private func plan(_ id: String, terminal: AgentTerminalMode? = nil) throws -> AgentLaunchPlan {
  let definition: AgentDefinition
  if let terminal {
    definition = try AgentDefinitionDecoder.decode(
      Array(
        #"{"schema_version":1,"id":"\#(id)","display_name":"t","launch":{"argv":["sh"],"terminal":"\#(terminal.rawValue)"},"auth_adapter":"none"}"#
          .utf8), path: "d.json", format: .json)
  } else {
    definition = try #require(AgentCatalog.builtin(try AgentDefinitionID(id)))
  }
  return try AgentLaunchPlanner.plan(
    definition: definition, source: .builtin, definitionHash: "h", cliImage: nil, cliProfiles: [],
    ask: false)
}

@Test func fanoutRunsOnlyAgentsThatDeclareAHeadlessMode() throws {
  #expect(AgentDispatch.headlessRefusal(try plan("claude"), passthrough: ["fix it"]) == nil)
  #expect(AgentDispatch.headlessRefusal(try plan("codex"), passthrough: ["fix it"]) == nil)
  #expect(
    AgentDispatch.headlessRefusal(try plan("antigravity"), passthrough: ["fix it"])?.contains(
      "no headless mode") == true)
  #expect(
    AgentDispatch.headlessRefusal(try plan("claude"), passthrough: [])?.contains("prompt") == true)
  #expect(
    AgentDispatch.headlessRefusal(try plan("tool", terminal: .auto), passthrough: ["x"])?.contains(
      "never") == true)
  #expect(
    AgentDispatch.headlessRefusal(try plan("tool", terminal: .never), passthrough: ["x"]) == nil)
}

@Test func headlessInvocationsUseTheAdaptersNonInteractiveForm() throws {
  let claude = try AgentDispatch.invocation(
    plan: try plan("claude"), passthrough: ["fix it"], guestUser: .default, codexAccount: false,
    stdinIsTerminal: true, stdoutIsTerminal: true, headless: true)
  #expect(Array(claude.argv.dropFirst()) == ["-p", "fix it"])
  #expect(!claude.allocatePTY)
  let codex = try AgentDispatch.invocation(
    plan: try plan("codex"), passthrough: ["fix it"], guestUser: .default, codexAccount: false,
    stdinIsTerminal: true, stdoutIsTerminal: true, headless: true)
  #expect(
    Array(codex.argv.dropFirst()) == [
      "exec", "--dangerously-bypass-approvals-and-sandbox", "fix it",
    ])
  #expect(!codex.allocatePTY)
  #expect(throws: HostError.self) {
    try AgentDispatch.invocation(
      plan: try plan("antigravity"), passthrough: ["x"], guestUser: .default, codexAccount: false,
      stdinIsTerminal: false, stdoutIsTerminal: false, headless: true)
  }
  // Interactive launches are unchanged.
  let interactive = try AgentDispatch.invocation(
    plan: try plan("claude"), passthrough: ["fix it"], guestUser: .default, codexAccount: false,
    stdinIsTerminal: true, stdoutIsTerminal: true)
  #expect(Array(interactive.argv.dropFirst()) == ["fix it"])
}

// MARK: Audit

@Test func fanoutAuditRequestNamesItsSessionAndOtherwiseOmitsTheField() throws {
  let plain = AuditFacts.Request(
    command: .run, role: .managed, lifecycle: .disposable, requestedAgent: "claude",
    requestedInstance: nil, permissionMode: .bypass, isoVersion: "iso 0")
  let plainJSON = String(decoding: try JSONEncoder().encode(plain), as: UTF8.self)
  #expect(!plainJSON.contains("fanout"))
  let branch = AuditFacts.Request(
    command: .run, role: .managed, lifecycle: .disposable, requestedAgent: "claude",
    requestedInstance: nil, permissionMode: .bypass, isoVersion: "iso 0",
    fanout: .init(sessionID: try FanoutSessionID("00112233aabb"), branch: try FanoutBranchIndex(2)))
  let data = try JSONEncoder().encode(branch)
  #expect(String(decoding: data, as: UTF8.self).contains(#""fanout":{"#))
  #expect(try JSONDecoder().decode(AuditFacts.Request.self, from: data) == branch)
  #expect(
    try JSONDecoder().decode(AuditFacts.Request.self, from: try JSONEncoder().encode(plain))
      == plain)
}

// MARK: Review fixes

@Test func aKeptBranchLeavesEveryLaterCleanupAlone() throws {
  for state in [FanoutBranchState.staged("ab"), .exited(0), .failed(.boot), .running] {
    #expect(try state.next(.keep) == .kept)
  }
  for event in [FanoutEvent.destroy, .fail(.agent), .staged("ab"), .keep, .boot] {
    #expect(throws: FanoutTransitionError.self) { try FanoutBranchState.kept.next(event) }
  }
  #expect(throws: FanoutTransitionError.self) { try FanoutBranchState.destroyed.next(.keep) }
  let data = try JSONEncoder().encode(FanoutBranchState.kept)
  #expect(try JSONDecoder().decode(FanoutBranchState.self, from: data) == .kept)
}

@Test func aPartialApplySpendsTheSessionsOneApply() throws {
  #expect(try FanoutBranchState.staged("ab").next(.fail(.apply)) == .failed(.apply))
  #expect(throws: FanoutTransitionError.self) {
    try FanoutBranchState.failed(.apply).next(.applied("ab"))
  }
}

@Test func aFinishedAgentStaysReviewableWhenItsCheckIsInterrupted() throws {
  let index = try FanoutBranchIndex(1)
  var outcome = FanoutWorkflow.Outcome(index: index)
  outcome.agent = .exited(0)
  outcome.interrupted = true
  #expect(FanoutWorkflow.events(for: outcome) == [.agentExited(0)])
  outcome.check = .exited(2)
  #expect(FanoutWorkflow.events(for: outcome) == [.agentExited(0), .checked(2)])
  var lost = FanoutWorkflow.Outcome(index: index)
  #expect(FanoutWorkflow.events(for: lost) == [.fail(.agent)])
  lost.interrupted = true
  #expect(FanoutWorkflow.events(for: lost) == [.fail(.interrupted)])
  outcome.agent = .signaled(9)
  #expect(FanoutWorkflow.events(for: outcome).first == .agentExited(137))
}

@Test func onlyARequestedCheckIsReportedInterrupted() throws {
  var outcome = FanoutWorkflow.Outcome(index: try FanoutBranchIndex(1))
  outcome.agent = .exited(0)
  outcome.interrupted = true
  #expect(FanoutWorkflow.detail(for: outcome, checkRequested: false) == nil)
  #expect(
    FanoutWorkflow.detail(for: outcome, checkRequested: true)
      == "interrupted before the check finished")
  outcome.check = .exited(1)
  #expect(FanoutWorkflow.detail(for: outcome, checkRequested: true) == nil)
  outcome.error = "boom"
  #expect(FanoutWorkflow.detail(for: outcome, checkRequested: false) == "boom")
}

@Test func aRunningSessionIsVisibleOnlyWhileItsProcessHoldsTheLock() throws {
  let root = try scratchDirectory("fanout-active")
  defer { removeScratch(root) }
  let config = try sessionConfig(root)
  let owner = try Owner.loadOrInit(config)
  let session = try record(config, owner: owner, branches: 2)
  try FanoutStore.save(session, config: config)
  #expect(!FanoutStore.isActive(config, session.sessionID))
  let running = session.branches[0].index
  // A record left `running` by a run that died is finished for `logs --follow`.
  #expect(FanoutStore.branchFinished(config, session.sessionID, running))
  let active = try FanoutStore.holdActive(config, session.sessionID)
  #expect(!FanoutStore.branchFinished(config, session.sessionID, running))
  #expect(FanoutStore.isActive(config, session.sessionID))
  #expect(throws: HostError.self) { try FanoutStore.requireIdle(config, session.sessionID) }
  #expect(throws: HostError.self) { try FanoutStore.holdActive(config, session.sessionID) }
  let branch = session.branches[1].runSession
  #expect(try FanoutStore.activeSession(config, owning: branch) == session.sessionID)
  #expect(try FanoutStore.activeSession(config, owning: try HexID(randomHex(16))) == nil)
  // An unrelated record that cannot be read hides nothing.
  let garbage = try FanoutStore.newID()
  try writeFile(FanoutStore.path(config, garbage), "{not json")
  #expect(try FanoutStore.activeSession(config, owning: branch) == session.sessionID)
  var unreadable: [FanoutSessionID] = []
  #expect(FanoutStore.list(config) { id, _ in unreadable.append(id) }.count == 1)
  #expect(unreadable == [garbage])
  active.release()
  #expect(!FanoutStore.isActive(config, session.sessionID))
  try FanoutStore.requireIdle(config, session.sessionID)
  #expect(try FanoutStore.activeSession(config, owning: branch) == nil)
}

@Test func plannedNamesMatchTheNamesARunCreates() throws {
  let id = try FanoutSessionID("0123456789ab")
  for project in ["p", String(repeating: "long-project-name", count: 5)] {
    for value in [1, 9, 16] {
      let branch = try FanoutBranchIndex(value)
      let planned = FanoutStore.plannedName(project: project, branch: branch)
      let created = try FanoutStore.instanceName(project: project, session: id, branch: branch)
      #expect(planned.replacingOccurrences(of: "<session>", with: id.rawValue) == created.rawValue)
    }
  }
}

@Test func branchesBootWithoutTheConfiguredPortForwards() throws {
  let configured = [try PortForward(guest: 3000, host: 3000)]
  var boot = BootOptions(
    forwardPorts: [try PortForward(guest: 8080, host: 18080)],
    configTarget: ConfigTarget(path: "/c.jsonc", format: .jsonc))
  #expect(boot.forwards(configured: configured).count == 2)
  boot.configuredForwards = false
  #expect(boot.forwards(configured: configured) == boot.forwardPorts)
}

@Test func reviewCountsContentLinesThatLookLikeHeaders() {
  let diff = StageReview.diff(old: ["a", "--x"], new: ["++i;", "a"])
  #expect(diff.added == 1 && diff.removed == 1 && diff.complete)
  // Counted from the whole edit script, not the truncated hunks.
  let long = StageReview.diff(old: [], new: (0..<2000).map { "line \($0)" })
  #expect(long.added == 2000 && long.hunks.count <= StageReview.lineLimit + 1)
  // A skipped diff is not counted, and says so.
  let many = (0..<6000).map(String.init)
  #expect(!StageReview.diff(old: many, new: many.reversed()).complete)
}

/// Stopping a captured command acts only on a numeric id read from a
/// regular file, never blocks on a FIFO, and reaches a process that is not a
/// group leader through the fallback.
@Test func stoppingACapturedCommandTrustsOnlyANumericPID() throws {
  let root = try scratchDirectory("fanout-stop")
  defer { removeScratch(root) }
  func stop(_ pidFiles: String...) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", InteractiveSSH.stopCapturedCommand(pidFiles: pidFiles).rendered]
    try process.run()
    process.waitUntilExit()
    return process.terminationStatus
  }
  try writeFile(root + "/bad.pid", "1; touch \(root)/pwned")
  #expect(try stop(root + "/bad.pid") == 0)
  #expect(!FileManager.default.fileExists(atPath: root + "/pwned"))
  // A record that is not a process id is not acted on at all.
  #expect(FileManager.default.fileExists(atPath: root + "/bad.pid"))
  #expect(try stop(root + "/missing.pid") == 0)
  #expect(mkfifo(root + "/fifo.pid", 0o600) == 0)
  let started = ContinuousClock.now
  #expect(try stop(root + "/fifo.pid", root + "/missing.pid") == 0)
  #expect(ContinuousClock.now - started < .seconds(5))
  let sleeper = Process()
  sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep")
  sleeper.arguments = ["30"]
  try sleeper.run()
  try writeFile(root + "/live.pid", "\(sleeper.processIdentifier)\n")
  #expect(try stop(root + "/bad.pid", root + "/live.pid") == 0)
  sleeper.waitUntilExit()
  #expect(sleeper.terminationReason == .uncaughtSignal)
  #expect(!FileManager.default.fileExists(atPath: root + "/live.pid"))
}

/// Two fan-outs never admit against the same free capacity: the second
/// waits until the first has booted its branches.
@Test func fanoutAdmissionIsSerializedAcrossRuns() throws {
  let root = try scratchDirectory("fanout-admission-lock")
  defer { removeScratch(root) }
  let config = try sessionConfig(root)
  var waited = false
  let first = try FanoutStore.lockAdmission(config) { waited = true }
  #expect(!waited)
  final class Waited: Sendable { let value = Mutex(false) }
  let secondWaited = Waited()
  let acquired = DispatchSemaphore(value: 0)
  Thread {
    let second = try? FanoutStore.lockAdmission(config) {
      secondWaited.value.withLock { $0 = true }
    }
    second?.release()
    acquired.signal()
  }.start()
  #expect(acquired.wait(timeout: .now() + 0.5) == .timedOut)
  #expect(secondWaited.value.withLock { $0 })
  first.release()
  #expect(acquired.wait(timeout: .now() + 5) == .success)
}

/// `iso fanout cleanup` discards a branch's stage only after the instance
/// passed every identity check a destroy needs.
@Test func cleanupDiscardsAStageOnlyForAProvenInstance() throws {
  typealias Decision = RunSessionStore.CleanupDecision
  #expect(FanoutSessions.provesIdentity(Decision.leave(.pendingStage, "")))
  #expect(FanoutSessions.provesIdentity(Decision.leave(.dryRun, "")))
  for reason in [
    RunSessionStore.LeaveReason.active, .noInstance, .noMarker, .markerMismatch, .foreignSandbox,
    .sandboxMismatch, .noSandboxRecord,
  ] {
    #expect(!FanoutSessions.provesIdentity(Decision.leave(reason, "")))
  }
  #expect(!FanoutSessions.provesIdentity(Decision.destroy(try InstanceName("x"))))
}
