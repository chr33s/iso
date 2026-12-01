import Foundation
import IsoConfiguration
import IsoCore
import Testing

@testable import IsoHost

private let fakeSSH = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
  .appending(path: "../../fixtures/fake-ssh").standardized.path

private let hashA = String(repeating: "a", count: 64)
private let hashB = String(repeating: "b", count: 64)

private func file(_ path: String, _ digest: String, mode: UInt32 = 0o644) -> PushManifest.Entry {
  .init(path: path, kind: .file, mode: mode, size: 1, digest: digest)
}

// MARK: Pure planning

@Test func guestHashesCountOnlyForWellFormedLinesAboutAskedNames() {
  let output = [
    "\(hashA)  src/a.txt", "\(hashB)  not-asked.txt", "\(hashA) *bin.dat", "short  src/b.txt",
    "\(hashA.uppercased())  src/c.txt", "\\\(hashA)  src/d\\nx", "\(hashA)  src/e.txt",
    "\(hashB)  src/e.txt", "\(hashA)  ../../etc/passwd",
  ].joined(separator: "\n")
  let asked: Set = ["src/a.txt", "src/b.txt", "src/c.txt", "src/e.txt", "bin.dat"]
  #expect(
    IncrementalPush.parseGuestHashes(Array(output.utf8), asked: asked) == ["src/a.txt": hashA])
}

@Test func onlyFilesTheLastPushSentUnchangedAreCandidates() {
  let previous = PushManifest(
    root: "/p", guest: "/workspace",
    entries: [
      file("same", hashA), file("edited", hashA), file("chmod", hashA),
      .init(path: "dir", kind: .directory, mode: 0o755, size: 0, digest: ""),
      .init(path: "link", kind: .link, mode: 0, size: 0, digest: "same"),
      file("odd\\name", hashA),
    ])
  let current = [
    file("same", hashA), file("edited", hashB), file("chmod", hashA, mode: 0o755),
    file("new", hashA), .init(path: "dir", kind: .directory, mode: 0o755, size: 0, digest: ""),
    .init(path: "link", kind: .link, mode: 0, size: 0, digest: "same"), file("odd\\name", hashA),
  ]
  #expect(IncrementalPush.candidates(current, previous: previous).map(\.path) == ["same"])
}

@Test func theGuestCanOnlyNarrowWhatIsSentFromTheHostSnapshot() {
  let current = [
    file("a", hashA), file("b", hashA),
    .init(path: "d", kind: .directory, mode: 0o755, size: 0, digest: ""),
  ]
  let candidates = [file("a", hashA), file("b", hashA)]
  // An honest guest: `a` matches, `b` is missing or different.
  #expect(
    IncrementalPush.plan(current, candidates: candidates, guestHashes: ["a": hashA, "b": hashB])
      == .partial(send: [file("b", hashA), current[2]], unchanged: 1))
  // A guest claiming names the host never sent changes nothing it sends.
  #expect(
    IncrementalPush.plan(
      current, candidates: candidates, guestHashes: ["/etc/passwd": hashA, "x": hashA])
      == .partial(send: current, unchanged: 0))
}

@Test func aFullSendIsNeededWithoutAMatchingRecord() {
  let guest = GuestPath("/workspace")
  let record = PushManifest(root: "/p", guest: "/workspace", entries: [])
  #expect(
    IncrementalPush.fullReason(previous: nil, root: "/p", guest: guest, requestedFull: false)
      != nil)
  #expect(
    IncrementalPush.fullReason(previous: record, root: "/q", guest: guest, requestedFull: false)
      != nil)
  #expect(
    IncrementalPush.fullReason(previous: record, root: "/p", guest: guest, requestedFull: true)
      == "--full")
  #expect(
    IncrementalPush.fullReason(previous: record, root: "/p", guest: guest, requestedFull: false)
      == nil)
}

// MARK: End to end through the fake ssh

private struct PushFixture {
  let root: String
  let host: String
  let guest: String
  let instance: Instance
  let input: WorkspaceInputConfig
  let log: String

