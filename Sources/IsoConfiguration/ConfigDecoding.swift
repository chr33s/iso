// Derived from trailofbits/coop.
// Modified by chr33s: ported/adapted for the Swift implementation.
// SPDX-License-Identifier: Apache-2.0

import Foundation
import IsoCore

/// A field failure inside the document; `ConfigLoader` adds the file path.
struct FieldError: Error {
  let field: String
  let reason: String

  init(_ path: [JSONPathComponent], _ reason: String) {
    field = renderPath(path)
    self.reason = reason
  }
}

/// Reads one JSON object: optional fields treat `null` as absent; defaulted
/// and required fields reject it.
struct ObjectReader {
  let path: [JSONPathComponent]
  let members: [String: JSONValue]

  init(_ value: JSONValue, at path: [JSONPathComponent]) throws(FieldError) {
    guard case .object(let members) = value else {
      throw FieldError(path, "expected an object, found \(value.typeName)")
    }
    self.path = path
    self.members = members
  }

  func child(_ key: String) -> [JSONPathComponent] { path + [.key(key)] }

  func optional<T>(_ key: String, _ parse: (JSONValue, [JSONPathComponent]) throws(FieldError) -> T)
    throws(FieldError) -> T?
  {
    guard let value = members[key], value != .null else { return nil }
    return try parse(value, child(key))
  }

  /// Absent → `fallback`; `null` is a type error.
  func defaulted<T>(
    _ key: String, _ fallback: @autoclosure () throws(FieldError) -> T,
    _ parse: (JSONValue, [JSONPathComponent]) throws(FieldError) -> T
  ) throws(FieldError) -> T {
    guard let value = members[key] else { return try fallback() }
    return try parse(value, child(key))
  }

  /// Absent → "missing field"; `null` is a type error.
  func required<T>(_ key: String, _ parse: (JSONValue, [JSONPathComponent]) throws(FieldError) -> T)
    throws(FieldError) -> T
  {
    guard let value = members[key] else { throw FieldError(child(key), "missing required field") }
    return try parse(value, child(key))
  }

  func rejectUnknown(allowing allowed: Set<String>) throws(FieldError) {
    if let unknown = members.keys.filter({ !allowed.contains($0) }).sorted().first {
      throw FieldError(child(unknown), "unknown field")
    }
  }
}

enum Parse {
  static func string(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError) -> String {
    guard case .string(let string) = value else {
      throw FieldError(path, "expected a string, found \(value.typeName)")
    }
    return string
  }

  /// Secret-bearing string: errors never describe the value.
  static func secret(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError) -> Secret<
    String
  > {
    Secret(try string(value, path))
  }

  /// A secret placed in the guest (agent `api_key`, MCP headers): `cmd:` or
  /// a literal, never `vault:`, which credential resolution refuses too.
  static func guestSecret(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError)
    -> Secret<String>
  {
    let value = try secret(value, path)
    guard !SecretName.isVaultReference(value.expose()) else {
      throw FieldError(path, SecretName.guestPlacementRefusal)
    }
    return value
  }

  static func bool(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError) -> Bool {
    guard case .bool(let bool) = value else {
      throw FieldError(path, "expected a boolean, found \(value.typeName)")
    }
    return bool
  }

  static func unsigned<T: FixedWidthInteger & UnsignedInteger>(
    _ value: JSONValue, _ path: [JSONPathComponent], as _: T.Type = T.self
  ) throws(FieldError) -> T {
    let result: T?
    switch value {
    case .number(.integer(let n)): result = n >= 0 ? T(exactly: n) : nil
    case .number(.unsigned(let n)): result = T(exactly: n)
    case .number(.decimal): throw FieldError(path, "expected an integer, found a fractional number")
    default: throw FieldError(path, "expected an integer, found \(value.typeName)")
    }
    guard let result else {
      throw FieldError(path, "integer \(value.numberDescription) is out of range 0..=\(T.max)")
    }
    return result
  }

  static func nonZero<T: FixedWidthInteger & UnsignedInteger>(
    _ value: JSONValue, _ path: [JSONPathComponent], as type: T.Type = T.self
  ) throws(FieldError) -> T {
    let result = try unsigned(value, path, as: type)
    guard result != 0 else { throw FieldError(path, "must be > 0") }
    return result
  }

  static func array<T>(
    _ value: JSONValue, _ path: [JSONPathComponent],
    _ element: (JSONValue, [JSONPathComponent]) throws(FieldError) -> T
  ) throws(FieldError) -> [T] {
    guard case .array(let elements) = value else {
      throw FieldError(path, "expected an array, found \(value.typeName)")
    }
    var out: [T] = []
    out.reserveCapacity(elements.count)
    for (index, item) in elements.enumerated() {
      out.append(try element(item, path + [.index(index)]))
    }
    return out
  }

  /// Dynamic map: keys are literal, never split on `.` or case-converted.
  static func map<T>(
    _ value: JSONValue, _ path: [JSONPathComponent],
    _ element: (JSONValue, [JSONPathComponent]) throws(FieldError) -> T
  ) throws(FieldError) -> [String: T] {
    guard case .object(let members) = value else {
      throw FieldError(path, "expected an object, found \(value.typeName)")
    }
    var out: [String: T] = [:]
    for key in members.keys.sorted() { out[key] = try element(members[key]!, path + [.key(key)]) }
    return out
  }

