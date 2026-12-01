import Foundation
import IsoConfiguration
import IsoCore
import Synchronization
import Testing

@testable import IsoHost

private enum WorkloadLaunch: CaseIterable, Sendable {
  case shell, command, exec, reporting, reportingPTY

  func launch(_ guest: FakeGuest, _ session: WorkloadSession) throws {
    switch self {
    case .shell:
      try InteractiveSSH.run(guest.client, session, [], diagnostics: guest.sink.diagnostics)
    case .command:
      try InteractiveSSH.runCommand(
        guest.client, session, ["true"], diagnostics: guest.sink.diagnostics)
    case .exec:
      try InteractiveSSH.exec(guest.client, session, ["true"], diagnostics: guest.sink.diagnostics)
    case .reporting, .reportingPTY:
      let result = try InteractiveSSH.runReporting(
        guest.client, session, ["true"], workingDirectory: GuestPath("/workspace"),
        allocatePTY: self == .reportingPTY, diagnostics: guest.sink.diagnostics)
      #expect(result.succeeded)
    }
  }
}

@Test(arguments: WorkloadLaunch.allCases)
private func workloadLaunchRechecksImmediatelyBeforeSpawning(launch: WorkloadLaunch) throws {
  let guest = try FakeGuest()
  defer { guest.remove() }
  let marker = guest.root + "/launched"
  try writeFile(
    guest.root + "/bin/ssh",
    // The value travels only under its alias; the raw name stays unset.
    "#!/bin/sh\nprintf '%s%s' \"$ISO_SSH_ENV_0\" \"${GUEST_VAR-}\" > '\(marker)'\n", mode: 0o755)
  let state = Mutex((healthy: true, checks: 0))
  var session = try WorkloadSession(session: SSHSession(target: guest.target), supervision: nil) {
    let healthy = state.withLock { value in
      value.checks += 1
      return value.healthy
    }
    guard healthy else { throw HostError("test readiness revoked") }
  }
  #expect(state.withLock { $0.checks } == 1)
  session.env.set("GUEST_VAR", Secret("intentionally-forwarded"))
  try launch.launch(guest, session)
  #expect(readFile(marker) == "intentionally-forwarded")
  #expect(state.withLock { $0.checks } == 2)
  try FileManager.default.removeItem(atPath: marker)
  state.withLock { $0.healthy = false }
  #expect(throws: HostError("test readiness revoked")) { try launch.launch(guest, session) }
  #expect(state.withLock { $0.checks } == 3)
  #expect(!FileManager.default.fileExists(atPath: marker))
}

@Test(arguments: WorkloadLaunch.allCases)
private func workloadLaunchesKeepTheirPTYPolicy(launch: WorkloadLaunch) throws {
  let guest = try FakeGuest()
  defer { guest.remove() }
  let argv = guest.root + "/argv"
  try writeFile(
    guest.root + "/bin/ssh",
    "#!/bin/sh\nprintf '%s\\n' \"TERM=${TERM-unset}\" \"$@\" > '\(argv)'\n", mode: 0o755)
  let session = try WorkloadSession(session: SSHSession(target: guest.target), supervision: nil) {}
  try launch.launch(guest, session)
  let lines = (readFile(argv) ?? "").split(separator: "\n").map(String.init)
  let interactive = launch == .shell || launch == .reportingPTY
  #expect(lines.contains("-t") == interactive)
  // Only a PTY launch chooses a guest TERM; any other value is the stub
  // shell's own default, which differs between shells.
  #expect((lines.first == "TERM=xterm-256color") == interactive)
  let workingDirectory = interactive || launch == .reporting
  #expect(lines.last?.hasPrefix(workingDirectory ? "cd " : "'true'") == true)
}

