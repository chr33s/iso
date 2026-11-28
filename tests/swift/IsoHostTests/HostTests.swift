import Foundation
import IsoConfiguration
import IsoCore
import Synchronization
import Testing

@testable import IsoHost

/// A scope that asks for it gives a closed terminal the same cleanup as
/// Ctrl-C. Dispositions are read, not raised: the flag is process-wide and
/// sticky. Other tests install and restore the same handlers, so one clean
/// observation is enough.
@Test func aClosedTerminalIsHandledLikeAnInterrupt() {
  func handler(_ sig: Int32) -> Int {
    var action = sigaction()
    sigaction(sig, nil, &action)
    return unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self)
  }
  var trapped = false
  for _ in 0..<50 where !trapped {
    let scope = Shutdown.install(.closedTerminalToo)
    let (interrupt, hangup) = (handler(SIGINT), handler(SIGHUP))
    scope.restore()
    trapped = hangup == interrupt && hangup != unsafeBitCast(SIG_DFL, to: Int.self)
  }
  #expect(trapped)
}

private func temporaryDirectory() throws -> String {
  let path = FileManager.default.temporaryDirectory.appending(
    path: "iso-host-\(UUID().uuidString)"
  ).path
  try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
  return path
}

private func mode(_ path: String) -> mode_t {
  var status = stat()
  lstat(path, &status)
  return status.st_mode & 0o777
}

private func sh(_ script: String, deadline: Duration = .seconds(5), limit: Int = 1 << 20)
  throws(ProcessRunner.Failure)
  -> ProcessRunner.Output
{
  try ProcessRunner().capture(
    .init(
      executable: "/bin/sh", arguments: ["-c", script], environment: ["PATH": "/usr/bin:/bin"],
      deadline: deadline, outputLimit: limit))
}

// MARK: - ProcessRunner (S-03)

@Test func capturesBothStreamsAndExitStatus() throws {
  let output = try sh("printf out; printf err >&2; exit 3")
  #expect(output.termination == .exited(3))
  #expect(String(decoding: output.stdout, as: UTF8.self) == "out")
  #expect(String(decoding: output.stderr, as: UTF8.self) == "err")
  #expect(try sh("kill -TERM $$").termination == .signaled(SIGTERM))
}

@Test func largeInterleavedOutputDoesNotDeadlock() throws {
  // Each stream exceeds the pipe buffer; draining only one would block.
  let output = try sh(
    "head -c 300000 /dev/zero; head -c 300000 /dev/zero >&2; head -c 300000 /dev/zero")
  #expect(output.stdout.count == 600_000)
  #expect(output.stderr.count == 300_000)
}

@Test func deadlineKillsTheWholeProcessGroup() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(atPath: directory) }
  let marker = directory + "/grandchild-survived"
  let start = ContinuousClock.now
  #expect(throws: ProcessRunner.Failure.timedOut) {
    try sh("(sleep 2; touch \(marker)) & sleep 30", deadline: .milliseconds(300))
  }
  #expect(ContinuousClock.now - start < .seconds(5))
  Thread.sleep(forTimeInterval: 2.5)
  #expect(!FileManager.default.fileExists(atPath: marker))
}

@Test func inputReachesStdinAndIsClosed() throws {
  let big = [UInt8](repeating: UInt8(ascii: "x"), count: 300_000)
  let output = try ProcessRunner().capture(
    .init(
      executable: "/bin/sh", arguments: ["-c", "wc -c; head -c 300000 /dev/zero >&2"],
      environment: ["PATH": "/usr/bin:/bin"], deadline: .seconds(5), input: big))
  #expect(output.termination == .exited(0))
  #expect(
    String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespaces)
      .hasPrefix("300000"))
  let ignored = try ProcessRunner().capture(
    .init(
      executable: "/bin/sh", arguments: ["-c", "exit 4"], environment: [:],
      deadline: .seconds(5), input: big))
  #expect(ignored.termination == .exited(4))
}