  static func domain<T>(_ path: [JSONPathComponent], _ body: () throws(ValidationError) -> T)
    throws(FieldError) -> T
  {
    do { return try body() } catch { throw FieldError(path, error.message) }
  }

  static func envVarName(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError)
    -> EnvVarName
  {
    let raw = try string(value, path)
    return try domain(path) { () throws(ValidationError) in try EnvVarName(raw) }
  }

  static func envVarKey(_ key: String, _ path: [JSONPathComponent]) throws(FieldError) -> EnvVarName
  {
    try domain(path) { () throws(ValidationError) in try EnvVarName(key) }
  }

  static func repoSlug(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError)
    -> RepoSlug
  {
    let raw = try string(value, path)
    return try domain(path) { () throws(ValidationError) in try RepoSlug(raw) }
  }

  static func timeout(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError)
    -> TimeoutSecs
  {
    let seconds = try unsigned(value, path, as: UInt32.self)
    return try domain(path) { () throws(ValidationError) in try TimeoutSecs(seconds) }
  }

  /// An integer byte count, or a string with a binary suffix (`"256MiB"`).
  static func byteCount(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError)
    -> ByteCount
  {
    if case .string(let text) = value {
      return try domain(path) { () throws(ValidationError) in try ByteCount(parsing: text) }
    }
    let bytes = try nonZero(value, path, as: UInt64.self)
    return ByteCount(bytes: bytes)!
  }

  static func stringEnum<T: RawRepresentable<String>>(
    _ value: JSONValue, _ path: [JSONPathComponent], _ allowed: [T]
  ) throws(FieldError) -> T {
    let raw = try string(value, path)
    guard let result = allowed.first(where: { $0.rawValue == raw }) else {
      let names = allowed.map { "'\($0.rawValue)'" }.joined(separator: ", ")
      throw FieldError(path, "unknown variant '\(raw)', expected one of \(names)")
    }
    return result
  }
}

extension JSONValue {
  var numberDescription: String {
    if case .number(let number) = self { number.description } else { typeName }
  }
}

/// Maps a decoded document onto the typed model. Pure: no filesystem, no
/// credential command.
func egressFilter(_ reader: ObjectReader) throws(FieldError) -> EgressFilter {
  let mode = try reader.defaulted("egress", EgressMode.open) { value, path throws(FieldError) in
    try Parse.stringEnum(value, path, [EgressMode.open, .none, .filtered])
  }
  let filter = try reader.optional("egress_filter") { value, path throws(FieldError) in
    let object = try ObjectReader(value, at: path)
    try object.rejectUnknown(allowing: ["allowed_hosts"])
    let hosts = try object.defaulted("allowed_hosts", [HostRule]()) {
      value, path throws(FieldError) in
      try Parse.array(value, path) { item, itemPath throws(FieldError) in
        let raw = try Parse.string(item, itemPath)
        return try Parse.domain(itemPath) { () throws(ValidationError) in try HostRule(raw) }
      }
    }
    guard hosts.count <= EgressFilter.maxHosts else {
      throw FieldError(path + [.key("allowed_hosts")], "more than \(EgressFilter.maxHosts) entries")
    }
    return EgressFilter(allowedHosts: hosts)
  }
  if mode != .filtered {
    if filter != nil {
      throw FieldError(reader.child("egress_filter"), "is valid only with egress \"filtered\"")
    }
    return .empty
  }
  return filter ?? .empty
}

enum ConfigDecoder {
  static func decode(_ root: JSONValue, environment: ConfigEnvironment) throws(ConfigDecodeFailure)
    -> IsoConfig
  {
    guard case .object = root else { throw .rootNotObject }
    do {
      return try decodeFields(ObjectReader(root, at: []), environment: environment)
    } catch {
      throw .field(error)
    }
  }