@Test(arguments: WorkloadLaunch.allCases)
private func workloadFailuresCarryTheWorkloadStatus(launch: WorkloadLaunch) throws {
  let guest = try FakeGuest()
  defer { guest.remove() }
  try writeFile(guest.root + "/bin/ssh", "#!/bin/sh\nexit 7\n", mode: 0o755)
  let session = try WorkloadSession(session: SSHSession(target: guest.target), supervision: nil) {}
  if launch == .reporting || launch == .reportingPTY {
    let result = try InteractiveSSH.runReporting(
      guest.client, session, ["true"], workingDirectory: GuestPath("/workspace"),
      allocatePTY: launch == .reportingPTY, diagnostics: guest.sink.diagnostics)
    #expect(result == .exited(7))
    return
  }
  #expect(throws: WorkloadExit(.exited(7), reported: launch == .shell)) {
    try launch.launch(guest, session)
  }
}

/// Only `exec` closes stdin (`/dev/null`); every other launch hands the
/// guest command this process's own stdin. When the runner's stdin is itself
/// `/dev/null` the inherited case cannot be told apart, but `exec` still is.
@Test(arguments: WorkloadLaunch.allCases)
private func workloadLaunchesKeepTheirStdinPolicy(launch: WorkloadLaunch) throws {
  let guest = try FakeGuest()
  defer { guest.remove() }
  let seen = guest.root + "/stdin"
  try writeFile(
    guest.root + "/bin/ssh",
    "#!/bin/sh\nif [ /dev/stdin -ef /dev/null ]; then echo null; else echo other; fi > '\(seen)'\n",
    mode: 0o755)
  let session = try WorkloadSession(session: SSHSession(target: guest.target), supervision: nil) {}
  try launch.launch(guest, session)
  var own = stat()
  var null = stat()
  #expect(fstat(0, &own) == 0 && stat("/dev/null", &null) == 0)
  let ownIsNull = (own.st_mode & S_IFMT) == S_IFCHR && own.st_rdev == null.st_rdev
  let expected = launch == .exec || ownIsNull ? "null\n" : "other\n"
  #expect(readFile(seen) == expected)
}

/// Administrative commands (bootstrap steps, hooks) run `ssh -n` on
/// `/dev/null`: input piped to iso belongs to the workload launched after them.
/// Commands given their own input and workloads do not get `-n`.
@Test func administrativeCommandsNeverReadTheHostsStdin() throws {
  let guest = try FakeGuest()
  defer { guest.remove() }
  let seen = guest.root + "/stdin"
  // Only the remote `cat` calls own their stdin pipe and drain it. The
  // workload inherits the runner's stdin, which xctrace (or a terminal)
  // leaves open, so draining it would never return.
  try writeFile(
    guest.root + "/bin/ssh",
    """
    #!/bin/sh
    case " $* " in *" -n "*) n=n ;; *) n=- ;; esac
    if [ /dev/stdin -ef /dev/null ]; then s=null; else s=other; fi
    echo "$n $s" >> '\(seen)'
    for remote; do :; done
    case "$remote" in cat | "'cat'") cat > /dev/null ;; esac

    """, mode: 0o755)
  let client = guest.client
  try client.exec(guest.target, RemoteCommand().literal("true"))
  var session = SSHSession(target: guest.target)
  try client.exec(session, RemoteCommand().literal("true"))
  session.env.set("GUEST_VAR", Secret("1"))
  try client.exec(session, RemoteCommand().literal("true"))
  try client.exec(guest.target, RemoteCommand().literal("cat"), stdin: Array("x".utf8))
  try client.exec(session, RemoteCommand().literal("cat"), stdin: Array("x".utf8))
  #expect(rustLines(readFile(seen) ?? "") == ["n null", "n null", "n null", "- other", "- other"])

  try FileManager.default.removeItem(atPath: seen)
  let workload = try WorkloadSession(session: SSHSession(target: guest.target), supervision: nil) {}
  try InteractiveSSH.runCommand(client, workload, ["true"], diagnostics: guest.sink.diagnostics)
  #expect(rustLines(readFile(seen) ?? "").map { $0.prefix(1) } == ["-"])
}

