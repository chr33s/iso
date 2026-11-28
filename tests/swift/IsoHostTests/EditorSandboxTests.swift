import Foundation
import IsoConfiguration
import IsoCore
import Synchronization
import Testing

@testable import IsoHost

private let canary = "iso-editor-canary-must-not-leak"
private let callerSecrets = [
  "OPENAI_API_KEY": canary, "AWS_SECRET_ACCESS_KEY": canary, "SSH_AUTH_SOCK": "/tmp/agent.sock",
  "DYLD_INSERT_LIBRARIES": "/tmp/x.dylib", "NODE_OPTIONS": "--require /tmp/x.js",
  "VSCODE_IPC_HOOK_CLI": "/tmp/x.sock", "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8",
]

// MARK: - Launcher

@Test func unsafeLaunchersInheritNoCallerSecrets() throws {
  let guest = try FakeGuest()
  defer { guest.remove() }
  let dump = guest.root + "/env.dump"
  try writeFile(guest.root + "/editors/code", "#!/bin/sh\n/usr/bin/env > '\(dump)'\n", mode: 0o755)
  let running = try workloadRunning(guest, identity: nil)
  var environment = callerSecrets
  environment["PATH"] = guest.root + "/editors"
  try EditorLauncher(
    environment: environment, diagnostics: guest.sink.diagnostics,
    security: EditorConfig(security: .unsafe, allow: [])
  ).launch(
    running, SSHConnectionTarget(running, guestPath: guestWorkspace, egress: .open),
    choice: .only(VSCodeEditorProvider()), revalidate: {})
  let seen = try #require(readFile(dump))
  #expect(!seen.contains(canary))
  for name in ["SSH_AUTH_SOCK", "DYLD_INSERT_LIBRARIES", "NODE_OPTIONS", "VSCODE_IPC_HOOK_CLI"] {
    #expect(!seen.contains(name + "="))
  }
  #expect(seen.contains("LANG=en_US.UTF-8"))
  #expect(guest.sink.text.contains("Editor security is 'unsafe'"))
}

@Test func aSandboxedLaunchNeverFallsBackToTheEditorCLI() throws {
  let guest = try FakeGuest()
  defer { guest.remove() }
  let log = guest.root + "/cli.log"
  try writeFile(guest.root + "/editors/zed", "#!/bin/sh\necho ran > '\(log)'\n", mode: 0o755)
  let running = try workloadRunning(guest, identity: nil)
  var launcher = EditorLauncher(
    environment: ["PATH": guest.root + "/editors"], diagnostics: guest.sink.diagnostics,
    home: guest.root + "/hosthome")
  launcher.locateApp = { _, _ in nil }
  let target = SSHConnectionTarget(running, guestPath: guestWorkspace, egress: .open)
  let missing = try #require(throws: HostFailure.self) {
    try launcher.launch(running, target, choice: .only(ZedEditorProvider()), revalidate: {})
  }
  #expect(missing.reason == .editorNotFound([.zed]))
  #expect("\(missing)".contains("/Applications/Zed.app"))

  launcher.locateApp = { provider, _ in
    throw HostError("\(provider.displayName) failed verification")
  }
  #expect(throws: HostError("Visual Studio Code failed verification")) {
    try launcher.launch(
      running, target, choice: .firstAvailable(EditorProviderID.allCases.map(\.provider)),
      revalidate: {})
  }
  #expect(readFile(log) == nil)
}

@Test func aSandboxedLaunchRefusesALateHandoffFailureBeforeAnySetup() throws {
  let guest = try FakeGuest()
  defer { guest.remove() }
  let base = try workloadRunning(guest, identity: nil)
  let running = AppleBackend.Running(
    instance: base.instance, sidecar: base.sidecar, ready: base.ready,
    target: base.target.validating { throw HostError("readiness revoked") }, handoffIdentity: nil)
  var launcher = EditorLauncher(environment: guest.environment, diagnostics: guest.sink.diagnostics)
  launcher.locateApp = { _, _ in
    TrustedEditorApp(bundle: "/Applications/Zed.app", executable: "/nonexistent", version: "1")
  }
  #expect(throws: GuestHandoffFailure.self) {
    try launcher.launch(
      running, SSHConnectionTarget(running, guestPath: guestWorkspace, egress: .open),
      choice: .only(ZedEditorProvider()), revalidate: {})
  }
  #expect(guest.log("commands.log").isEmpty)
}

// MARK: - Trusted application

private func fakeBundle(_ root: String, version: String = "1.2.3") throws -> String {
  let bundle = root + "/Zed.app"
  try writeFile(bundle + "/Contents/MacOS/zed", "#!/bin/sh\n", mode: 0o755)
  try writeFile(
    bundle + "/Contents/Info.plist",
    """
    <?xml version="1.0" encoding="UTF-8"?>
    <plist version="1.0"><dict>
    <key>CFBundleShortVersionString</key><string>\(version)</string>
    </dict></plist>
    """)
  return bundle
}

