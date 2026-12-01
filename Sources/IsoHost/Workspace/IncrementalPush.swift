import Darwin
import Foundation
import IsoConfiguration
import IsoCore

/// Host-authored record of the last snapshot `iso push` sent to an instance,
/// `<instance>/push-manifest.json` (docs/workspaces.md#incremental-push).
/// It lives beside `workspace.json` rather than in it: a 50k-file manifest
/// exceeds the 1 MiB control-file bound.
package struct PushManifest: Sendable, Equatable, Codable {
  package static let schemaVersion: UInt32 = 1
  static let maxBytes = 64 << 20

  package var schemaVersion: UInt32
  /// The canonical host directory and guest path it was sent between.
  package let root: String
  package let guest: String
  package let entries: [Entry]

  package enum Kind: String, Sendable, Codable {
    case file, directory, link
  }

  package struct Entry: Sendable, Equatable, Codable {
    package let path: String
    package let kind: Kind
    package let mode: UInt32
    package let size: UInt64
    /// SHA-256 (lowercase hex) of a file, a link's target, empty for a directory.
    package let digest: String

    package init(path: String, kind: Kind, mode: UInt32, size: UInt64, digest: String) {
      self.path = path
      self.kind = kind
      self.mode = mode
      self.size = size
      self.digest = digest
    }
  }

  enum CodingKeys: String, CodingKey {
    case root, guest, entries
    case schemaVersion = "schema_version"
  }

  package init(root: String, guest: String, entries: [Entry]) {
    schemaVersion = Self.schemaVersion
    self.root = root
    self.guest = guest
    self.entries = entries
  }

  package static func path(_ instance: Instance) -> String {
    instance.directory + "/push-manifest.json"
  }

  /// Nil when absent. A record that cannot be read is an error the caller
  /// answers with a full send.
  package static func load(_ instance: Instance) throws -> PushManifest? {
    let path = path(instance)
    let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    if fd < 0 {
      if errno == ENOENT { return nil }
      throw HostError.posix("Failed to open", path)
    }
    defer { close(fd) }
    var status = stat()
    guard fstat(fd, &status) == 0, (status.st_mode & S_IFMT) == S_IFREG else {
      throw HostError("\(path) is not a regular file")
    }
    let bytes = try StateStore.readBounded(
      fd, path: path, limit: maxBytes, tooLarge: "\(path) is larger than 64 MiB")
    let manifest = try StateStore.decode(PushManifest.self, bytes, path: path)
    guard manifest.schemaVersion == schemaVersion else {
      throw HostError("\(path) is not a version-\(schemaVersion) push manifest")
    }
    return manifest
  }

  package func save(_ instance: Instance) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let bytes: [UInt8]
    do { bytes = Array(try encoder.encode(self)) } catch {
      throw HostError("Failed to serialize \(Self.path(instance))")
    }
    try AtomicFile.write(
      bytes, to: Self.path(instance), mode: .atMost(0o600), parents: .mustExist)
  }

  package static func remove(_ instance: Instance) {
    try? StateStore.removeIfPresent(path(instance))
  }
}