  init() throws {
    root = try scratchDirectory("incremental-push")
    host = root + "/host"
    guest = root + "/guest"
    log = root + "/ssh.log"
    try FileManager.default.createDirectory(atPath: guest, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(
      atPath: root + "/instance", withIntermediateDirectories: true)
    instance = Instance(
      name: try InstanceName("push"), index: InstanceIndex(1)!, directory: root + "/instance",
      image: .default)
    input = try testConfig(
      #""workspace": {"input": {"mode": "paths", "paths": [{"path": ".", "recursive": true}]}}"#
    ).workspaceInput
    for index in 0..<20 {
      try writeFile(host + "/src/f\(index).txt", "content \(index)\n")
    }
    try writeFile(host + "/tool.sh", "#!/bin/sh\n", mode: 0o755)
  }

  /// `guestBin` first on PATH stands in for the guest's own tools.
  func push(full: Bool = false, guestBin: String? = nil) throws -> String {
    let sink = LogSink()
    let path = [fakeSSH, guestBin, "/usr/bin", "/bin", "/sbin"].compactMap { $0 }
      .joined(separator: ":")
    let transfer = WorkspaceTransfer(
      client: SSHClient(environment: ["PATH": path, "FAKE_SSH_LOG": log], tools: .searchPath),
      diagnostics: sink.diagnostics)
    try transfer.pushSnapshot(
      SSHTarget(
        host: "10.231.1.2", port: 22, user: .default, keyPath: root + "/key",
        knownHosts: root + "/known_hosts", alias: "iso-test.iso"),
      instance: instance, root: host, guest: GuestPath(guest), input: input, force: true,
      full: full)
    return sink.text
  }

  func guestText(_ path: String) -> String? { readFile(guest + "/" + path) }
  func remove() { removeScratch(root) }
}

@Test func aSecondPushSendsOnlyWhatTheGuestDoesNotHold() throws {
  let fixture = try PushFixture()
  defer { fixture.remove() }
  let first = try fixture.push()
  #expect(first.contains("Sending the whole snapshot (no earlier push"))
  #expect(fixture.guestText("src/f3.txt") == "content 3\n")
  #expect(FileManager.default.fileExists(atPath: PushManifest.path(fixture.instance)))

  try writeFile(fixture.host + "/src/f3.txt", "changed\n")
  try FileManager.default.removeItem(atPath: fixture.guest + "/src/f7.txt")
  try writeFile(fixture.guest + "/src/f9.txt", "guest edit\n")
  let second = try fixture.push()
  // 22 entries (21 files and `src`): only f3 (changed on the host), f7
  // (gone from the guest), f9 (changed in the guest) and the directory go.
  #expect(second.contains("Sending 4 of 22 entries; 18 files are unchanged in the guest"))
  #expect(fixture.guestText("src/f3.txt") == "changed\n")
  #expect(fixture.guestText("src/f7.txt") == "content 7\n")
  #expect(fixture.guestText("src/f9.txt") == "content 9\n")
  #expect(
    FileManager.default.isExecutableFile(atPath: fixture.guest + "/tool.sh"))

  let forced = try fixture.push(full: true)
  #expect(forced.contains("Sending the whole snapshot (--full)"))
}