@Test func editorAppsComeOnlyFromVerifiedBundles() throws {
  let root = try scratchDirectory("app")
  defer { try? FileManager.default.removeItem(atPath: root) }
  let identity = ZedEditorProvider().bundleIdentity
  #expect(
    TrustedEditorApp.candidates(identity, home: "/Users/me") == [
      "/Applications/Zed.app", "/Users/me/Applications/Zed.app",
    ])
  #expect(try TrustedEditorApp.locate(identity, candidates: [root + "/none.app"]) == nil)

  let bundle = try fakeBundle(root + "/first")
  let second = try fakeBundle(root + "/second")
  let app = try TrustedEditorApp.locate(identity, candidates: [bundle, second]) { _, _ in }
  #expect(
    app
      == TrustedEditorApp(
        bundle: bundle, executable: bundle + "/Contents/MacOS/zed", version: "1.2.3"))

  let checked = Mutex<[String]>([])
  #expect(throws: HostError("bad signature")) {
    _ = try TrustedEditorApp.locate(identity, candidates: [bundle, second]) { path, _ in
      checked.withLock { $0.append(path) }
      throw HostError("bad signature")
    }
  }
  #expect(checked.withLock { $0 } == [bundle])

  #expect(throws: HostError.self) { try CodeSignature.verify(bundle, identity) }
  #expect(identity.requirement.contains("certificate leaf[subject.OU] = \"MQ55VZLNZQ\""))

  chmod(bundle + "/Contents/MacOS/zed", 0o775)
  #expect(throws: HostError.self) {
    _ = try TrustedEditorApp.locate(identity, candidates: [bundle]) { _, _ in }
  }
  chmod(bundle + "/Contents/MacOS/zed", 0o755)
  chmod(bundle, 0o777)
  #expect(throws: HostError.self) {
    _ = try TrustedEditorApp.locate(identity, candidates: [bundle]) { _, _ in }
  }
  // Sticky passes the ancestor rule, but the bundle itself is still refused.
  chmod(bundle, 0o1777)
  #expect(throws: HostError.self) {
    _ = try TrustedEditorApp.locate(identity, candidates: [bundle]) { _, _ in }
  }
  chmod(bundle, 0o755)
  // A `staff` group-writable ancestor lets any local user swap the bundle.
  let parent = root + "/first"
  #expect(chown(parent, getuid(), 20) == 0)
  chmod(parent, 0o775)
  #expect(throws: HostError.self) {
    _ = try TrustedEditorApp.locate(identity, candidates: [bundle]) { _, _ in }
  }
  chmod(parent, 0o755)
  _ = try TrustedEditorApp.locate(identity, candidates: [bundle]) { _, _ in }
}

// MARK: - Enclave

@Test func enclavesArePrivateShortLivedAndCarryNoCallerEnvironment() throws {
  let parent = try scratchDirectory("enc")
  defer { try? FileManager.default.removeItem(atPath: parent) }
  let enclave = try EditorEnclave.create(in: parent)
  for path in [enclave.root, enclave.home, enclave.temporary, enclave.data, enclave.ssh] {
    var status = stat()
    #expect(lstat(path, &status) == 0 && status.st_mode & 0o777 == 0o700)
  }
  let config = try enclave.sshConfigText(
    tunnelPort: 41234, user: .default, hostKeyAlias: "iso-0a1b.iso")
  for line in [
    "Host \(enclave.alias)", "HostName 127.0.0.1", "Port 41234", "IdentityFile \(enclave.identity)",
    "IdentitiesOnly yes", "IdentityAgent none", "ForwardAgent no", "StrictHostKeyChecking yes",
    "UserKnownHostsFile \(enclave.knownHosts)", "GlobalKnownHostsFile /dev/null",
    "HostKeyAlias iso-0a1b.iso", "BatchMode yes",
  ] {
    #expect(config.contains("    \(line)\n") || config.hasPrefix(line))
  }
  #expect(
    EditorEnclave.authorizedKey("ssh-ed25519 AAAA c", options: ["port-forwarding"])
      == "restrict,from=\"127.0.0.1,::1\",port-forwarding ssh-ed25519 AAAA c")

  var caller = callerSecrets
  caller["LC_CTYPE"] = "bad\u{1b}]value"
  let environment = enclave.environment(caller: caller)
  #expect(Set(environment.keys) == ["HOME", "TMPDIR", "PATH", "USER", "LOGNAME", "LANG", "LC_ALL"])
  #expect(environment["HOME"] == enclave.home && environment["TMPDIR"] == enclave.temporary + "/")
  #expect(environment["PATH"] == "/usr/bin:/bin:/usr/sbin:/sbin")

  let key = try enclave.generateIdentity()
  #expect(key.hasPrefix("ssh-ed25519 ") && key.hasSuffix(" " + enclave.keyComment))
  enclave.remove()
  #expect(!FileManager.default.fileExists(atPath: enclave.root))

  // Unix socket paths inside the enclave must fit in sockaddr_un.
  let long = parent + "/" + String(repeating: "x", count: 60)
  try FileManager.default.createDirectory(atPath: long, withIntermediateDirectories: true)
  #expect(throws: HostError.self) { _ = try EditorEnclave.create(in: long) }
}