/// Which entries a push sends. The guest's hashes are untrusted and only ever
/// remove a path from the send set: a guest that lies can at worst keep
/// content it could have written itself. No host path, command or credential
/// depends on them, and only paths of the host's own snapshot are sent.
package enum IncrementalPush {
  package enum Plan: Sendable, Equatable {
    /// Send the whole snapshot.
    case full(reason: String)
    /// Send `send`; `unchanged` regular files were verified in the guest.
    case partial(send: [PushManifest.Entry], unchanged: Int)
  }

  /// Why the whole snapshot must go, or nil when an incremental send may
  /// be attempted.
  package static func fullReason(
    previous: PushManifest?, root: String, guest: GuestPath, requestedFull: Bool
  ) -> String? {
    if requestedFull { return "--full" }
    guard let previous else { return "no earlier push of this instance is recorded" }
    guard previous.root == root, previous.guest == guest.rawValue else {
      return "the last push was from another directory"
    }
    return nil
  }

  /// Regular files identical, by host record, to what the last push sent:
  /// the only entries a guest answer can let the host skip. Names that
  /// `sha256sum` would escape are never candidates.
  package static func candidates(
    _ current: [PushManifest.Entry], previous: PushManifest
  ) -> [PushManifest.Entry] {
    let sent = Dictionary(
      previous.entries.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    return current.filter { entry in
      entry.kind == .file && sent[entry.path] == entry
        && !entry.path.contains("\n") && !entry.path.contains("\\")
    }
  }

  /// `sha256sum`, from the guest workspace, over the stdin records
  /// (`x:NAME` or `-:NAME`, NUL-separated) that name a regular file, not a
  /// link, under no linked directory, whose executable bit is the one the
  /// record expects. Anything else (a FIFO, a device or a link the guest
  /// put there, a directory swapped for a link, a changed mode) is never
  /// read and so is sent again.
  package static func guestHashCommand(_ guest: GuestPath) -> RemoteCommand {
    RemoteCommand().literal("cd ").arg(guest.rawValue).literal(
      #" && { xargs -0 sh -c 'for r; do f=${r#??}; case "$r" in x:*) [ -x "$f" ] || continue ;; *) [ -x "$f" ] && continue ;; esac; [ -f "$f" ] && [ ! -L "$f" ] || continue; p=$f; ok=1; while case "$p" in */*) true ;; *) false ;; esac; do p=${p%/*}; if [ -L "$p" ]; then ok=; break; fi; done; [ -n "$ok" ] || continue; printf "%s\0" "$f"; done' sh | xargs -0 sha256sum --; } 2>/dev/null; true"#
    )
  }

  /// The stdin of `guestHashCommand` for `candidates`.
  package static func guestHashInput(_ candidates: [PushManifest.Entry]) -> [UInt8] {
    Array(
      candidates.map { ($0.mode & 0o111 != 0 ? "x:" : "-:") + $0.path + "\0" }.joined().utf8)
  }

  /// Long enough to hash every candidate at a slow 64 MiB/s, plus 30 s; a
  /// guest that stalls (a sparse giant, a file swapped mid-read) costs this
  /// much at most, then everything is sent.
  package static func guestHashDeadline(_ candidates: [PushManifest.Entry]) -> Duration {
    let bytes = candidates.reduce(UInt64(0)) { $0 &+ $1.size }
    return .seconds(30 + Int64(min(bytes / (64 << 20), 3600)))
  }

  /// Parses `sha256sum` lines (`<64 hex>  <name>`). Only names the host
  /// asked about count; a malformed line, an unknown name, or a name given
  /// twice with different digests yields no hash for it.
  package static func parseGuestHashes(_ output: [UInt8], asked: Set<String>) -> [String: String] {
    var hashes: [String: String] = [:]
    var conflicted = Set<String>()
    for line in output.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
      guard line.count > 66, line[line.startIndex + 64] == UInt8(ascii: " "),
        line[line.startIndex + 65] == UInt8(ascii: " ")
      else { continue }
      let digest = line.prefix(64)
      guard digest.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
        let name = String(validating: line.dropFirst(66), as: UTF8.self), asked.contains(name)
      else { continue }
      let hex = String(decoding: digest, as: UTF8.self)
      if let existing = hashes[name], existing != hex { conflicted.insert(name) }
      hashes[name] = hex
    }
    for name in conflicted { hashes[name] = nil }
    return hashes
  }

  /// Everything but the regular files whose host record and guest hash both
  /// match. Directories and links are always sent: they cost a header each.
  package static func plan(
    _ current: [PushManifest.Entry], candidates: [PushManifest.Entry],
    guestHashes: [String: String]
  ) -> Plan {
    let verified = Set(
      candidates.filter { guestHashes[$0.path] == $0.digest }.map(\.path))
    return .partial(
      send: current.filter { !verified.contains($0.path) }, unchanged: verified.count)
  }
}