@Test func attachedModeFeedsInputAndReportsStatus() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(atPath: directory) }
  let file = directory + "/got"
  let termination = try ProcessRunner().attached(
    .init(
      executable: "/bin/sh", arguments: ["-c", "cat > '\(file)'; exit 5"],
      environment: ["PATH": "/usr/bin:/bin"], deadline: .seconds(5), input: Array("token".utf8)),
    inheritStdin: false)
  #expect(termination == .exited(5))
  #expect(termination.description == "exit status: 5")
  #expect(ProcessRunner.Termination.signaled(9).description == "signal: 9 (SIGKILL)")
  #expect(try String(contentsOfFile: file, encoding: .utf8) == "token")
}

@Test func attachedModeKillsAChildAtItsDeadline() throws {
  let request = ProcessRunner.Request(
    executable: "/bin/sleep", arguments: ["30"], environment: [:], deadline: .milliseconds(200))
  let start = ContinuousClock.now
  #expect(throws: ProcessRunner.Failure.timedOut) {
    try ProcessRunner().attached(request, inheritStdin: false)
  }
  #expect(ContinuousClock.now - start < .seconds(10))
}

/// Every mode enforces the request's own deadline: a caller that sets one
/// is never silently unbounded (`unbounded` is the explicit opt-out).
@Test func everyModeHonoursTheRequestDeadline() throws {
  let sleeper = ProcessRunner.Request(
    executable: "/bin/sleep", arguments: ["30"], environment: [:], deadline: .milliseconds(200))
  let start = ContinuousClock.now
  #expect(throws: ProcessRunner.Failure.timedOut) {
    try ProcessRunner().attached(sleeper, inheritStdin: false)
  }
  var input: [Int32] = [-1, -1]
  #expect(pipe(&input) == 0)
  defer { close(input[1]) }
  #expect(throws: ProcessRunner.Failure.timedOut) {
    try ProcessRunner().relayed(sleeper, preamble: Array("x\n".utf8), input: input[0])
  }
  let consumer = ProcessRunner.Request(
    executable: "/bin/cat", arguments: [], environment: [:], deadline: .unbounded)
  #expect(throws: ProcessRunner.Failure.timedOut) {
    try ProcessRunner().pipeline(sleeper, consumer)
  }
  #expect(throws: ProcessRunner.Failure.timedOut) {
    try ProcessRunner().stream(sleeper) { (_, _) throws(ProcessRunner.Failure) in }
  }
  #expect(ContinuousClock.now - start < .seconds(10))
  // A connection-lifetime child cannot enforce one, so it refuses it.
  #expect(throws: ProcessRunner.Failure.spawn(errno: EINVAL)) {
    try ProcessRunner().piped(sleeper)
  }
  let unbounded = try ProcessRunner().attached(
    .init(
      executable: "/bin/sh", arguments: ["-c", "exit 3"], environment: [:], deadline: .unbounded),
    inheritStdin: false)
  #expect(unbounded == .exited(3))
}

/// Attached children share iso's process group, so a signal sent to iso's pid
/// alone never reaches them: they are registered and forwarded to by pid.
@Test func attachedChildrenAreRegisteredAndReceiveForwardedSignals() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(atPath: directory) }
  let marker = directory + "/pid"
  let result = Mutex<Result<ProcessRunner.Termination, ProcessRunner.Failure>?>(nil)
  let thread = Thread {
    let outcome = Result { () throws(ProcessRunner.Failure) in
      try ProcessRunner().attached(
        .init(
          executable: "/bin/sh", arguments: ["-c", "echo $$ > '\(marker)'; exec sleep 30"],
          environment: ["PATH": "/usr/bin:/bin"], deadline: .seconds(20)),
        inheritStdin: false)
    }
    result.withLock { $0 = outcome }
  }
  thread.start()
  var pid: pid_t?
  let waitStart = ContinuousClock.now
  while pid == nil, ContinuousClock.now - waitStart < .seconds(5) {
    pid = (try? String(contentsOfFile: marker, encoding: .utf8)).flatMap {
      pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    if pid == nil { usleep(10_000) }
  }
  let child = try #require(pid)
  #expect(ChildGroups.live(.attached).contains(child))
  #expect(!ChildGroups.live(.group).contains(child))
  // What the termination handler does, with tables holding only this child
  // so no other test's children are signalled.
  let groups = ChildGroups.Table.allocate()
  let attached = ChildGroups.Table.allocate()
  attached.slots[0] = child
  ChildGroups.forward(SIGTERM, groups: groups, attached: attached)
  let deadline = ContinuousClock.now + .seconds(10)
  while result.withLock({ $0 }) == nil, ContinuousClock.now < deadline { usleep(10_000) }
  #expect(try result.withLock({ $0 })?.get() == .signaled(SIGTERM))
  #expect(!ChildGroups.live(.attached).contains(child))
}