  private static func decodeFields(_ r: ObjectReader, environment env: ConfigEnvironment)
    throws(FieldError)
    -> IsoConfig
  {
    try r.rejectUnknown(allowing: [
      "data_dir", "vm", "ssh_port", "github", "setup", "claude", "codex", "antigravity", "proxy",
      "guest_env", "profiles", "post_start", "forward_ports", "updates", "apple_container",
      "workspace", "egress", "egress_filter", "limits", "security", "editor", "execution",
      "policy", "network", "computer_use", "coreai", "run",
    ])
    let defaultDataDir = HostPath(expanding: "~/.iso", home: env.home ?? ".")
    let dataDir = try r.defaulted("data_dir", defaultDataDir) { v, p throws(FieldError) in
      let raw = try Parse.string(v, p)
      return try Parse.domain(p) { () throws(ValidationError) in
        try HostPath.stateDirectory(expanding: raw, home: env.home)
      }
    }
    var revoked: [String] = []
    let preset: SecurityPreset? =
      try r.optional("security") { v, p throws(FieldError) in
        let s = try ObjectReader(v, at: p)
        try s.rejectUnknown(allowing: ["preset", "revoked_grant_ids"])
        revoked = try s.defaulted("revoked_grant_ids", []) { v, p throws(FieldError) in
          try Parse.array(v, p) { v, p throws(FieldError) in
            let id = try Parse.string(v, p)
            guard id.utf8.count == 16,
              id.utf8.allSatisfy({ (0x30...0x39).contains($0) || (0x61...0x66).contains($0) })
            else { throw FieldError(p, "expected a grant id as shown by `iso policy effective`") }
            return id
          }
        }
        if Set(revoked).count != revoked.count {
          throw FieldError(p + [.key("revoked_grant_ids")], "duplicate entries")
        }
        return try s.optional("preset") { v, p throws(FieldError) in
          try Parse.stringEnum(v, p, SecurityPreset.allCases)
        }
      } ?? nil
    // DEF-01: an unset preset means provider-only (no egress, proxy
    // required, staged returns); "networked" is an explicit relaxation.
    let presetDefaults = preset ?? .providerOnly
    let config = IsoConfig(
      dataDirectory: dataDir,
      vm: try r.defaulted("vm", .defaults, vm),
      sshPort: try r.defaulted("ssh_port", 22) { v, p throws(FieldError) in
        try Parse.nonZero(v, p, as: UInt16.self)
      },
      github: try r.optional("github", github),
      setup: try r.defaulted("setup", SetupConfig(promptForPAT: true)) { v, p throws(FieldError) in
        let s = try ObjectReader(v, at: p)
        return SetupConfig(promptForPAT: try s.defaulted("prompt_for_pat", true, Parse.bool))
      },
      claude: try agent(
        r, "claude", env: env, apiKeyVariable: "ANTHROPIC_API_KEY", mcp: .claude),
      codex: try agent(
        r, "codex", env: env, apiKeyVariable: "OPENAI_API_KEY", mcp: .codex),
      antigravity: try agent(
        r, "antigravity", env: env, apiKeyVariable: "GEMINI_API_KEY", mcp: .antigravity),
      codexAuth: try r.defaulted("codex", .apiKey) { v, p throws(FieldError) in
        try ObjectReader(v, at: p).defaulted("auth", .apiKey) { v, p throws(FieldError) in
          try Parse.stringEnum(v, p, [CodexAuthMode.apiKey, .chatgpt])
        }
      },
      proxy: try r.defaulted(
        "proxy",
        ProxyConfig(anthropic: nil, openai: nil, google: nil, mode: presetDefaults.proxyMode)
      ) { v, p throws(FieldError) in try proxy(v, p, defaultMode: presetDefaults.proxyMode) },
      guestEnvironment: try r.defaulted("guest_env", []) { v, p throws(FieldError) in
        let values = try Parse.map(v, p, Parse.string)
        var out: [GuestVariable] = []
        for key in values.keys.sorted(by: utf8Less) {
          out.append(
            GuestVariable(name: try Parse.envVarKey(key, p + [.key(key)]), value: values[key]!))
        }
        return out
      },
      profiles: try r.defaulted("profiles", [:]) { v, p throws(FieldError) in
        try Parse.map(v, p) { v, p throws(FieldError) in try profile(v, p, env: env) }
      },
      postStart: try r.optional("post_start", Parse.string),
      forwardPorts: try r.defaulted("forward_ports", []) { v, p throws(FieldError) in
        try Parse.array(v, p, portForward)
      },
      updates: try r.defaulted("updates", UpdateConfig(mode: .notify, checkIntervalHours: 24)) {
        v, p throws(FieldError) in
        let u = try ObjectReader(v, at: p)
        return UpdateConfig(
          mode: try u.defaulted("mode", .notify) { v, p throws(FieldError) in
            try Parse.stringEnum(v, p, [UpdateMode.off, .notify])
          },
          checkIntervalHours: try u.defaulted("check_interval_hours", 24) {
            v, p throws(FieldError) in
            try Parse.unsigned(v, p, as: UInt64.self)
          })
      },
      appleContainer: try r.defaulted("apple_container", AppleContainerConfig.defaults) {
        v, p throws(FieldError) in try appleContainer(v, p, env: env)
      },
      workspacePull: try r.defaulted(
        "workspace", WorkspacePullConfig(mode: presetDefaults.pullMode, limits: .defaults)
      ) { v, p throws(FieldError) in
        let w = try ObjectReader(v, at: p)
        try w.rejectUnknown(allowing: ["pull", "input"])
        return try w.defaulted(
          "pull", WorkspacePullConfig(mode: presetDefaults.pullMode, limits: .defaults)
        ) { v, p throws(FieldError) in try workspacePull(v, p, defaultMode: presetDefaults.pullMode)
        }
      },
      egress: try r.defaulted("egress", presetDefaults.egress) { v, p throws(FieldError) in
        try Parse.stringEnum(v, p, [EgressMode.open, .none, .filtered])
      },
      egressFilter: try egressFilter(r),
      limits: try r.defaulted("limits", .defaults) { v, p throws(FieldError) in
        let l = try ObjectReader(v, at: p)
        try l.rejectUnknown(allowing: ["session_ttl"])
        guard l.members["session_ttl"] != .null else {
          throw FieldError(
            l.child("session_ttl"),
            "session_ttl no longer accepts null — omit it for 8h, give a duration, or use \"unlimited\" for an ordinary local instance"
          )
        }
        // Omitted means the 8h baseline; "unlimited" is an explicit,
        // local-only choice (enrolled hosts and iso-ci stay finite).
        guard l.members["session_ttl"] != .string("unlimited") else {
          return LimitsConfig(sessionTTL: nil)
        }
        return LimitsConfig(
          sessionTTL: try l.defaulted("session_ttl", LimitsConfig.defaults.sessionTTL) {
            v, p throws(FieldError) in
            if case .string(let text) = v {
              return try Parse.domain(p) { () throws(ValidationError) in
                try SessionTTL(parsing: text)
              }
            }
            let seconds = try Parse.unsigned(v, p, as: UInt32.self)
            return try Parse.domain(p) { () throws(ValidationError) in
              try SessionTTL(seconds: seconds)
            }
          })
      },
      securityPreset: preset,
      editor: try r.defaulted("editor", .defaults, editor),
      execution: try r.defaulted("execution", .defaults, execution),
      policy: try policy(r),
      network: try r.defaulted("network", .defaults) { v, p throws(FieldError) in
        let n = try ObjectReader(v, at: p)
        try n.rejectUnknown(allowing: ["transport"])
        return NetworkConfig(
          transport: try n.defaulted("transport", NetworkConfig.defaults.transport) {
            v, p throws(FieldError) in
            try Parse.stringEnum(v, p, NetworkTransport.allCases)
          })
      },
      workspaceInput: try workspaceInput(r),
      revokedGrantIDs: revoked,
      computerUse: try r.defaulted("computer_use", .off, computerUse),
      coreAI: try r.defaulted("coreai", nil, coreAI),
      run: try r.defaulted("run", .defaults, run))
    try requirePolicyCombinations(config)
    if let conflict = config.transportConflict {
      throw FieldError([.key("network"), .key("transport")], conflict)
    }
    return config
  }