@Test func staleEnclavesAreRemovedOnlyWhenTheirOwnerIsGone() throws {
  let parent = try scratchDirectory("stale")
  defer { try? FileManager.default.removeItem(atPath: parent) }
  let live = try EditorEnclave.create(in: parent)
  let dead = try EditorEnclave.create(in: parent)
  // A live pid that started at another time is a reused pid, not the owner.
  try writeFile(dead.ownerRecord, "\(getpid()) 1 0\n")
  EditorEnclave.removeStale(in: parent)
  #expect(FileManager.default.fileExists(atPath: live.root))
  #expect(FileManager.default.fileExists(atPath: live.ownerRecord))
  #expect(!FileManager.default.fileExists(atPath: dead.root))
  #expect(!FileManager.default.fileExists(atPath: dead.ownerRecord))
  live.remove()
  #expect(try FileManager.default.contentsOfDirectory(atPath: parent).isEmpty)
}

/// The confined editor writes everything inside its enclave, so nothing
/// there may keep the sweep away; and the record is read without following a
/// link or blocking on a FIFO.
@Test func theEditorCannotMarkItsOwnEnclaveAsOwned() throws {
  let parent = try scratchDirectory("owner")
  defer { try? FileManager.default.removeItem(atPath: parent) }
  let claimed = try EditorEnclave.create(in: parent)
  #expect(claimed.ownerRecord == parent + "/owner-" + claimed.id)
  #expect(!claimed.ownerRecord.hasPrefix(claimed.root + "/"))
  #expect(EditorEnclave.recordedOwner(claimed.ownerRecord) == EditorEnclave.Owner.of(getpid()))
  #expect(EditorEnclave.recordedOwner(claimed.ownerRecord)?.isRunning == true)
  let mine = try #require(EditorEnclave.Owner.of(getpid())).record
  try writeFile(claimed.ownerRecord, "999999 1 0\n")
  try writeFile(claimed.root + "/owner", mine)
  EditorEnclave.removeStale(in: parent)
  #expect(!FileManager.default.fileExists(atPath: claimed.root))

  let linked = try EditorEnclave.create(in: parent)
  // A record that would count if the link were followed.
  try writeFile(parent + "/live", mine)
  #expect(EditorEnclave.recordedOwner(parent + "/live")?.isRunning == true)
  unlink(linked.ownerRecord)
  try FileManager.default.createSymbolicLink(
    atPath: linked.ownerRecord, withDestinationPath: parent + "/live")
  #expect(EditorEnclave.recordedOwner(linked.ownerRecord) == nil)
  let piped = try EditorEnclave.create(in: parent)
  unlink(piped.ownerRecord)
  #expect(mkfifo(piped.ownerRecord, 0o600) == 0)
  #expect(EditorEnclave.recordedOwner(piped.ownerRecord) == nil)
  try writeFile(parent + "/long", String(repeating: "1", count: 64))
  #expect(EditorEnclave.recordedOwner(parent + "/long") == nil)
  EditorEnclave.removeStale(in: parent)
  #expect(!FileManager.default.fileExists(atPath: linked.root))
  #expect(!FileManager.default.fileExists(atPath: piped.root))

  // The editor can remove or replace its own root; the record still names
  // the session, so it is swept whatever is there.
  let replaced = try EditorEnclave.create(in: parent)
  try FileManager.default.removeItem(atPath: replaced.root)
  try writeFile(replaced.root, "not a directory")
  let removed = try EditorEnclave.create(in: parent)
  try FileManager.default.removeItem(atPath: removed.root)
  for record in [replaced.ownerRecord, removed.ownerRecord] {
    try writeFile(record, "999999 1 0\n")
  }
  EditorEnclave.removeStale(in: parent)
  #expect(!FileManager.default.fileExists(atPath: replaced.root))
  #expect(!FileManager.default.fileExists(atPath: replaced.ownerRecord))
  #expect(!FileManager.default.fileExists(atPath: removed.ownerRecord))
}