/// The in-process kernel read is what `ps -ww -o command=` printed, so tunnel
/// and lease identity checks keep their meaning without spawning `ps`.
@Test func kernelCommandLinesMatchPSWithoutSpawningIt() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(atPath: directory) }
  let argv = ["/bin/sleep", "29.5"]
  let child = try ProcessRunner().piped(
    .init(
      executable: argv[0], arguments: Array(argv.dropFirst()), environment: [:],
      deadline: .unbounded))
  defer { child.terminate() }
  #expect(ProcessIdentity.arguments(child.pid) == argv)
  let ps = try sh("/bin/ps -ww -o command= -p \(child.pid)")
  let printed = String(decoding: ps.stdout, as: UTF8.self).trimmingUnicodeWhitespace()
  #expect(ProxyLauncher.commandLine(child.pid) == printed)
  #expect(ProxyLauncher.commandLine(child.pid) == "/bin/sleep 29.5")
  child.terminate()
  #expect(ProcessIdentity.arguments(child.pid) == nil)
  #expect(ProxyLauncher.commandLine(-1) == nil)
}

/// State inside a directory another process may remove is never written by
/// recreating that directory.
@Test func aMustExistWriteNeverRecreatesItsDirectory() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(atPath: directory) }
  let gone = directory + "/instance"
  #expect(throws: HostError.self) {
    try AtomicFile.write(
      Array("a".utf8), to: gone + "/state.json", mode: .atMost(0o600), parents: .mustExist)
  }
  #expect(throws: HostError.self) {
    try StateStore.writeInstanceFile(["a": 1], to: gone + "/state.json")
  }
  #expect(!FileManager.default.fileExists(atPath: gone))
  try FileManager.default.createDirectory(atPath: gone, withIntermediateDirectories: false)
  try StateStore.writeInstanceFile(["a": 1], to: gone + "/state.json")
  #expect(FileManager.default.fileExists(atPath: gone + "/state.json"))
}

@Test func remoteCommandEscapesArgumentsOnce() throws {
  let command = RemoteCommand().literal("tar xf - -C ").arg("/a b/it's").literal("/.git")
  #expect(command.rendered == "tar xf - -C '/a b/it'\\''s'/.git")
  #expect(InteractiveSSH.render([]) == "cd /workspace && exec $SHELL -l")
  #expect(InteractiveSSH.render(["echo", "$HOME"]) == "cd /workspace && 'echo' '$HOME'")
  #expect(InteractiveSSH.guestTerm(["TERM": "xterm-ghostty"]) == "xterm-256color")
  var env = EnvForward()
  env.set("OPENAI_API_KEY", Secret("sk-secret"))
  #expect(!env.description.contains("sk-secret"))
  #expect(try env.prepare("true", terminal: .requested).options == ["-o", "SendEnv=ISO_SSH_ENV_0"])
}