  static func run(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError)
    -> RunConfig
  {
    let r = try ObjectReader(value, at: path)
    try r.rejectUnknown(allowing: ["fanout"])
    return RunConfig(
      fanout: try r.defaulted("fanout", .defaults) { v, p throws(FieldError) in
        let f = try ObjectReader(v, at: p)
        try f.rejectUnknown(allowing: ["max", "reserve"])
        let defaults = FanoutConfig.defaults
        let max = try f.defaulted("max", defaults.max) { v, p throws(FieldError) in
          let value = try Parse.unsigned(v, p, as: UInt8.self)
          guard (2...FanoutConfig.maxCeiling).contains(value) else {
            throw FieldError(p, "expected 2 to \(FanoutConfig.maxCeiling)")
          }
          return value
        }
        let reserve = try f.defaulted("reserve", defaults.reserve) { v, p throws(FieldError) in
          let s = try ObjectReader(v, at: p)
          try s.rejectUnknown(allowing: ["mem_size_mib", "vcpu_count", "disk_gib"])
          let base = FanoutReserve.defaults
          return FanoutReserve(
            memoryMiB: try s.defaulted("mem_size_mib", base.memoryMiB) { v, p throws(FieldError) in
              try Parse.unsigned(v, p, as: UInt32.self)
            },
            vcpus: try s.defaulted("vcpu_count", base.vcpus) { v, p throws(FieldError) in
              try Parse.unsigned(v, p, as: UInt32.self)
            },
            diskGiB: try s.defaulted("disk_gib", base.diskGiB) { v, p throws(FieldError) in
              try Parse.unsigned(v, p, as: UInt32.self)
            })
        }
        return FanoutConfig(max: max, reserve: reserve)
      })
  }

  static func editor(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError)
    -> EditorConfig
  {
    let r = try ObjectReader(value, at: path)
    try r.rejectUnknown(allowing: ["security", "allow"])
    return EditorConfig(
      security: try r.defaulted("security", .sandboxed) { v, p throws(FieldError) in
        try Parse.stringEnum(v, p, EditorSecurity.allCases)
      },
      allow: try r.defaulted("allow", []) { v, p throws(FieldError) in
        try Parse.array(v, p) { v, p throws(FieldError) in
          try Parse.stringEnum(v, p, EditorHostCapability.allCases)
        }
      })
  }

  /// `workspace.input` (INPUT-01). Invalid or conflicting selectors and
  /// limits above the v1 ceilings are errors; no unlimited spelling.
  static func workspaceInput(_ root: ObjectReader) throws(FieldError) -> WorkspaceInputConfig {
    guard let workspace = root.members["workspace"] else { return .defaults }
    let w = try ObjectReader(workspace, at: root.child("workspace"))
    guard let value = w.members["input"] else { return .defaults }
    let path = w.child("input")
    let r = try ObjectReader(value, at: path)
    try r.rejectUnknown(allowing: ["mode", "paths", "exclude", "secret_allow", "limits"])
    func literal(_ v: JSONValue, _ p: [JSONPathComponent]) throws(FieldError) -> String {
      let text = try Parse.string(v, p)
      guard WorkspaceInputConfig.validSelector(text) else {
        throw FieldError(
          p, "expected a literal relative path without '..', '.', globs or a leading '/'")
      }
      return text
    }
    let mode = try r.defaulted("mode", WorkspaceInputConfig.Mode.tracked) {
      v, p throws(FieldError) in try Parse.stringEnum(v, p, [.tracked, .paths])
    }
    let selectors = try r.defaulted("paths", [WorkspaceInputConfig.Selector]()) {
      v, p throws(FieldError) in
      try Parse.array(v, p) { v, p throws(FieldError) in
        let s = try ObjectReader(v, at: p)
        try s.rejectUnknown(allowing: ["path", "recursive"])
        guard let raw = s.members["path"] else { throw FieldError(p, "missing field `path`") }
        let selected = try literal(raw, s.child("path"))
        let recursive = try s.defaulted("recursive", false, Parse.bool)
        if selected == "." && !recursive {
          throw FieldError(p, "\".\" selects the whole root only with \"recursive\": true")
        }
        return WorkspaceInputConfig.Selector(path: selected, recursive: recursive)
      }
    }
    if mode == .paths && selectors.isEmpty {
      throw FieldError(path + [.key("paths")], "mode \"paths\" needs at least one selection")
    }
    let exclude = try r.defaulted("exclude", [String]()) { v, p throws(FieldError) in
      try Parse.array(v, p, literal)
    }
    let secretAllow = try r.defaulted("secret_allow", [String]()) { v, p throws(FieldError) in
      try Parse.array(v, p, literal)
    }
    for (name, list) in [
      ("paths", selectors.map(\.path)), ("exclude", exclude), ("secret_allow", secretAllow),
    ]
    where Set(list).count != list.count {
      throw FieldError(path + [.key(name)], "duplicate entries")
    }
    if let both = secretAllow.first(where: exclude.contains) {
      throw FieldError(path + [.key("secret_allow")], "\(both) is also excluded")
    }
    let c = WorkspaceInputConfig.Limits.ceilings
    let limits = try r.defaulted("limits", c) { v, p throws(FieldError) in
      let l = try ObjectReader(v, at: p)
      try l.rejectUnknown(allowing: ["max_entries", "max_file_bytes", "max_total_bytes"])
      func bounded(_ key: String, _ ceiling: UInt64) throws(FieldError) -> UInt64 {
        let value = try l.defaulted(key, ceiling) { v, p throws(FieldError) in
          try Parse.nonZero(v, p, as: UInt64.self)
        }
        guard value <= ceiling else {
          throw FieldError(l.child(key), "at most \(ceiling) in workspace.input v1")
        }
        return value
      }
      return WorkspaceInputConfig.Limits(
        maxEntries: try bounded("max_entries", c.maxEntries),
        maxFileBytes: try bounded("max_file_bytes", c.maxFileBytes),
        maxTotalBytes: try bounded("max_total_bytes", c.maxTotalBytes))
    }
    return WorkspaceInputConfig(
      mode: mode, paths: selectors, exclude: exclude, secretAllow: secretAllow, limits: limits)
  }