@Test func theSessionsDirectoryMustBePrivateToThisUser() throws {
  let base = try scratchDirectory("sessions")
  defer { try? FileManager.default.removeItem(atPath: base) }
  let path = try EditorEnclave.sessionsDirectory(base: base)
  #expect(path == base + "/iso-editor-\(getuid())")
  chmod(path, 0o755)
  #expect(throws: HostError.self) { _ = try EditorEnclave.sessionsDirectory(base: base) }
  try FileManager.default.removeItem(atPath: path)
  try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: base)
  #expect(throws: HostError.self) { _ = try EditorEnclave.sessionsDirectory(base: base) }
}

// MARK: - Seatbelt profile

private func policy(
  forward: UInt16? = nil, terminal: Bool = false, capabilities: [EditorHostCapability] = []
) -> EditorSandboxPolicy {
  EditorSandboxPolicy(
    tunnelPort: 41000, forwardPort: forward, terminal: terminal, machServicePrefix: "dev.zed.Zed.",
    capabilities: capabilities)
}

@Test func theEditorProfileIsDenyByDefaultAndWidensOnlyOnRequest() {
  let profile = policy().profile
  let lines = profile.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
  #expect(lines.contains("(deny default)"))
  for blanket in [
    "(allow default)", "(allow file-read*)", "(allow file*)", "(allow mach-lookup)",
    "(allow network-outbound)", "(allow process-exec*)", "(allow mach-register)",
  ] {
    #expect(!lines.contains(blanket))
  }
  for service in [
    "com.apple.pasteboard.1", "com.apple.lsd.mapdb", "com.apple.lsd.modifydb",
    "com.apple.coreservices.appleevents", "com.apple.SecurityServer", "com.apple.securityd.xpc",
    "com.apple.tccd", "com.apple.trustd.agent", "com.apple.mDNSResponder", "*:443", "/bin/sh",
    "/private/var/run/mDNSResponder", "pseudo-tty", "/usr/bin/sftp", "/usr/bin/scp",
  ] {
    #expect(!profile.contains(service))
  }
  #expect(profile.contains(#"(remote ip "localhost:41000")"#))
  #expect(!profile.contains("localhost:*"))

  #expect(policy(capabilities: [.clipboard]).profile.contains("com.apple.pasteboard.1"))
  let internet = policy(capabilities: [.internet]).profile
  #expect(
    internet.contains(#"(remote tcp "*:443")"#) && internet.contains("com.apple.trustd.agent"))
  #expect(!internet.contains("pasteboard"))
  let transfer = EditorSandboxPolicy(
    tunnelPort: 41000, forwardPort: nil, terminal: false, machServicePrefix: "dev.zed.Zed.",
    capabilities: [], fileTransfer: true
  ).profile
  #expect(
    transfer.contains(
      #"(allow process-exec* file-read* (literal "/usr/bin/sftp") (literal "/usr/bin/scp"))"#))
  #expect(!transfer.contains("/bin/sh") && !transfer.contains("*:443"))
  let terminal = policy(forward: 41001, terminal: true).profile
  #expect(terminal.contains(#"(literal "/bin/sh")"#))
  #expect(terminal.contains(#"(extension "com.apple.sandbox.pty")"#))
  #expect(
    terminal.contains(#"(allow network-bind network-inbound (local ip "localhost:41001"))"#))
  #expect(terminal.contains(#"(allow network-outbound (remote ip "localhost:41001"))"#))
  #expect(!terminal.contains("network-outbound (local ip"))
  #expect(
    EditorSandboxPolicy.parameters(app: "/A.app", session: "/s", prefix: "p.")
      == ["-D", "APP=/A.app", "-D", "SESSION=/s", "-D", "MACH_PREFIX=p."])
}

/// Real kernel enforcement, with `/bin` standing in for the editor bundle.
@Test func seatbeltConfinesTheEditorToItsSessionAndTunnel() throws {
  let root = try scratchDirectory("seat")
  defer { try? FileManager.default.removeItem(atPath: root) }
  let enclave = try EditorEnclave.create(in: root)
  try writeFile(enclave.root + "/inside", "inside\n")
  try writeFile(root + "/outside", canary)
  let tunnel = try Listener()
  let other = try Listener()
  let profile = EditorSandboxPolicy(
    tunnelPort: tunnel.port, forwardPort: nil, terminal: false, machServicePrefix: "x.",
    capabilities: []
  ).profile
  func confined(_ arguments: [String]) throws -> ProcessRunner.Output {
    try ProcessRunner().capture(
      .init(
        executable: "/usr/bin/sandbox-exec",
        arguments: ["-p", profile]
          + EditorSandboxPolicy.parameters(app: "/bin", session: enclave.root, prefix: "x.")
          + arguments,
        environment: ["PATH": "/bin"], workingDirectory: enclave.root, deadline: .seconds(30)))
  }
  let inside = try confined(["/bin/cat", enclave.root + "/inside"])
  #expect(inside.termination == .exited(0) && inside.stdout == Array("inside\n".utf8))
  let outside = try confined(["/bin/cat", root + "/outside"])
  #expect(outside.termination != .exited(0) && !outside.stdout.contains(Array(canary.utf8)))
  #expect(
    try confined(["/bin/cp", enclave.root + "/inside", root + "/copied"]).termination != .exited(0))
  #expect(!FileManager.default.fileExists(atPath: root + "/copied"))
  #expect(try confined(["/bin/sh", "-c", "/usr/bin/true"]).termination != .exited(0))
  func reaches(_ port: UInt16) throws -> Bool {
    try confined(["/bin/bash", "-c", "exec 3<>/dev/tcp/127.0.0.1/\(port)"]).termination
      == .exited(0)
  }
  #expect(try reaches(tunnel.port))
  #expect(try !reaches(other.port))
}

/// The forward port opens that port only: a socket bound to it still reaches
/// no other loopback service. `/usr/bin` stands in for the editor bundle.
/// curl binds the local port and then connects; the listeners never answer,
/// so it exits 28 (timed out after connecting) or 7 (the connect was refused).
@Test func theForwardPortDoesNotOpenOtherLoopbackPorts() throws {
  let root = try scratchDirectory("fwd")
  defer { try? FileManager.default.removeItem(atPath: root) }
  let enclave = try EditorEnclave.create(in: root)
  let tunnel = try Listener()
  let other = try Listener()
  let forward = try Listener()
  // One source port per connection: the first stays in use after its close.
  let free = try Listener().port
  let second = try Listener().port
  func connect(forwardPort: UInt16, from local: UInt16?, to remote: UInt16) throws
    -> ProcessRunner.Termination
  {
    let profile = EditorSandboxPolicy(
      tunnelPort: tunnel.port, forwardPort: forwardPort, terminal: false, machServicePrefix: "x.",
      capabilities: []
    ).profile
    let source = local.map { ["--interface", "127.0.0.1", "--local-port", String($0)] } ?? []
    return try ProcessRunner().capture(
      .init(
        executable: "/usr/bin/sandbox-exec",
        arguments: ["-p", profile]
          + EditorSandboxPolicy.parameters(app: "/usr/bin", session: enclave.root, prefix: "x.")
          + ["/usr/bin/curl", "-q", "-s", "--connect-timeout", "5", "-m", "1"] + source
          + ["http://127.0.0.1:\(remote)/"],
        environment: ["PATH": "/usr/bin"], workingDirectory: enclave.root, deadline: .seconds(30))
    ).termination
  }
  let connected = ProcessRunner.Termination.exited(28)
  let refused = ProcessRunner.Termination.exited(7)
  let toForward = try connect(forwardPort: forward.port, from: nil, to: forward.port)
  #expect(toForward == connected)
  // The bind itself is allowed, so the refusal below is the outbound rule's.
  let boundToTunnel = try connect(forwardPort: free, from: free, to: tunnel.port)
  #expect(boundToTunnel == connected)
  let boundToOther = try connect(forwardPort: second, from: second, to: other.port)
  #expect(boundToOther == refused)
}

/// A loopback listener whose connections complete in the backlog.
private final class Listener {
  let fd: Int32
  let port: UInt16

  init() throws {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    self.fd = fd
    var address = SandboxedEditorSession.loopback(0)
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let ok = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        bind(fd, $0, length) == 0 && listen(fd, 16) == 0 && getsockname(fd, $0, &length) == 0
      }
    }
    guard ok else { throw HostError("listener failed") }
    port = UInt16(bigEndian: address.sin_port)
  }

  deinit { close(fd) }
}