@Test func ownGroupChildrenAreRegisteredWhileTheyRun() throws {
  var seen: [pid_t] = []
  _ = try ProcessRunner().stream(
    .init(
      executable: "/bin/sh", arguments: ["-c", "echo $$"], environment: [:],
      deadline: .seconds(5))
  ) { _, bytes in
    if let pid = pid_t(
      String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    {
      seen.append(pid)
      #expect(ChildGroups.live.contains(pid))
    }
  }
  #expect(seen.count == 1)
  #expect(!ChildGroups.live.contains(seen[0]))
}

@Test func outputBeyondTheLimitFails() {
  #expect(throws: ProcessRunner.Failure.outputLimitExceeded) {
    try sh("head -c 5000 /dev/zero", limit: 4096)
  }
}

@Test func drainPolicyKeepsTheChildRunningAndFlagsTruncation() throws {
  let output = try ProcessRunner().capture(
    .init(
      executable: "/bin/sh", arguments: ["-c", "head -c 100000 /dev/zero; exit 7"],
      environment: [:], deadline: .seconds(5), outputLimit: 1000, overflow: .drain))
  #expect(output.termination == .exited(7))
  #expect(output.stdout.count == 1000)
  #expect(output.truncated)
}

@Test func childSeesOnlyTheExplicitEnvironmentAndNoExtraDescriptors() throws {
  // The test process always has an environment of its own (HOME, PATH, ...);
  // none of it may reach the child. Changing it here would race with the
  // parallel tests that spawn children.
  #expect(!ProcessInfo.processInfo.environment.isEmpty)
  let env = try ProcessRunner().capture(
    .init(
      executable: "/usr/bin/env", arguments: [], environment: ["ISO_ONLY": "1"],
      deadline: .seconds(5)))
  #expect(String(decoding: env.stdout, as: UTF8.self) == "ISO_ONLY=1\n")
  let held = (0..<4).map { _ in open("/dev/null", O_RDONLY) }
  defer { for fd in held { close(fd) } }
  let paths = held.map { "/dev/fd/\($0)" }.joined(separator: " ")
  let output = try sh("/bin/ls -d \(paths) 2>/dev/null")
  #expect(output.stdout.isEmpty)
  #expect(try sh("cat").stdout.isEmpty)
}

@Test func spawnFailureIsReported() {
  #expect(throws: ProcessRunner.Failure.self) {
    try ProcessRunner().capture(
      .init(executable: "/nonexistent/bin", arguments: [], environment: [:], deadline: .seconds(1)))
  }
}

@Test func noDescriptorsLeakAcrossRuns() throws {
  func openDescriptors() -> Int {
    (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
  }
  // Other tests run in parallel and briefly hold descriptors of their own,
  // so the count is noisy; a per-run leak of even one pipe end would add
  // 200+ across these runs. Settled readings (the lowest of a few) keep
  // the parallel noise well under the threshold.
  func settled() -> Int {
    (0..<5).map { _ in
      usleep(20_000)
      return openDescriptors()
    }.min() ?? 0
  }
  let before = settled()
  for _ in 0..<200 { _ = try sh("true") }
  for _ in 0..<5 { _ = try? sh("sleep 5", deadline: .milliseconds(20)) }
  #expect(settled() - before < 100)
}

// MARK: - Credential resolution

@Test func resolvesCommandReferencesJustInTime() throws {
  let resolver = CredentialResolver(environment: ["PATH": "/usr/bin:/bin"])
  #expect(try resolver.resolve(Secret("literal")).expose() == "literal")
  #expect(
    try resolver.resolve(Secret("cmd: printf '  synthetic-token \\n'")).expose()
      == "synthetic-token")
  #expect(throws: HostError("Empty command after 'cmd:' prefix")) {
    try resolver.resolve(Secret("cmd:   "))
  }
  #expect(throws: HostError.self) { try resolver.resolve(Secret("cmd:true")) }
  do {
    _ = try resolver.resolve(Secret("cmd:printf 'SYN''THETIC-OUT'; echo oops >&2; exit 4"))
    Issue.record("expected failure")
  } catch {
    #expect(error.message.contains("exit 4"))
    #expect(error.message.contains("oops"))
    #expect(!error.message.contains("SYNTHETIC-OUT"))
  }
  let reference = CredentialReference("cmd:printf ref-token")!
  #expect(try resolver.resolve(reference).expose() == "ref-token")
}