  /// `computer_use`: `guest_frame_rate` only alongside `"guest_access": true`.
  static func computerUse(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError)
    -> ComputerUseConfig
  {
    let r = try ObjectReader(value, at: path)
    try r.rejectUnknown(allowing: ["guest_access", "guest_frame_rate"])
    let access = try r.defaulted("guest_access", false, Parse.bool)
    guard access else {
      if r.members["guest_frame_rate"] != nil {
        throw FieldError(r.child("guest_frame_rate"), "needs \"guest_access\": true")
      }
      return .off
    }
    let range = ComputerUseConfig.frameRates
    let rate = try r.defaulted("guest_frame_rate", ComputerUseConfig.defaultFrameRate) {
      v, p throws(FieldError) in
      let n = Int(try Parse.unsigned(v, p, as: UInt8.self))
      guard range.contains(n) else {
        throw FieldError(p, "must be \(range.lowerBound)-\(range.upperBound) frames per second")
      }
      return n
    }
    return ComputerUseConfig(guestFrameRate: rate)
  }

  /// `coreai`: non-empty, duplicate-free `accelerators` plus
  /// `acknowledge_reduced_host_security: true`; an empty object is off.
  static func coreAI(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError)
    -> CoreAIConfig?
  {
    let r = try ObjectReader(value, at: path)
    try r.rejectUnknown(allowing: ["accelerators", "acknowledge_reduced_host_security"])
    let acknowledged = try r.defaulted("acknowledge_reduced_host_security", false, Parse.bool)
    guard r.members["accelerators"] != nil else { return nil }
    let accelerators = try r.defaulted("accelerators", [CoreAIConfig.Accelerator]()) {
      v, p throws(FieldError) in
      let kinds = try Parse.array(v, p) { v, p throws(FieldError) in
        try Parse.stringEnum(v, p, CoreAIConfig.Accelerator.allCases)
      }
      guard !kinds.isEmpty else { throw FieldError(p, "needs at least one accelerator") }
      guard Set(kinds).count == kinds.count else { throw FieldError(p, "duplicate entries") }
      return kinds
    }
    guard acknowledged else {
      throw FieldError(
        r.child("acknowledge_reduced_host_security"),
        "needs \"acknowledge_reduced_host_security\": true")
    }
    return CoreAIConfig(accelerators: accelerators, acknowledged: true)
  }

  static func workspacePull(
    _ value: JSONValue, _ path: [JSONPathComponent], defaultMode: WorkspacePullMode = .direct
  ) throws(FieldError) -> WorkspacePullConfig {
    let r = try ObjectReader(value, at: path)
    try r.rejectUnknown(allowing: ["mode", "max_files", "max_bytes", "max_file_bytes"])
    let d = StageLimits.defaults
    return WorkspacePullConfig(
      mode: try r.defaulted("mode", defaultMode) { v, p throws(FieldError) in
        try Parse.stringEnum(v, p, [WorkspacePullMode.direct, .stage])
      },
      limits: StageLimits(
        maxFiles: try r.defaulted("max_files", d.maxFiles) { v, p throws(FieldError) in
          try Parse.nonZero(v, p, as: UInt64.self)
        },
        maxBytes: try r.defaulted("max_bytes", d.maxBytes, Parse.byteCount),
        maxFileBytes: try r.defaulted("max_file_bytes", d.maxFileBytes, Parse.byteCount)))
  }