// MARK: - Session lifecycle

/// Fake guest whose `ssh -L` listens on loopback, and a fake `sandbox-exec`
/// that records argv/env and acts per `editor-mode`: `quit` exits 0, a
/// number exits with it, anything else keeps running.
private struct SessionFixture {
  let guest: FakeGuest
  let running: AppleBackend.Running
  let sandboxExec: String
  let app: TrustedEditorApp

  init() throws {
    guest = try FakeGuest()
    running = try workloadRunning(guest, identity: nil)
    try writeFile(guest.root + "/known_hosts", "iso-test.iso ssh-ed25519 AAAA\n")
    try FileManager.default.moveItem(
      atPath: guest.root + "/bin/ssh", toPath: guest.root + "/bin/ssh.orig")
    try writeFile(
      guest.root + "/bin/ssh",
      #"""
      #!/bin/sh
      S="$(cd "$(dirname "$0")/.." && pwd)"
      prev=""
      for a in "$@"; do
        if [ "$prev" = "-L" ]; then
          port="${a#127.0.0.1:}"; port="${port%%:*}"
          echo $$ > "$S/tunnel.pid"
          exec /usr/bin/nc -lk 127.0.0.1 "$port"
        fi
        prev="$a"
      done
      exec "$S/bin/ssh.orig" "$@"
      """#, mode: 0o755)
    sandboxExec = guest.root + "/sandbox-exec"
    try writeFile(
      sandboxExec,
      """
      #!/bin/sh
      S='\(guest.root)'
      for a in "$@"; do printf '%s\\n' "$a"; done > "$S/sandbox.args"
      /usr/bin/env > "$S/sandbox.env"
      cp "$S/home/.ssh/authorized_keys" "$S/keys.during" 2>/dev/null
      echo $$ > "$S/editor.pid"
      mode=$(cat "$S/editor-mode" 2>/dev/null)
      case "$mode" in
        quit) sleep 1; exit 0 ;;
        [0-9]*) exit "$mode" ;;
        *) exec /bin/sleep 60 ;;
      esac
      """, mode: 0o755)
    let bundle = guest.root + "/Zed.app"
    app = TrustedEditorApp(
      bundle: bundle, executable: bundle + "/Contents/MacOS/zed", version: "1.0")
  }

  func session(revalidate: @escaping @Sendable () throws -> Void = {}) -> SandboxedEditorSession {
    var caller = guest.environment
    caller.merge(callerSecrets) { $1 }
    var session = SandboxedEditorSession(
      provider: ZedEditorProvider(), app: app, guest: running.target,
      target: SSHConnectionTarget(running, guestPath: guestWorkspace, egress: .open),
      capabilities: [], ssh: guest.client, callerEnvironment: caller, hostHome: nil,
      diagnostics: guest.sink.diagnostics, revalidate: revalidate)
    session.supervision = .milliseconds(100)
    session.enclaveParent = { [root = guest.root] in root + "/s" }
    session.sandboxExec = sandboxExec
    return session
  }

  var enclaves: [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: guest.root + "/s")) ?? []
  }

  func editorAlive() -> Bool {
    guard let text = readFile(guest.root + "/editor.pid"),
      let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
    else { return false }
    return kill(pid, 0) == 0
  }

  func mode(_ value: String) throws { try writeFile(guest.root + "/editor-mode", value) }
}

@Test func aSandboxedSessionAuthorizesConfinesAndCleansUp() throws {
  let fixture = try SessionFixture()
  defer { fixture.guest.remove() }
  try FileManager.default.createDirectory(
    atPath: fixture.guest.root + "/s", withIntermediateDirectories: true)
  try fixture.mode("quit")
  try fixture.session().run()

  let arguments = fixture.guest.log("sandbox.args")
  #expect(arguments.first == "-p")
  #expect(arguments.contains("(deny default)"))
  #expect(arguments.contains("APP=\(fixture.app.bundle)"))
  #expect(arguments.contains("MACH_PREFIX=dev.zed.Zed."))
  let executable = try #require(arguments.firstIndex(of: fixture.app.executable))
  #expect(arguments[(executable + 1)...].first == "--user-data-dir")
  #expect(arguments.last?.hasPrefix("ssh://iso-editor-") == true)

  let environment = fixture.guest.log("sandbox.env").joined(separator: "\n")
  #expect(!environment.contains(canary) && !environment.contains("SSH_AUTH_SOCK"))
  #expect(environment.contains("HOME=\(fixture.guest.root)/s/iso-ed-"))

  let during = readFile(fixture.guest.root + "/keys.during") ?? ""
  #expect(during.contains("restrict,from=\"127.0.0.1,::1\" ssh-ed25519 "))
  #expect(during.contains(" iso-editor-"))
  #expect(!(fixture.guest.guestFile(".ssh/authorized_keys") ?? "").contains("iso-editor-"))
  #expect(fixture.enclaves.isEmpty)
  #expect(!fixture.editorAlive())
}

/// The handler installed for a signal, as an address to compare.
private func disposition(_ signal: Int32) -> Int {
  var action = sigaction()
  sigaction(signal, nil, &action)
  return unsafeBitCast(action.__sigaction_u.__sa_handler, to: Int.self)
}

@Test func aLostReadinessProofEndsTheEditorSession() throws {
  let fixture = try SessionFixture()
  defer { fixture.guest.remove() }
  try FileManager.default.createDirectory(
    atPath: fixture.guest.root + "/s", withIntermediateDirectories: true)
  let healthy = Mutex(true)
  let start = ContinuousClock.now
  // The proof is lost while the editor runs: the flip waits for the editor
  // (a fixed delay raced the pre-launch check on a loaded machine).
  Thread.detachNewThread { [root = fixture.guest.root] in
    func editorRunning() -> Bool {
      guard let text = readFile(root + "/editor.pid"),
        let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
      else { return false }
      return kill(pid, 0) == 0
    }
    let deadline = ContinuousClock.now + .seconds(10)
    while !editorRunning(), ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.05) }
    healthy.withLock { $0 = false }
  }
  // While the session runs a closed terminal reaches its cleanup like
  // Ctrl-C: read from the dispositions, since raising it would stop the tests.
  let hangupTrapped = Mutex(false)
  let error = try #require(throws: GuestHandoffFailure.self) {
    try fixture.session {
      let hangup = disposition(SIGHUP)
      if hangup == disposition(SIGINT), hangup != unsafeBitCast(SIG_DFL, to: Int.self) {
        hangupTrapped.withLock { $0 = true }
      }
      guard healthy.withLock({ $0 }) else { throw HostError("instance 'test' stopped") }
    }.run()
  }
  #expect(hangupTrapped.withLock { $0 })
  #expect("\(error)".contains("readiness proof no longer holds"))
  #expect(ContinuousClock.now - start < .seconds(15))
  #expect(!fixture.editorAlive())
  #expect(fixture.enclaves.isEmpty)
  #expect(!(fixture.guest.guestFile(".ssh/authorized_keys") ?? "").contains("iso-editor-"))
}

@Test func aFailedEditorOrClosedTunnelEndsTheSession() throws {
  let fixture = try SessionFixture()
  defer { fixture.guest.remove() }
  try FileManager.default.createDirectory(
    atPath: fixture.guest.root + "/s", withIntermediateDirectories: true)
  try fixture.mode("3")
  let failed = try #require(throws: HostFailure.self) { try fixture.session().run() }
  #expect(failed.reason == .editorLaunchFailed(.zed))
  #expect(fixture.enclaves.isEmpty)

  try fixture.mode("run")
  // The first session left its tunnel and editor pids behind. Close this
  // session's own tunnel once its editor runs, rather than after a fixed
  // delay, which could kill the stale tunnel instead.
  for stale in ["/tunnel.pid", "/editor.pid"] {
    try? FileManager.default.removeItem(atPath: fixture.guest.root + stale)
  }
  Thread.detachNewThread { [root = fixture.guest.root] in
    func live(_ file: String) -> pid_t? {
      guard let text = readFile(root + file),
        let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), kill(pid, 0) == 0
      else { return nil }
      return pid
    }
    let deadline = ContinuousClock.now + .seconds(10)
    while ContinuousClock.now < deadline {
      if live("/editor.pid") != nil, let tunnel = live("/tunnel.pid") {
        kill(tunnel, SIGKILL)
        return
      }
      Thread.sleep(forTimeInterval: 0.05)
    }
  }
  #expect(throws: HostError("The SSH tunnel to instance 'dev' closed; the editor session ended")) {
    try fixture.session().run()
  }
  #expect(!fixture.editorAlive())
  #expect(fixture.enclaves.isEmpty)
}

@Test func aSandboxedZedMayRunSFTPOnlyWhenItUploadsItsServer() throws {
  let root = try scratchDirectory("zed-plan")
  defer { try? FileManager.default.removeItem(atPath: root) }
  let app = TrustedEditorApp(
    bundle: root + "/Zed.app", executable: root + "/Zed.app/Contents/MacOS/zed", version: "1.0")
  func plan(_ capabilities: [EditorHostCapability], egress: EgressMode) throws
    -> SandboxedEditorPlan
  {
    let enclave = try EditorEnclave.create(in: root)
    return try ZedEditorProvider().prepareSandboxed(
      SandboxedEditorContext(
        enclave: enclave, app: app,
        target: SSHConnectionTarget(
          instance: try InstanceName("z"), guestPath: guestWorkspace, egress: egress),
        capabilities: capabilities, forwardPort: 41001, hostHome: nil))
  }
  #expect(try plan([.internet], egress: .none).fileTransfer)
  #expect(try !plan([], egress: .none).fileTransfer)
  #expect(try !plan([.internet], egress: .open).fileTransfer)
}

/// Remote-SSH probes and runs `scp` when it uploads a host-downloaded server
/// (`internet` with restricted egress); refused, its spawn fails with EPERM
/// and the connection is abandoned. Otherwise scp stays out of the sandbox.
@Test func aSandboxedVSCodeMayRunSCPOnlyWhenItUploadsItsServer() throws {
  let root = try scratchDirectory("code-plan")
  defer { try? FileManager.default.removeItem(atPath: root) }
  let home = root + "/home"
  try FileManager.default.createDirectory(
    atPath: home + "/.vscode/extensions/ms-vscode-remote.remote-ssh-0.128.0",
    withIntermediateDirectories: true)
  let app = TrustedEditorApp(
    bundle: root + "/Visual Studio Code.app",
    executable: root + "/Visual Studio Code.app/Contents/MacOS/Electron", version: "1.0")
  func plan(_ capabilities: [EditorHostCapability], egress: EgressMode) throws
    -> SandboxedEditorPlan
  {
    let enclave = try EditorEnclave.create(in: root)
    return try VSCodeEditorProvider().prepareSandboxed(
      SandboxedEditorContext(
        enclave: enclave, app: app,
        target: SSHConnectionTarget(
          instance: try InstanceName("c"), guestPath: guestWorkspace, egress: egress),
        capabilities: capabilities, forwardPort: 41002, hostHome: home))
  }
  #expect(try plan([.internet], egress: .none).fileTransfer)
  #expect(try !plan([], egress: .none).fileTransfer)
  #expect(try !plan([.internet], egress: .open).fileTransfer)
}

// MARK: - Detached editor processes

/// A process of the session's profile that left the editor's tree and
/// process group (fork, `setsid`) is still found and ended; processes of no
/// sandbox or of another session's sandbox are left alone.
@Test func theSessionSweepEndsDetachedConfinedProcessesOnly() throws {
  #expect(EditorSessionSweep.available)
  let root = try scratchDirectory("sweep")
  defer { try? FileManager.default.removeItem(atPath: root) }
  let session = try EditorEnclave.create(in: root)
  let other = try EditorEnclave.create(in: root)
  let profile = EditorSandboxPolicy(
    tunnelPort: 1, forwardPort: nil, terminal: false, machServicePrefix: "x.", capabilities: []
  ).profile
  // perl forks, the child calls setsid, records its pid and sleeps; the
  // parent exits, so the survivor is in no tree or group iso knows.
  let escape =
    "use POSIX; if (fork() == 0) { close(STDIN); close(STDOUT); close(STDERR); POSIX::setsid(); open(my $f, '>', $ARGV[0]); print $f $$; close($f); sleep 60; } exit 0;"
  let confined = try ProcessRunner().capture(
    .init(
      executable: "/usr/bin/sandbox-exec",
      arguments: ["-p", profile]
        + EditorSandboxPolicy.parameters(app: "/usr/bin", session: session.root, prefix: "x.")
        + ["/usr/bin/perl", "-e", escape, session.root + "/escaped.pid"],
      environment: ["PATH": "/usr/bin:/bin"], deadline: .seconds(30)))
  #expect(confined.termination == .exited(0))
  let deadline = ContinuousClock.now + .seconds(10)
  while readFile(session.root + "/escaped.pid") == nil, ContinuousClock.now < deadline {
    Thread.sleep(forTimeInterval: 0.05)
  }
  let escaped = try #require(
    readFile(session.root + "/escaped.pid").flatMap {
      pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines))
    })
  var unrelated = try DetachedChild.spawn(
    executable: "/bin/sleep", arguments: ["60"], environment: [:], stdin: .null, stderr: 2)
  var neighbour = try DetachedChild.spawn(
    executable: "/usr/bin/sandbox-exec",
    arguments: ["-p", profile]
      + EditorSandboxPolicy.parameters(app: "/bin", session: other.root, prefix: "x.")
      + ["/bin/sleep", "60"],
    environment: [:], stdin: .null, stderr: 2)
  defer {
    unrelated.kill()
    neighbour.kill()
    kill(escaped, SIGKILL)
  }
  while !EditorSessionSweep.isMember(neighbour.pid, session: other.root),
    ContinuousClock.now < deadline
  {
    Thread.sleep(forTimeInterval: 0.05)
  }
  #expect(kill(escaped, 0) == 0)
  #expect(EditorSessionSweep.isMember(escaped, session: session.root))
  #expect(!EditorSessionSweep.isMember(unrelated.pid, session: session.root))
  #expect(!EditorSessionSweep.isMember(neighbour.pid, session: session.root))
  #expect(EditorSessionSweep.end(session: session.root) == 1)
  let gone = ContinuousClock.now + .seconds(5)
  while kill(escaped, 0) == 0, ContinuousClock.now < gone { Thread.sleep(forTimeInterval: 0.05) }
  #expect(kill(escaped, 0) != 0)
  #expect(!unrelated.hasExited() && !neighbour.hasExited())
}

@Test func aSessionEndsEveryConfinedProcessOnEveryExit() throws {
  let fixture = try SessionFixture()
  defer { fixture.guest.remove() }
  try FileManager.default.createDirectory(
    atPath: fixture.guest.root + "/s", withIntermediateDirectories: true)
  let swept = Mutex<[String]>([])
  for mode in ["quit", "3"] {
    try fixture.mode(mode)
    var session = fixture.session()
    session.endConfined = { root in swept.withLock { $0.append(root) } }
    _ = try? session.run()
  }
  let roots = swept.withLock { $0 }
  #expect(roots.count == 2)
  #expect(roots.allSatisfy { $0.hasPrefix(fixture.guest.root + "/s/" + EditorEnclave.prefix) })
}