// MARK: - Atomic files and locks (S-04)

@Test func atomicWriteNeverWidensAnExistingMode() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(atPath: directory) }
  let path = directory + "/config.jsonc"
  try AtomicFile.write(Array("a".utf8), to: path, mode: .atMost(0o644))
  #expect(mode(path) == 0o644)
  chmod(path, 0o600)
  try AtomicFile.write(Array("b".utf8), to: path, mode: .atMost(0o644))
  #expect(mode(path) == 0o600)
  #expect(try String(contentsOfFile: path, encoding: .utf8) == "b")
  try AtomicFile.write(Array("c".utf8), to: path, mode: .preserveExisting(default: 0o644))
  #expect(mode(path) == 0o600)
  let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory).filter {
    $0.hasSuffix(".tmp")
  }
  #expect(leftovers.isEmpty)
}

@Test func missingParentDirectoriesAreCreatedOwnerOnly() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(atPath: directory) }
  chmod(directory, 0o755)
  try AtomicFile.write(Array("a".utf8), to: directory + "/a/b/state.json", mode: .atMost(0o600))
  _ = try FileLock(path: directory + "/c/.lock")
  try StateStore.ensurePrivateDirectory(directory + "/d/e")
  for created in ["/a", "/a/b", "/c", "/d", "/d/e"] { #expect(mode(directory + created) == 0o700) }
  // An existing directory keeps its mode.
  #expect(mode(directory) == 0o755)
}

@Test func atomicWriteTakesTheModeOfASymlinkTarget() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(atPath: directory) }
  let target = directory + "/dotfiles-config"
  try Data("old".utf8).write(to: URL(fileURLWithPath: target))
  chmod(target, 0o600)
  for policy: AtomicFile.ModePolicy in [.atMost(0o644), .preserveExisting(default: 0o644)] {
    let link = directory + "/link-\(UUID().uuidString)"
    try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
    try AtomicFile.write(Array("new".utf8), to: link, mode: policy)
    // Replaced by a regular file (as Rust does) that keeps the target's mode.
    #expect(mode(link) == 0o600)
  }
}

@Test func failedAtomicWriteLeavesThePreviousFile() throws {
  let directory = try temporaryDirectory()
  defer {
    chmod(directory, 0o755)
    try? FileManager.default.removeItem(atPath: directory)
  }
  let path = directory + "/config.jsonc"
  try AtomicFile.write(Array("original".utf8), to: path, mode: .atMost(0o644))
  chmod(directory, 0o555)
  if getuid() != 0 {
    #expect(throws: HostError.self) {
      try AtomicFile.write(Array("new".utf8), to: path, mode: .atMost(0o644))
    }
  }
  chmod(directory, 0o755)
  #expect(try String(contentsOfFile: path, encoding: .utf8) == "original")
}

@Test func exclusiveCreateRefusesExistingEntriesAndSymlinks() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(atPath: directory) }
  let path = directory + "/new.jsonc"
  try AtomicFile.createExclusive(Array("x".utf8), at: path, mode: 0o600)
  #expect(mode(path) == 0o600)
  #expect(throws: HostError.self) {
    try AtomicFile.createExclusive(Array("y".utf8), at: path, mode: 0o600)
  }
  let link = directory + "/link.jsonc"
  symlink(directory + "/target-does-not-exist", link)
  #expect(throws: HostError.self) {
    try AtomicFile.createExclusive(Array("y".utf8), at: link, mode: 0o600)
  }
  #expect(!FileManager.default.fileExists(atPath: directory + "/target-does-not-exist"))
  #expect(try String(contentsOfFile: path, encoding: .utf8) == "x")
}