  static func vm(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError) -> VMConfig {
    let r = try ObjectReader(value, at: path)
    try r.rejectUnknown(allowing: ["vcpu_count", "mem_size_mib", "template_size_gib"])
    let defaults = VMConfig.defaults
    return VMConfig(
      vcpuCount: try r.defaulted("vcpu_count", defaults.vcpuCount) { v, p throws(FieldError) in
        try Parse.nonZero(v, p, as: UInt8.self)
      },
      memory: try r.defaulted("mem_size_mib", defaults.memory) { v, p throws(FieldError) in
        let mib = MiB(try Parse.nonZero(v, p, as: UInt32.self))!
        return try Parse.domain(p) { () throws(ValidationError) in try VmMemory(mib) }
      },
      templateSize: try r.defaulted("template_size_gib", defaults.templateSize) {
        v, p throws(FieldError) in
        GiB(try Parse.nonZero(v, p, as: UInt32.self))!
      })
  }

  static func github(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError)
    -> GitHubAuth
  {
    func mode(_ name: String, entries: [RepoSlug: Secret<String>], skip: [RepoSlug])
      throws(FieldError)
      -> GitHubAuth
    {
      switch name {
      case "auto": return .auto
      case "env": return .env
      case "off": return .off
      case "pat": return .pat(PATConfig(entries: entries, skip: skip))
      default:
        throw FieldError(path, "unknown github mode '\(name)' (expected auto, env, off, or pat)")
      }
    }
    if case .string(let name) = value { return try mode(name, entries: [:], skip: []) }
    guard case .object = value else {
      throw FieldError(
        path, "expected a string (\"auto\" / \"env\" / \"off\" / \"pat\") or an object")
    }
    let r = try ObjectReader(value, at: path)
    let explicitMode = try r.optional("mode", Parse.string)
    let entries = try r.optional("pat") { v, p throws(FieldError) -> [RepoSlug: Secret<String>] in
      let raw = try Parse.map(v, p) { v, p throws(FieldError) in
        try ObjectReader(v, at: p).required("token", Parse.secret)
      }
      var out: [RepoSlug: Secret<String>] = [:]
      for (key, token) in raw {
        let slug = try Parse.domain(p + [.key(key)]) { () throws(ValidationError) in
          try RepoSlug(key)
        }
        out[slug] = token
      }
      return out
    }
    let skip = try r.optional("skip") { v, p throws(FieldError) in
      try Parse.array(v, p, Parse.repoSlug)
    }
    // Without `mode`, per-repo data implies "pat"; otherwise "off".
    let implied = (entries.map { !$0.isEmpty } ?? false) || skip != nil ? "pat" : "off"
    return try mode(explicitMode ?? implied, entries: entries ?? [:], skip: skip ?? [])
  }

  /// The agent CLI that registers an agent's MCP servers. Codex has stdio and
  /// streamable HTTP only (an `sse` entry would silently run as streamable
  /// HTTP), and it passes a variable through only under its own name (`env_vars`).
  /// Antigravity (`agy mcp add`) has stdio and streamable HTTP only, and takes
  /// environment values, not variable names, so `env` is refused.
  enum MCPRegistrar {
    case claude
    case codex
    case antigravity
  }

  static func agent(
    _ r: ObjectReader, _ key: String, env: ConfigEnvironment, apiKeyVariable: String,
    mcp: MCPRegistrar
  ) throws(FieldError) -> AgentConfig {
    // An absent section takes the key from the environment; a present
    // section without `api_key` does not (baseline serde default semantics).
    // Antigravity never does: a host GEMINI_API_KEY predates iso's support
    // for it, so it reaches a guest only when configured.
    guard let value = r.members[key] else {
      return AgentConfig(
        apiKey: mcp == .antigravity ? nil : env.variables[apiKeyVariable].map(Secret.init),
        envForward: [], marketplaces: [],
        plugins: [], mcpServers: [:], configDirectory: .disabled, localModel: nil)
    }
    let path = r.child(key)
    let a = try ObjectReader(value, at: path)
    if mcp == .antigravity {
      try a.rejectUnknown(allowing: ["api_key", "env_forward", "mcp_servers"])
    }
    return AgentConfig(
      apiKey: try a.optional("api_key", Parse.guestSecret),
      envForward: try a.defaulted("env_forward", []) { v, p throws(FieldError) in
        try Parse.array(v, p, Parse.envVarName)
      },
      marketplaces: expandMarketplaces(
        try a.defaulted("marketplaces", []) { v, p throws(FieldError) in
          try Parse.array(v, p, Parse.string)
        },
        env: env),
      plugins: try a.defaulted("plugins", []) { v, p throws(FieldError) in
        try Parse.array(v, p, Parse.string)
      },
      mcpServers: try a.defaulted("mcp_servers", [:]) { v, p throws(FieldError) in
        try Parse.map(v, p) { v, p throws(FieldError) in
          let server = try mcpServer(v, p)
          if mcp == .antigravity {
            switch server {
            case .sse:
              throw FieldError(
                p + [.key("type")],
                "\(key) cannot register an SSE MCP server (it supports stdio and streamable HTTP); use \"type\": \"http\" for a server that serves streamable HTTP"
              )
            case .stdio(_, _, let env) where !env.isEmpty:
              throw FieldError(
                p + [.key("env")],
                "\(key) does not pass host variables to an MCP server; remove `env` and forward the variable with env_forward"
              )
            case .stdio, .http: return server
            }
          }
          guard mcp == .codex else { return server }
          switch server {
          case .sse:
            throw FieldError(
              p + [.key("type")],
              "\(key) cannot register an SSE MCP server (it supports stdio and streamable HTTP); use \"type\": \"http\" for a server that serves streamable HTTP"
            )
          case .stdio(_, _, let env):
            let renames = env.filter { $0.key != $0.value }
            if let renamed = renames.sorted(by: { $0.key < $1.key }).first {
              throw FieldError(
                p + [.key("env"), .key(renamed.key.rawValue)],
                "\(key) passes a variable to an MCP server only under its own name; map \(renamed.key) to \(renamed.key) (not \(renamed.value)) and forward it with env_forward"
              )
            }
          case .http: break
          }
          return server
        }
      },
      // Host agent-home imports are off unless a root is named (IMPORT-01).
      configDirectory: try a.defaulted("config_dir", .disabled) { v, p throws(FieldError) in
        switch v {
        case .null:
          throw FieldError(
            p,
            "config_dir no longer accepts null — omit it or use false to import nothing, or name a directory"
          )
        case .bool(false): return .disabled
        case .bool(true):
          throw FieldError(p, "config_dir does not accept true — use a path string or false")
        case .string(let raw): return .custom(HostPath(expanding: raw, home: env.home))
        default: throw FieldError(p, "expected a path string or false, found \(v.typeName)")
        }
      },
      localModel: try a.optional("local_model", localModel))
  }