@Test func workloadExitStatusNeverFallsThroughToSuccess() {
  #expect(WorkloadExit(.exited(7)).status == 7)
  #expect(WorkloadExit(.exited(2)).description == "Remote command exited with status 2")
  #expect(WorkloadExit(.signaled(9)).status == 1)
  #expect(WorkloadExit(.signaled(9)).description.contains("signal 9"))
  #expect(WorkloadExit(.exited(0)).status == 1)
  #expect(ProcessRunner.Termination.exited(0).exitStatus == 0)
  #expect(ProcessRunner.Termination.exited(5).exitStatus == 5)
  #expect(ProcessRunner.Termination.signaled(9).exitStatus == 1)
}

@Test func workloadConstructionRefusesPreparationInvalidatedReadiness() throws {
  let guest = try FakeGuest()
  defer { guest.remove() }
  let healthy = Mutex(true)
  let prepared = SSHSession(target: guest.target)
  healthy.withLock { $0 = false }
  #expect(throws: HostError("test changed during preparation")) {
    _ = try WorkloadSession(session: prepared, supervision: nil) {
      guard healthy.withLock({ $0 }) else { throw HostError("test changed during preparation") }
    }
  }
  #expect(guest.log("commands.log").isEmpty)
}

func workloadRunning(
  _ guest: FakeGuest, identity: WorkloadHandoff.Identity?, pid: Int32 = 81564,
  host: String = "10.231.2.2"
) throws -> AppleBackend.Running {
  let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appending(path: "../../fixtures/iso-sandbox").standardized
  let bytes = try Data(contentsOf: fixtures.appending(path: "inspect-running.json"))
  let text = String(decoding: bytes, as: UTF8.self).replacingOccurrences(
    of: "81564", with: String(pid))
  let inspection = try StateStore.decode(SandboxInspection.self, Array(text.utf8), path: "fixture")
  let machine = try MachineName("iso-0a1b2c3d-00112233445566ff")
  let owner = try OwnerID("0a1b2c3d00112233445566778899aabb")
  let ready = try IsolationGate.verifyEffective(
    inspection,
    .init(
      sandbox: machine, owner: owner,
      runtimeRoot: "/Users/me/.iso/backends/apple-container-v1/runtime",
      resources: Resources(cpus: 2, memoryBytes: 2_147_483_648), egress: .open))
  let sidecar = try StateStore.decode(
    MachineSidecar.self,
    Array(
      #"""
      {"schema_version":2,"backend":"apple-container","owner_id":"0a1b2c3d00112233445566778899aabb",
       "machine_id":"iso-0a1b2c3d-00112233445566ff","image_ref":"iso-image/default:1",
       "image_digest":"sha256:\#(String(repeating: "b", count: 64))","image_manifest_id":"m1",
       "guest_user":"ubuntu","requested_cpus":2,"requested_memory_bytes":2147483648,
       "host_key_fingerprint":"SHA256:synthetic","last_observed_owner_pid":81564,
       "last_observed_ip":"10.231.2.2","reenroll_host_key":false,
       "created_at":"2026-09-27T00:00:00Z","runtime_identity":"fixture","lifecycle":"reusable"}
      """#.utf8), path: "fixture")
  return AppleBackend.Running(
    instance: try testInstance(guest.root + "/instance"), sidecar: sidecar, ready: ready,
    target: SSHTarget(
      host: host, port: 22, user: .default, keyPath: guest.target.keyPath,
      knownHosts: guest.target.knownHosts, alias: guest.target.alias), handoffIdentity: identity)
}

@Test(arguments: [
  "healthy", "stopped", "unhealthy", "owner", "target", "boot", "policy", "egress-key",
  "broker-key", "providers", "missing-identity",
])
func workloadHandoffRequiresFreshUnchangedIdentity(change: String) throws {
  let guest = try FakeGuest()
  defer { guest.remove() }
  let policy = FilteredHandoff.BootPolicy(
    bootID: String(repeating: "a", count: 32),
    policyHash: "sha256:" + String(repeating: "b", count: 64))
  let identity = WorkloadHandoff.Identity(
    policy: policy, egressKey: "verified-egress-key",
    brokerKeys: [.anthropic: "verified-anthropic-key", .openai: "verified-openai-key"])
  let expected = try workloadRunning(guest, identity: identity)
  let changed = WorkloadHandoff.Identity(
    policy: FilteredHandoff.BootPolicy(
      bootID: change == "boot" ? String(repeating: "c", count: 32) : policy.bootID,
      policyHash: change == "policy"
        ? "sha256:" + String(repeating: "d", count: 64) : policy.policyHash),
    egressKey: change == "egress-key" ? "replacement-egress-key" : identity.egressKey,
    brokerKeys: change == "providers"
      ? [.anthropic: "verified-anthropic-key"]
      : [
        .anthropic: change == "broker-key" ? "replacement-anthropic-key" : "verified-anthropic-key",
        .openai: "verified-openai-key",
      ])
  let current = try workloadRunning(
    guest, identity: change == "missing-identity" ? nil : changed,
    pid: change == "owner" ? 81565 : 81564,
    host: change == "target" ? "10.231.2.3" : "10.231.2.2")
  var inspections = 0
  func inspect() throws -> AppleBackend.Running? {
    inspections += 1
    if change == "unhealthy" { throw HostError("test authenticated probe failed") }
    return change == "stopped" ? nil : current
  }
  if change == "healthy" {
    try WorkloadHandoff.require(expected, inspect: inspect)
  } else {
    #expect(throws: (any Error).self) { try WorkloadHandoff.require(expected, inspect: inspect) }
  }
  #expect(inspections == 1)
}

@Test func workloadHandoffPreservesNonfilteredCompatibility() throws {
  let guest = try FakeGuest()
  defer { guest.remove() }
  let running = try workloadRunning(guest, identity: nil)
  try WorkloadHandoff.require(running) {
    throw HostError("nonfiltered compatibility should not re-probe")
  }
}

private enum SupervisedLaunch: CaseIterable, Sendable {
  case command, exec, reporting

  func launch(_ guest: FakeGuest, _ session: WorkloadSession, _ command: [String]) throws {
    switch self {
    case .command:
      try InteractiveSSH.runCommand(
        guest.client, session, command, diagnostics: guest.sink.diagnostics)
    case .exec:
      try InteractiveSSH.exec(guest.client, session, command, diagnostics: guest.sink.diagnostics)
    case .reporting:
      _ = try InteractiveSSH.runReporting(
        guest.client, session, command, workingDirectory: GuestPath("/"),
        allocatePTY: false, diagnostics: guest.sink.diagnostics)
    }
  }
}

@Test(arguments: SupervisedLaunch.allCases)
private func supervisedWorkloadEndsWhenItsProofIsLost(launch: SupervisedLaunch) throws {
  let guest = try FakeGuest()
  defer { guest.remove() }
  let state = Mutex((healthy: true, checks: 0, transient: 0))
  let session = try WorkloadSession(
    session: SSHSession(target: guest.target), supervision: .milliseconds(100)
  ) {
    let healthy = state.withLock { value in
      value.checks += 1
      if value.transient > 0 {
        value.transient -= 1
        return false
      }
      return value.healthy
    }
    guard healthy else { throw HostError("test readiness revoked") }
  }
  // A healthy supervised workload runs to completion while being re-proved,
  // and one transient failed proof does not end it.
  Thread.detachNewThread {
    usleep(150_000)
    state.withLock { $0.transient = 1 }
  }
  try launch.launch(guest, session, ["sleep", "0.8"])
  #expect(state.withLock { $0.checks } > 3)
  #expect(state.withLock { $0.transient } == 0)

  let pidFile = guest.root + "/workload.pid"
  Thread.detachNewThread {
    usleep(300_000)
    state.withLock { $0.healthy = false }
  }
  let started = ContinuousClock.now
  let error = try #require(throws: (any Error).self) {
    try launch.launch(guest, session, ["sh", "-c", "echo $$ > '\(pidFile)'; exec sleep 20"])
  }
  #expect(ContinuousClock.now - started < .seconds(10))
  #expect(
    "\(error)".contains("Ended the guest session: its instance readiness proof no longer holds"))
  #expect("\(error)".contains("test readiness revoked"))
  // The guest command itself was killed, not left running.
  let pid = try #require(
    readFile(pidFile).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
  #expect(kill(pid, 0) == -1 && errno == ESRCH)
}

@Test func onlyFilteredWorkloadsAreSupervised() throws {
  let guest = try FakeGuest()
  defer { guest.remove() }
  let identity = WorkloadHandoff.Identity(
    policy: .init(bootID: "boot", policyHash: "policy"), egressKey: "key", brokerKeys: [:])
  #expect(
    SessionSupervisor.interval(for: try workloadRunning(guest, identity: identity))
      == SessionSupervisor.interval)
  #expect(SessionSupervisor.interval(for: try workloadRunning(guest, identity: nil)) == nil)
}

/// `iso run --fanout`'s headless launch: no PTY, output to the sink rather
/// than this terminal, the guest status returned, and readiness rechecked
/// before ssh is spawned.
@Test func capturedLaunchRecordsItsPIDAndCapturesOutputWithoutATerminal() throws {
  let guest = try FakeGuest()
  defer { guest.remove() }
  let argv = guest.root + "/argv"
  try writeFile(
    guest.root + "/bin/ssh",
    "#!/bin/sh\nprintf '%s\\n' \"$@\" > '\(argv)'\nprintf 'out\\n'\nprintf 'err\\n' >&2\nexit 3\n",
    mode: 0o755)
  let healthy = Mutex(true)
  let session = try WorkloadSession(session: SSHSession(target: guest.target), supervision: nil) {
    guard healthy.withLock({ $0 }) else { throw HostError("test readiness revoked") }
  }
  let captured = Mutex<[UInt8]>([])
  let result = try InteractiveSSH.runCaptured(
    guest.client, session, ["claude", "-p", "fix it"], workingDirectory: GuestPath("/workspace"),
    pidFile: "/tmp/iso-fanout-agent.pid", cancelled: { false },
    sink: { _, bytes in captured.withLock { $0 += bytes } })
  #expect(result == .exited(3))
  let output = String(decoding: captured.withLock { $0 }, as: UTF8.self)
  #expect(output.contains("out\n") && output.contains("err\n"))
  let lines = (readFile(argv) ?? "").split(separator: "\n").map(String.init)
  #expect(!lines.contains("-t"))
  #expect(
    lines.last
      == "echo $$ > '/tmp/iso-fanout-agent.pid' && cd '/workspace' && exec 'claude' '-p' 'fix it'"
  )
  try FileManager.default.removeItem(atPath: argv)
  healthy.withLock { $0 = false }
  #expect(throws: HostError("test readiness revoked")) {
    try InteractiveSSH.runCaptured(
      guest.client, session, ["true"], workingDirectory: GuestPath("/workspace"),
      pidFile: "/tmp/p", cancelled: { false }, sink: { _, _ in })
  }
  #expect(!FileManager.default.fileExists(atPath: argv))
}

/// ssh's own failure status is a lost transport, not the agent's exit: it
/// is thrown so the branch is never staged as if the agent had finished.
@Test func aCapturedLaunchWhoseSSHFailsIsNotAnExit() throws {
  let guest = try FakeGuest()
  defer { guest.remove() }
  try writeFile(guest.root + "/bin/ssh", "#!/bin/sh\nexit 255\n", mode: 0o755)
  let session = try WorkloadSession(session: SSHSession(target: guest.target), supervision: nil) {}
  #expect(throws: HostError.self) {
    try InteractiveSSH.runCaptured(
      guest.client, session, ["true"], workingDirectory: GuestPath("/workspace"),
      pidFile: "/tmp/p", cancelled: { false }, sink: { _, _ in })
  }
}
