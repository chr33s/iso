import Foundation
import IsoCore

/// A sandboxed editor session's private `0700` state: HOME, temporary files,
/// profile, extensions and SSH identity. It lives under a short directory
/// because editors bind Unix sockets inside it (104-byte path limit).
package struct EditorEnclave: Sendable {
  package static let prefix = "iso-ed-"
  /// Room for the deepest editor socket, e.g. Zed's
  /// `tmp/zed-askpassXXXXXX/askpass.sock`.
  static let socketReserve = 48
  static let socketLimit = 103

  package let root: String
  package let id: String

  package var home: String { root + "/home" }
  package var temporary: String { root + "/tmp" }
  package var data: String { root + "/data" }
  package var extensions: String { root + "/ext" }
  package var ssh: String { root + "/ssh" }
  package var log: String { root + "/editor.log" }
  package var identity: String { ssh + "/id_ed25519" }
  package var sshConfig: String { ssh + "/config" }
  package var knownHosts: String { ssh + "/known_hosts" }
  /// The guest alias this session's SSH config defines.
  package var alias: String { "iso-editor-" + id }
  /// The comment that marks this session's guest `authorized_keys` line.
  package var keyComment: String { "iso-editor-" + id }
  /// The owning iso. It sits beside the enclave, not inside it: the
  /// confined editor can write everything inside, and a session it could mark
  /// as owned by a live process would never be swept.
  var ownerRecord: String { Self.ownerRecord(of: root) }

  /// A process by pid and the kernel's start time for it: the editor may
  /// fork, and a later process that came to reuse the pid is not the owner.
  struct Owner: Equatable {
    let pid: pid_t
    let startSeconds: UInt64
    let startMicroseconds: UInt64

    static func of(_ pid: pid_t) -> Owner? {
      ProcessIdentity.startTime(pid).map {
        Owner(pid: pid, startSeconds: $0.seconds, startMicroseconds: $0.microseconds)
      }
    }

    var isRunning: Bool { Owner.of(pid) == self }
    var record: String { "\(pid) \(startSeconds) \(startMicroseconds)\n" }
  }

  static let ownerPrefix = "owner-"
  static func ownerRecord(of root: String) -> String {
    let name = (root as NSString).lastPathComponent
    return (root as NSString).deletingLastPathComponent + "/" + ownerPrefix
      + name.dropFirst(prefix.count)
  }

  /// `/private/tmp/iso-editor-<uid>`: must be a real `0700` directory owned
  /// by this user, so no other user can pre-create or watch it.
  package static func sessionsDirectory(base: String = "/private/tmp") throws -> String {
    let path = base + "/iso-editor-\(getuid())"
    if mkdir(path, 0o700) != 0, errno != EEXIST {
      throw HostError.posix("Failed to create", path)
    }
    var status = stat()
    guard lstat(path, &status) == 0 else { throw HostError.posix("Failed to inspect", path) }
    guard status.st_mode & S_IFMT == S_IFDIR, status.st_uid == getuid(),
      status.st_mode & 0o077 == 0
    else {
      throw HostError("\(path) must be a directory owned by you with mode 0700")
    }
    return path
  }

  package static func create(in parent: String) throws -> EditorEnclave {
    let id = randomHex(6)
    let root = parent + "/" + prefix + id
    guard root.utf8.count + socketReserve <= socketLimit else {
      throw HostError(
        "The editor session directory \(root) is too long for the editor's Unix sockets")
    }
    guard let owner = Owner.of(getpid()) else {
      throw HostError("Failed to read this process's start time")
    }
    let enclave = EditorEnclave(root: root, id: id)
    // The record first: a concurrent sweep must never see an enclave whose
    // live owner is not yet recorded.
    try AtomicFile.write(Array(owner.record.utf8), to: enclave.ownerRecord, mode: .atMost(0o600))
    guard mkdir(root, 0o700) == 0 else {
      let failure = HostError.posix("Failed to create", root)
      unlink(enclave.ownerRecord)
      throw failure
    }
    do {
      for directory in [
        enclave.home, enclave.temporary, enclave.data, enclave.extensions, enclave.ssh,
      ] {
        guard mkdir(directory, 0o700) == 0 else {
          throw HostError.posix("Failed to create", directory)
        }
      }
    } catch {
      enclave.remove()
      throw error
    }
    return enclave
  }

  /// Ends and removes sessions whose iso process is gone. `parent` is the
  /// verified sessions directory. The records name the sessions, not the
  /// enclave directories: the editor can remove or replace its own root, and
  /// a sweep that looked only for directories would then never end it. An
  /// enclave with no record (an interrupted removal) is swept too.
  package static func removeStale(in parent: String) {
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent) else { return }
    let recorded = names.filter { $0.hasPrefix(ownerPrefix) }.map {
      prefix + $0.dropFirst(ownerPrefix.count)
    }
    for name in Set(recorded + names.filter { $0.hasPrefix(prefix) }).sorted() {
      let root = parent + "/" + name
      if let owner = recordedOwner(ownerRecord(of: root)), owner.isRunning { continue }
      // An editor of a session whose iso was killed may still run.
      EditorSessionSweep.end(session: root)
      // The record first: an interrupted removal leaves an enclave with no
      // owner, which the next sweep removes.
      unlink(ownerRecord(of: root))
      try? FileManager.default.removeItem(atPath: root)
    }
  }

  /// The owner in a record: a small regular file, read without following a
  /// link or waiting on a FIFO.
  static func recordedOwner(_ path: String) -> Owner? {
    guard let bytes = try? readRegularFile(path, limit: 64) else { return nil }
    let fields = String(decoding: bytes, as: UTF8.self).split(separator: " ").map {
      $0.trimmingCharacters(in: .newlines)
    }
    guard fields.count == 3, let pid = pid_t(fields[0]), pid > 0,
      let seconds = UInt64(fields[1]), let microseconds = UInt64(fields[2])
    else { return nil }
    return Owner(pid: pid, startSeconds: seconds, startMicroseconds: microseconds)
  }

  package func remove() {
    unlink(ownerRecord)
    try? FileManager.default.removeItem(atPath: root)
  }

  package func write(_ text: String, to path: String) throws {
    try AtomicFile.write(Array(text.utf8), to: path, mode: .atMost(0o600))
  }

  /// Copies the pinned host key so the editor never reads iso's state.
  package func pinHostKey(from knownHosts: String) throws {
    guard let bytes = FileManager.default.contents(atPath: knownHosts) else {
      throw HostError("Failed to read the pinned host key at \(knownHosts)")
    }
    try AtomicFile.write(Array(bytes), to: self.knownHosts, mode: .atMost(0o600))
  }

  /// A fresh Ed25519 key pair; returns the public key line.
  package func generateIdentity(runner: ProcessRunner = ProcessRunner()) throws -> String {
    let output = try runner.capture(
      .init(
        executable: "/usr/bin/ssh-keygen",
        arguments: ["-t", "ed25519", "-N", "", "-q", "-C", keyComment, "-f", identity],
        environment: ["PATH": "/usr/bin:/bin"], deadline: .seconds(60)))
    guard output.termination == .exited(0),
      let publicKey = try? String(contentsOfFile: identity + ".pub", encoding: .utf8)
    else { throw HostError("Failed to generate the editor session's SSH key") }
    return publicKey.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// Guest `authorized_keys` line: `restrict`ed, from the tunnel only.
  package static func authorizedKey(_ publicKey: String, options: [String]) -> String {
    (["restrict", "from=\"127.0.0.1,::1\""] + options).joined(separator: ",") + " " + publicKey
  }

  /// The editor's only SSH config (`ssh -F`): the tunnel, with the pinned key.
  package func sshConfigText(tunnelPort: UInt16, user: GuestUser, hostKeyAlias: String) throws
    -> String
  {
    for value in [identity, knownHosts, hostKeyAlias]
    where value.unicodeScalars.contains(where: {
      $0 == "\"" || $0 == "'" || $0.properties.generalCategory == .control
    }) {
      throw HostError("\(value) contains a quote or control character; SSH cannot carry it")
    }
    return """
      Host \(alias)
          HostName 127.0.0.1
          Port \(tunnelPort)
          User \(user)
          IdentityFile \(SSHTarget.quoteValue(identity))
          IdentitiesOnly yes
          IdentityAgent none
          ForwardAgent no
          ForwardX11 no
          PermitLocalCommand no
          BatchMode yes
          StrictHostKeyChecking yes
          UserKnownHostsFile \(SSHTarget.quoteValue(knownHosts))
          GlobalKnownHostsFile /dev/null
          HostKeyAlias \(hostKeyAlias)
          UpdateHostKeys no
          LogLevel ERROR

      """
  }

  /// Only the locale is inherited from the caller.
  package func environment(caller: [String: String]) -> [String: String] {
    var environment = [
      "HOME": home, "TMPDIR": temporary + "/", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
    ]
    if let entry = getpwuid(getuid()), let name = entry.pointee.pw_name {
      environment["USER"] = String(cString: name)
      environment["LOGNAME"] = String(cString: name)
    }
    for (name, value) in caller where name == "LANG" || name.hasPrefix("LC_") {
      if value.unicodeScalars.allSatisfy({ $0.isASCII && $0.properties.generalCategory != .control }
      ) {
        environment[name] = value
      }
    }
    return environment
  }
}

func settingsJSON(_ object: [String: Any]) throws -> String {
  let data = try JSONSerialization.data(
    withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
  return String(decoding: data, as: UTF8.self) + "\n"
}