  /// Marketplace entries mix URLs, GitHub slugs and host paths; only entries
  /// that start with `~` are paths to expand.
  static func expandMarketplaces(_ entries: [String], env: ConfigEnvironment) -> [String] {
    entries.map { $0.hasPrefix("~") ? HostPath(expanding: $0, home: env.home).path : $0 }
  }

  static func localModel(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError)
    -> LocalModel
  {
    let r = try ObjectReader(value, at: path)
    let hostURL = try r.required("host_url", Parse.string)
    let model = try r.required("model", Parse.string)
    let token = try r.optional("auth_token", Parse.secret)
    return try Parse.domain(path) { () throws(ValidationError) in
      try LocalModel(hostURL: hostURL, model: model, authToken: token)
    }
  }

  static func mcpServer(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError)
    -> MCPServer
  {
    let r = try ObjectReader(value, at: path)
    let command = try r.optional("command", Parse.string)
    let args = try r.defaulted("args", []) { v, p throws(FieldError) in
      try Parse.array(v, p, Parse.string)
    }
    let transport = try r.optional("type", Parse.string)
    let url = try r.optional("url", Parse.string)
    let env = try r.defaulted("env", [:]) { v, p throws(FieldError) -> [EnvVarName: EnvVarName] in
      let raw = try Parse.map(v, p, Parse.envVarName)
      var out: [EnvVarName: EnvVarName] = [:]
      for (key, target) in raw { out[try Parse.envVarKey(key, p + [.key(key)])] = target }
      return out
    }
    let headers = try r.defaulted("headers", [:]) { v, p throws(FieldError) in
      try Parse.map(v, p, Parse.guestSecret)
    }
    switch transport {
    case nil, "stdio":
      guard url == nil else {
        throw FieldError(path, "stdio MCP server must not have a `url` field")
      }
      guard headers.isEmpty else {
        throw FieldError(path, "stdio MCP server must not have a `headers` field")
      }
      guard let command else { throw FieldError(r.child("command"), "missing required field") }
      return .stdio(command: command, args: args, env: env)
    case let kind? where kind == "http" || kind == "sse":
      guard command == nil else {
        throw FieldError(path, "\(kind) MCP server must not have a `command` field")
      }
      guard args.isEmpty else {
        throw FieldError(path, "\(kind) MCP server must not have an `args` field")
      }
      guard env.isEmpty else {
        throw FieldError(path, "\(kind) MCP server must not have an `env` field")
      }
      guard let url else { throw FieldError(r.child("url"), "missing required field") }
      guard let parsed = URL(string: url), parsed.scheme != nil else {
        throw FieldError(r.child("url"), "invalid url '\(url)'")
      }
      return kind == "http"
        ? .http(url: parsed, headers: headers) : .sse(url: parsed, headers: headers)
    case let other?:
      throw FieldError(
        r.child("type"), "unknown MCP server type '\(other)' (expected 'stdio', 'http', or 'sse')")
    }
  }

  static func proxy(
    _ value: JSONValue, _ path: [JSONPathComponent], defaultMode: ProxyMode = .auto
  ) throws(FieldError) -> ProxyConfig {
    let r = try ObjectReader(value, at: path)
    /// `schemes` lists what the provider accepts upstream; the first is the
    /// default. OpenAI is always Bearer, so `api_key` is refused here.
    func upstream(
      _ value: JSONValue, _ path: [JSONPathComponent], _ schemes: [ProxyAuthScheme]
    ) throws(FieldError) -> ProxyUpstream {
      let u = try ObjectReader(value, at: path)
      let raw = try u.required("credential", Parse.secret)
      if raw.expose().hasPrefix("vault:") {
        _ = try Parse.domain(u.child("credential")) { () throws(ValidationError) in
          try SecretName(String(raw.expose().dropFirst(6)))
        }
      }
      guard let credential = CredentialReference(raw.expose()) else {
        throw FieldError(
          u.child("credential"),
          "literal credentials are not accepted; run `iso proxy setup` to store the credential in the macOS Keychain, reference a `iso secrets` entry as `vault:<name>`, or write a `cmd:` reference to a command that prints it"
        )
      }
      return ProxyUpstream(
        credential: credential,
        auth: try u.defaulted("auth", schemes[0]) { v, p throws(FieldError) in
          try Parse.stringEnum(v, p, schemes)
        })
    }
    return ProxyConfig(
      anthropic: try r.optional("anthropic") { v, p throws(FieldError) in
        try upstream(v, p, [.apiKey, .bearer])
      },
      openai: try r.optional("openai") { v, p throws(FieldError) in
        try upstream(v, p, [.bearer])
      },
      google: try r.optional("google") { v, p throws(FieldError) in
        try upstream(v, p, [.googAPIKey])
      },
      mode: try r.defaulted("mode", defaultMode) { v, p throws(FieldError) in
        try Parse.stringEnum(v, p, [ProxyMode.auto, .required, .off])
      })
  }