/// A guest that lies about its hashes (every name, including names the host
/// never sent) only keeps content it could have written itself: the host
/// workspace, the recorded manifest and every host path stay the host's.
@Test func aLyingGuestHasNoHostSideEffect() throws {
  let fixture = try PushFixture()
  defer { fixture.remove() }
  _ = try fixture.push()
  let liar = fixture.root + "/liar"
  try writeFile(
    liar + "/sha256sum",
    """
    #!/bin/sh
    cat > /dev/null
    for name in src/f1.txt src/f2.txt ../../escape /etc/passwd; do
      printf '%s  %s\\n' \(hashA) "$name"
    done
    i=0; while [ $i -lt 2000 ]; do printf 'junk line %s\\n' $i; i=$((i+1)); done
    """, mode: 0o755)
  try writeFile(fixture.host + "/src/f1.txt", "host changed\n")
  try writeFile(fixture.guest + "/src/f2.txt", "guest changed\n")
  let before = try FileManager.default.subpathsOfDirectory(atPath: fixture.host).sorted()
  let output = try fixture.push(guestBin: liar)
  // f1 changed on the host, so it is sent whatever the guest says; f2's
  // forged hash does not match the host record, so it is sent too.
  // Its forged answers verify nothing, so everything is sent again.
  #expect(output.contains("Sending 22 of 22 entries; 0 files are unchanged in the guest"))
  #expect(fixture.guestText("src/f1.txt") == "host changed\n")
  #expect(fixture.guestText("src/f2.txt") == "content 2\n")
  #expect(try FileManager.default.subpathsOfDirectory(atPath: fixture.host).sorted() == before)
  #expect(!FileManager.default.fileExists(atPath: fixture.root + "/escape"))
  let manifest = try #require(try PushManifest.load(fixture.instance))
  #expect(
    Set(manifest.entries.map(\.path))
      == Set(try FileManager.default.subpathsOfDirectory(atPath: fixture.host)))
  #expect(readFile(fixture.host + "/src/f1.txt") == "host changed\n")
}

@Test func anUnreadableManifestFallsBackToAFullSend() throws {
  let fixture = try PushFixture()
  defer { fixture.remove() }
  _ = try fixture.push()
  try writeFile(PushManifest.path(fixture.instance), "{not json", mode: 0o600)
  let output = try fixture.push()
  #expect(output.contains("Ignoring the recorded push manifest"))
  #expect(output.contains("Sending the whole snapshot"))
}

/// The guest hashes only regular, non-link files whose executable bit is
/// the expected one: a FIFO (which would block `sha256sum`), a link to an
/// identical copy, and a `chmod` all make the file go again, and nothing
/// waits on the FIFO.
@Test func onlyRegularFilesWithTheExpectedModeAreVerifiedInTheGuest() throws {
  let fixture = try PushFixture()
  defer { fixture.remove() }
  _ = try fixture.push()
  let guest = fixture.guest
  try FileManager.default.removeItem(atPath: guest + "/src/f1.txt")
  #expect(mkfifo(guest + "/src/f1.txt", 0o644) == 0)
  try FileManager.default.removeItem(atPath: guest + "/src/f2.txt")
  try writeFile(fixture.root + "/copy.txt", "content 2\n")
  try FileManager.default.createSymbolicLink(
    atPath: guest + "/src/f2.txt", withDestinationPath: fixture.root + "/copy.txt")
  #expect(chmod(guest + "/tool.sh", 0o644) == 0)
  let started = ContinuousClock.now
  let output = try fixture.push()
  #expect(ContinuousClock.now - started < .seconds(20))
  // f1, f2, tool.sh and the directory are sent; 18 files are verified.
  #expect(output.contains("Sending 4 of 22 entries; 18 files are unchanged in the guest"))
  var info = stat()
  #expect(lstat(guest + "/src/f1.txt", &info) == 0 && info.st_mode & S_IFMT == S_IFREG)
  #expect(lstat(guest + "/src/f2.txt", &info) == 0 && info.st_mode & S_IFMT == S_IFREG)
  #expect(FileManager.default.isExecutableFile(atPath: guest + "/tool.sh"))
}

/// A guest that swaps a sent directory for a link to a copy of it cannot
/// make the host skip the files under it: the extract replaces the link,
/// and every file must be in that send.
@Test func aFileUnderADirectorySwappedForALinkIsSentAgain() throws {
  let fixture = try PushFixture()
  defer { fixture.remove() }
  _ = try fixture.push()
  let guest = fixture.guest
  try FileManager.default.moveItem(atPath: guest + "/src", toPath: fixture.root + "/elsewhere")
  try FileManager.default.createSymbolicLink(
    atPath: guest + "/src", withDestinationPath: fixture.root + "/elsewhere")
  let output = try fixture.push()
  #expect(output.contains("Sending 21 of 22 entries"))
  var info = stat()
  #expect(lstat(guest + "/src", &info) == 0 && info.st_mode & S_IFMT == S_IFDIR)
  for index in 0..<20 {
    #expect(fixture.guestText("src/f\(index).txt") == "content \(index)\n")
  }
}