@Test func siblingLockUsesTheRustPathAndExcludesOtherHolders() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(atPath: directory) }
  let target = directory + "/config.jsonc"
  let lock = try FileLock.sibling(of: target)
  #expect(FileManager.default.fileExists(atPath: directory + "/.config.jsonc.lock"))
  let probe = try sh(
    "/usr/bin/python3 -c 'import fcntl,sys; f=open(sys.argv[1]); fcntl.flock(f, fcntl.LOCK_EX|fcntl.LOCK_NB)' \(directory)/.config.jsonc.lock"
  )
  #expect(probe.termination != .exited(0))
  lock.release()
  let after = try sh(
    "/usr/bin/python3 -c 'import fcntl,sys; f=open(sys.argv[1]); fcntl.flock(f, fcntl.LOCK_EX|fcntl.LOCK_NB)' \(directory)/.config.jsonc.lock"
  )
  #expect(after.termination == .exited(0))
}

// MARK: - Config store

@Test func templateCreationIsIdempotentAndNonDestructive() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(atPath: directory) }
  let path = directory + "/nested/config.jsonc"
  #expect(try ConfigStore.createTemplate(at: path, format: .jsonc))
  #expect(try String(contentsOfFile: path, encoding: .utf8) == ConfigTemplate.jsonc)
  // It may come to hold a literal `api_key`: owner-only, in an owner-only directory.
  #expect(mode(path) == 0o600)
  #expect(mode(directory + "/nested") == 0o700)
  try Data("{\"ssh_port\": 2}".utf8).write(to: URL(fileURLWithPath: path))
  #expect(try ConfigStore.createTemplate(at: path, format: .jsonc) == false)
  #expect(try String(contentsOfFile: path, encoding: .utf8) == "{\"ssh_port\": 2}")
}

@Test func strictJSONTemplateIsValidJSON() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(atPath: directory) }
  let path = directory + "/config.json"
  #expect(try ConfigStore.createTemplate(at: path, format: .json))
  let config = try ConfigLoader.load(.file(path: path, format: .json), environment: .empty)
  #expect(config.sshPort == 22)
}

@Test func concurrentProxyEditsAreAllRetained() async throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(atPath: directory) }
  let path = directory + "/config.jsonc"
  try Data("{\"ssh_port\": 2222} // keep".utf8).write(to: URL(fileURLWithPath: path))
  // An explicit, non-default mode: edits narrow it to owner-only, never widen it.
  #expect(chmod(path, 0o640) == 0)
  let environment = ConfigEnvironment(home: directory, variables: [:])
  try await withThrowingTaskGroup(of: Void.self) { group in
    for (index, provider) in [ProxyProvider.anthropic, .openai, .anthropic, .openai].enumerated() {
      group.addTask {
        try ConfigStore.upsertProxy(
          at: path, format: .jsonc, provider: provider,
          credential: CredentialReference("cmd:echo \(index)")!,
          auth: .bearer, environment: environment)
      }
    }
    try await group.waitForAll()
  }
  let config = try ConfigLoader.load(.file(path: path, format: .jsonc), environment: environment)
  #expect(config.sshPort == 2222)
  #expect(config.proxy.anthropic != nil)
  #expect(config.proxy.openai != nil)
  #expect(mode(path) == 0o600)
}

@Test func failedEditLeavesTheFileUntouched() throws {
  let directory = try temporaryDirectory()
  defer { try? FileManager.default.removeItem(atPath: directory) }
  let path = directory + "/config.jsonc"
  let original = "{\"proxy\": {\"openai\": \"not an object\"}}"
  try Data(original.utf8).write(to: URL(fileURLWithPath: path))
  #expect(throws: ConfigError.self) {
    try ConfigStore.upsertProxy(
      at: path, format: .jsonc, provider: .openai, credential: CredentialReference("cmd:x")!,
      auth: .bearer,
      environment: .empty)
  }
  #expect(try String(contentsOfFile: path, encoding: .utf8) == original)
}