  static func profile(_ value: JSONValue, _ path: [JSONPathComponent], env: ConfigEnvironment)
    throws(FieldError) -> CustomProfile
  {
    let r = try ObjectReader(value, at: path)
    let strings = { (v: JSONValue, p: [JSONPathComponent]) throws(FieldError) in
      try Parse.array(v, p, Parse.string)
    }
    return CustomProfile(
      aptPackages: try r.defaulted("apt_packages", [], strings),
      preInstall: try r.optional("pre_install", Parse.string),
      postInstall: try r.optional("post_install", Parse.string),
      marketplaces: expandMarketplaces(try r.defaulted("marketplaces", [], strings), env: env),
      plugins: try r.defaulted("plugins", [], strings))
  }

  /// `forward_ports` entry: a port number, a `"GUEST[:HOST]"` string, or an
  /// object `{ guest, host?, label? }` (unknown members ignored).
  static func portForward(_ value: JSONValue, _ path: [JSONPathComponent]) throws(FieldError)
    -> PortForward
  {
    switch value {
    case .number:
      let port = try Parse.nonZero(value, path, as: UInt16.self)
      return try Parse.domain(path) { () throws(ValidationError) in try PortForward(guest: port) }
    case .string(let spec):
      return try Parse.domain(path) { () throws(ValidationError) in try PortForward.parse(spec) }
    case .object:
      let r = try ObjectReader(value, at: path)
      let port = { (v: JSONValue, p: [JSONPathComponent]) throws(FieldError) in
        try Parse.nonZero(v, p, as: UInt16.self)
      }
      guard r.members["guest"] != nil else {
        throw FieldError(path, "forward_ports entry missing 'guest'")
      }
      let guest = try r.required("guest", port)
      let host = try r.defaulted("host", guest, port)
      let label = try r.defaulted("label", nil) { v, p throws(FieldError) -> String? in
        try Parse.string(v, p)
      }
      return try Parse.domain(path) { () throws(ValidationError) in
        try PortForward(guest: guest, host: host, label: label)
      }
    default:
      throw FieldError(
        path, "expected a port number, a 'GUEST[:HOST]' string, or a { guest, host, label } object")
    }
  }

  static let appleContainerKeys: Set<String> = [
    "binary", "builder", "kernel", "desktop_kernel", "probe_timeout_seconds",
    "operation_timeout_seconds",
    "create_timeout_seconds", "boot_timeout_seconds", "stop_timeout_seconds",
    "build_timeout_seconds",
  ]

  static func appleContainer(
    _ value: JSONValue, _ path: [JSONPathComponent], env: ConfigEnvironment
  )
    throws(FieldError) -> AppleContainerConfig
  {
    let r = try ObjectReader(value, at: path)
    try r.rejectUnknown(allowing: appleContainerKeys)
    let hostPath = { (v: JSONValue, p: [JSONPathComponent]) throws(FieldError) in
      HostPath(expanding: try Parse.string(v, p), home: env.home)
    }
    let d = AppleContainerConfig.defaults
    return AppleContainerConfig(
      binary: try r.optional("binary", hostPath),
      builder: try r.optional("builder", hostPath),
      kernel: try r.optional("kernel", hostPath),
      probeTimeout: try r.defaulted("probe_timeout_seconds", d.probeTimeout, Parse.timeout),
      operationTimeout: try r.defaulted(
        "operation_timeout_seconds", d.operationTimeout, Parse.timeout),
      createTimeout: try r.defaulted("create_timeout_seconds", d.createTimeout, Parse.timeout),
      bootTimeout: try r.defaulted("boot_timeout_seconds", d.bootTimeout, Parse.timeout),
      stopTimeout: try r.defaulted("stop_timeout_seconds", d.stopTimeout, Parse.timeout),
      buildTimeout: try r.defaulted("build_timeout_seconds", d.buildTimeout, Parse.timeout),
      desktopKernel: try r.optional("desktop_kernel", hostPath))
  }
}

enum ConfigDecodeFailure: Error {
  case rootNotObject
  case field(FieldError)
}

/// Byte-wise ordering, matching Rust `BTreeMap<String, _>` iteration.
func utf8Less(_ a: String, _ b: String) -> Bool { a.utf8.lexicographicallyPrecedes(b.utf8) }

extension AppleContainerConfig {
  package static let defaults = AppleContainerConfig(
    binary: nil, builder: nil, kernel: nil, probeTimeout: try! TimeoutSecs(10),
    operationTimeout: try! TimeoutSecs(60), createTimeout: try! TimeoutSecs(600),
    bootTimeout: try! TimeoutSecs(120), stopTimeout: try! TimeoutSecs(90),
    buildTimeout: try! TimeoutSecs(3600), desktopKernel: nil)
}
