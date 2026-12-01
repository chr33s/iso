// Derived from trailofbits/coop.
// Modified by chr33s: ported/adapted for the Swift implementation.
// SPDX-License-Identifier: Apache-2.0

import Foundation
import IsoCore
import IsoPolicy

/// A host filesystem path from configuration with a leading `~` component
/// expanded at construction, so every path field is expanded on every load.
package struct HostPath: Hashable, Sendable, CustomStringConvertible {
  package let path: String

  package init(expanding raw: String, home: String?) {
    if let home, raw == "~" || raw.hasPrefix("~/") {
      let rest = raw.dropFirst().drop(while: { $0 == "/" })
      path = rest.isEmpty ? home : (home.hasSuffix("/") ? home + rest : home + "/" + rest)
    } else {
      path = raw
    }
  }

  package init(absolute path: String) { self.path = path }

  /// A directory iso keeps state in: absolute once `~` is expanded, so the
  /// state root never depends on the working directory (and `""` cannot
  /// put it under `/`).
  package static func stateDirectory(expanding raw: String, home: String?) throws(ValidationError)
    -> HostPath
  {
    let path = HostPath(expanding: raw, home: home)
    guard path.path.hasPrefix("/") else {
      throw ValidationError("must be an absolute path or start with ~/, got \(debugQuoted(raw))")
    }
    return path
  }

  package func appending(_ component: String) -> HostPath {
    HostPath(absolute: path.hasSuffix("/") ? path + component : path + "/" + component)
  }

  package var parent: HostPath? {
    let url = URL(fileURLWithPath: path)
    let parent = url.deletingLastPathComponent().path
    return parent == path ? nil : HostPath(absolute: parent)
  }

  package var description: String { path }
}

/// Host facts configuration loading may read. Injected so tests and fuzzing
/// never observe the developer's home directory or environment.
package struct ConfigEnvironment: Sendable {
  package var home: String?
  package var variables: [String: String]

  package init(home: String?, variables: [String: String]) {
    self.home = home
    self.variables = variables
  }

  package static var process: ConfigEnvironment {
    let variables = ProcessInfo.processInfo.environment
    let home = variables["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
    return ConfigEnvironment(home: home, variables: variables)
  }

  package static let empty = ConfigEnvironment(home: nil, variables: [:])
}

/// The validated, immutable configuration a command runs with (S-02).
/// Credential references are carried unresolved; nothing here executes them.
package struct IsoConfig: Sendable, Equatable {
  package let dataDirectory: HostPath
  package let vm: VMConfig
  package let sshPort: UInt16
  package let github: GitHubAuth?
  package let setup: SetupConfig
  package let claude: AgentConfig
  package let codex: AgentConfig
  /// `antigravity`: Google's Antigravity CLI (`agy`). Only `api_key`,
  /// `env_forward` and `mcp_servers` apply.
  package let antigravity: AgentConfig
  package let codexAuth: CodexAuthMode
  package let proxy: ProxyConfig
  /// Literal guest variables in byte order of name (Rust `BTreeMap` order).
  package let guestEnvironment: [GuestVariable]
  package let profiles: [String: CustomProfile]
  package let postStart: String?
  package let forwardPorts: [PortForward]
  package let updates: UpdateConfig
  package let appleContainer: AppleContainerConfig
  package let workspacePull: WorkspacePullConfig
  package let egress: EgressMode
  /// Empty unless `egress` is `filtered`.
  package let egressFilter: EgressFilter
  package let limits: LimitsConfig
  /// The preset whose defaults this configuration was decoded with.
  package let securityPreset: SecurityPreset?
  package let editor: EditorConfig
  package let execution: ExecutionConfig
  /// The compiled `policy` object; nil when absent. A running boot uses its
  /// stored snapshot, never this value (docs/design/iso-policy.md §5.2).
  package let policy: CompiledPolicy?
  package let network: NetworkConfig
  package let workspaceInput: WorkspaceInputConfig
  /// `security.revoked_grant_ids`: saved instance grants to withdraw, by the
  /// opaque IDs `iso policy effective` shows (POL-01).
  package let revokedGrantIDs: [String]
  package let computerUse: ComputerUseConfig
  /// `coreai`: paravirtualized Core AI accelerators for macOS guests; nil
  /// when off (docs/design/paravirtualized-coreai.md).
  package let coreAI: CoreAIConfig?
  /// `run`: settings for `iso run`, currently fan-out admission.
  package let run: RunConfig

  package init(
    dataDirectory: HostPath, vm: VMConfig, sshPort: UInt16, github: GitHubAuth?,
    setup: SetupConfig, claude: AgentConfig, codex: AgentConfig, antigravity: AgentConfig,
    codexAuth: CodexAuthMode, proxy: ProxyConfig, guestEnvironment: [GuestVariable],
    profiles: [String: CustomProfile],
    postStart: String?, forwardPorts: [PortForward], updates: UpdateConfig,
    appleContainer: AppleContainerConfig, workspacePull: WorkspacePullConfig, egress: EgressMode,
    egressFilter: EgressFilter, limits: LimitsConfig, securityPreset: SecurityPreset?,
    editor: EditorConfig, execution: ExecutionConfig = .defaults, policy: CompiledPolicy?,
    network: NetworkConfig = .defaults, workspaceInput: WorkspaceInputConfig = .defaults,
    revokedGrantIDs: [String] = [], computerUse: ComputerUseConfig = .off,
    coreAI: CoreAIConfig? = nil, run: RunConfig
  ) {
    self.run = run
    self.computerUse = computerUse
    self.coreAI = coreAI
    self.revokedGrantIDs = revokedGrantIDs
    self.workspaceInput = workspaceInput
    self.execution = execution
    self.policy = policy
    self.network = network
    self.dataDirectory = dataDirectory
    self.vm = vm
    self.sshPort = sshPort
    self.github = github
    self.setup = setup
    self.claude = claude
    self.codex = codex
    self.antigravity = antigravity
    self.codexAuth = codexAuth
    self.proxy = proxy
    self.guestEnvironment = guestEnvironment
    self.profiles = profiles
    self.postStart = postStart
    self.forwardPorts = forwardPorts
    self.updates = updates
    self.appleContainer = appleContainer
    self.workspacePull = workspacePull
    self.egress = egress
    self.egressFilter = egressFilter
    self.limits = limits
    self.securityPreset = securityPreset
    self.editor = editor
  }

  /// Subdirectory of `data_dir` owned by the Apple backend.
  package static let backendRoot = "backends/apple-container-v1"

  package var stateRoot: HostPath { dataDirectory.appending(Self.backendRoot) }
  package var imagesDirectory: HostPath { stateRoot.appending("images") }
  package var instancesDirectory: HostPath { stateRoot.appending("instances") }
  package var sshKeyPath: HostPath { stateRoot.appending("vm_key") }
}

package struct GuestVariable: Sendable, Equatable {
  package let name: EnvVarName
  package let value: String
}

package struct VMConfig: Sendable, Equatable {
  package let vcpuCount: UInt8
  package let memory: VmMemory
  package let templateSize: GiB

  package static let defaults = VMConfig(
    // 4096 MiB is a valid MiB and above VmMemory's 128 MiB minimum; 8 is a valid GiB.
    vcpuCount: 2, memory: try! VmMemory(MiB(4096)!), templateSize: GiB(8)!)
}

package struct SetupConfig: Sendable, Equatable {
  package let promptForPAT: Bool
}

package enum GitHubAuth: Sendable, Equatable {
  case auto
  case env
  case off
  case pat(PATConfig)

  package var modeName: String {
    switch self {
    case .auto: "auto"
    case .env: "env"
    case .off: "off"
    case .pat: "pat"
    }
  }
}

package struct PATConfig: Sendable, Equatable {
  /// Per-repo tokens: a literal or a `cmd:` reference, resolved on use.
  package let entries: [RepoSlug: Secret<String>]
  package let skip: [RepoSlug]
}

package enum ConfigDirectory: Sendable, Equatable {
  case `default`
  case custom(HostPath)
  case disabled
}

package enum MCPServer: Sendable, Equatable {
  case stdio(command: String, args: [String], env: [EnvVarName: EnvVarName])
  case http(url: URL, headers: [String: Secret<String>])
  case sse(url: URL, headers: [String: Secret<String>])
}

package struct LocalModel: Sendable, Equatable {
  package let hostURL: URL
  package let model: String
  package let authToken: Secret<String>?

  package static let authFallback = "iso-local"

  package init(hostURL: String, model: String, authToken: Secret<String>?) throws(ValidationError) {
    guard !model.trimmingUnicodeWhitespace().isEmpty else {
      throw ValidationError("local model 'model' must not be empty")
    }
    guard let url = URL(string: hostURL), let scheme = url.scheme?.lowercased() else {
      throw ValidationError("local model host_url '\(hostURL)' is not a valid URL")
    }
    guard scheme == "http" || scheme == "https" else {
      throw ValidationError("local model host_url '\(hostURL)' must use http or https")
    }
    guard let host = url.host(percentEncoded: true), !host.isEmpty else {
      throw ValidationError("local model host_url '\(hostURL)' has no host")
    }
    self.hostURL = url
    self.model = model
    self.authToken = authToken
  }
}

package struct AgentConfig: Sendable, Equatable {
  /// Configured key, or for an absent section the provider's environment
  /// variable (the baseline default). A `cmd:` value is resolved on use.
  package let apiKey: Secret<String>?
  package let envForward: [EnvVarName]
  package let marketplaces: [String]
  package let plugins: [String]
  package let mcpServers: [String: MCPServer]
  package let configDirectory: ConfigDirectory
  package let localModel: LocalModel?
}

package enum CodexAuthMode: String, Sendable, Equatable {
  case apiKey = "api_key"
  case chatgpt
}

package enum ProxyAuthScheme: String, Sendable, Equatable {
  case apiKey = "api_key"
  case bearer
  /// Gemini's `x-goog-api-key` header (Google only).
  case googAPIKey = "goog_api_key"

  /// The injection name in iso-proxy's startup document and guest_env.json.
  package var wireName: String {
    switch self {
    case .apiKey: "x_api_key"
    case .bearer: "bearer"
    case .googAPIKey: "x_goog_api_key"
    }
  }
}

package enum ProxyProvider: String, Sendable, CaseIterable, Codable {
  case anthropic
  case openai
  case google

  /// Guest variables carrying this provider's credential, with their
  /// injection scheme. The one table for withholding them from the guest
  /// (proxy or `required`) and routing stored secrets to the proxy.
  package var credentialVariables: [(name: String, auth: ProxyAuthScheme)] {
    switch self {
    case .anthropic:
      [
        ("ANTHROPIC_API_KEY", .apiKey), ("ANTHROPIC_AUTH_TOKEN", .bearer),
        ("CLAUDE_CODE_OAUTH_TOKEN", .bearer),
      ]
    case .openai: [("OPENAI_API_KEY", .bearer)]
    case .google: [("GEMINI_API_KEY", .googAPIKey)]
    }
  }

  package var recognizedVariables: [String] { credentialVariables.map(\.name) }

  /// The provider and scheme a credential variable routes to, if any.
  package static func route(forVariable name: String) -> (ProxyProvider, ProxyAuthScheme)? {
    for provider in allCases {
      if let entry = provider.credentialVariables.first(where: { $0.name == name }) {
        return (provider, entry.auth)
      }
    }
    return nil
  }
}

/// `proxy.mode` (selective-hardening spec §7.5).
package enum ProxyMode: String, Sendable, Equatable {
  /// A configured provider runs through its proxy; other providers use
  /// direct credential forwarding.
  case auto
  /// No recognized provider variable reaches the guest by any path, and a
  /// remote-model VM must have at least one provider proxy.
  case required
  /// No proxy starts; configured upstreams are ignored.
  case off
}

/// A provider credential reference: a `cmd:` command or `vault:<name>`;
/// literals are unrepresentable (C-04, embedded-secrets D-003).
package struct CredentialReference: Sendable, Equatable, CustomStringConvertible {
  /// The reference text (`cmd:…` or `vault:…`), never a secret itself.
  package let command: Secret<String>

  package init?(_ value: String) {
    guard value.hasPrefix("cmd:") || value.hasPrefix("vault:") else { return nil }
    command = Secret(value)
  }

  package var description: String {
    command.expose().hasPrefix("vault:") ? command.expose() : "cmd:<redacted>"
  }
}

package struct ProxyUpstream: Sendable, Equatable {
  package let credential: CredentialReference
  package let auth: ProxyAuthScheme
}

package struct ProxyConfig: Sendable, Equatable {
  package let anthropic: ProxyUpstream?
  package let openai: ProxyUpstream?
  package let google: ProxyUpstream?
  package let mode: ProxyMode

  package init(
    anthropic: ProxyUpstream?, openai: ProxyUpstream?, google: ProxyUpstream?,
    mode: ProxyMode = .auto
  ) {
    self.anthropic = anthropic
    self.openai = openai
    self.google = google
    self.mode = mode
  }

  /// Secret-store names the configured upstreams read (`vault:NAME`).
  package var storedCredentialNames: Set<SecretName> {
    Set(
      [anthropic, openai, google].compactMap {
        SecretName.vaultReference($0?.credential.command.expose() ?? "")
      })
  }

  package func upstream(for provider: ProxyProvider) -> ProxyUpstream? {
    switch provider {
    case .anthropic: anthropic
    case .openai: openai
    case .google: google
    }
  }
}

package struct CustomProfile: Sendable, Equatable {
  package let aptPackages: [String]
  package let preInstall: String?
  package let postInstall: String?
  package let marketplaces: [String]
  package let plugins: [String]
}

package enum UpdateMode: String, Sendable, Equatable {
  case off
  case notify
}

package struct UpdateConfig: Sendable, Equatable {
  package let mode: UpdateMode
  package let checkIntervalHours: UInt64
}

package struct AppleContainerConfig: Sendable, Equatable {
  package let binary: HostPath?
  package let builder: HostPath?
  package let kernel: HostPath?
  package let probeTimeout: TimeoutSecs
  package let operationTimeout: TimeoutSecs
  package let createTimeout: TimeoutSecs
  package let bootTimeout: TimeoutSecs
  package let stopTimeout: TimeoutSecs
  package let buildTimeout: TimeoutSecs
  /// Kernel for display boots (`desktop` profile). Declared last so the
  /// decoder reads it after the timeouts.
  package let desktopKernel: HostPath?
}

/// Guest network reach beyond the host (selective-hardening spec §6). Fixed
/// per instance when its sandbox is created.
package enum EgressMode: String, Sendable, Equatable, CaseIterable {
  /// NAT to the host's uplinks, as before.
  case open
  /// vmnet host mode: no route beyond the host, no DNS. SSH and iso's
  /// tunnels still work; the guest can still reach services on the host.
  case none
  /// Host-only VM plus a separate CONNECT companion. Not a credential
  /// control: provider keys still follow `proxy.mode`.
  case filtered

  /// `none` and `filtered` both use the runtime's host-only network.
  package var requiresHostOnlyNetwork: Bool { self != .open }
}

/// How a new instance's VM is connected (docs/design/brokered-network-isolation.md).
/// Fixed per instance when its sandbox is created.
package enum NetworkTransport: String, Sendable, Equatable, CaseIterable, Codable {
  /// One dedicated vmnet network device, shared or host-only by `egress`.
  case vmnet
  /// No network device: the host reaches the guest only through the
  /// runtime's fixed vsock SSH stream, and egress only through brokers.
  case brokered
}

package struct NetworkConfig: Sendable, Equatable {
  package let transport: NetworkTransport

  package init(transport: NetworkTransport) { self.transport = transport }

  /// DEF-01: brokered (NIC-less); vmnet is an explicit compatibility choice.
  package static let defaults = NetworkConfig(transport: .brokered)
}

/// Approved hosts for `egress: filtered` (exact or reviewed `*.<suffix>`).
/// Empty means none; agent-definition hints are not part of this set.
package struct EgressFilter: Sendable, Equatable {
  package static let maxHosts = 256
  package let allowedHosts: [HostRule]

  package init(allowedHosts: [HostRule]) {
    var seen: Set<String> = []
    var ordered: [HostRule] = []
    for host in allowedHosts where seen.insert(host.rawValue).inserted {
      ordered.append(host)
    }
    self.allowedHosts = ordered.sorted { $0.rawValue < $1.rawValue }
  }

  package static let empty = EgressFilter(allowedHosts: [])

  package func allowing(_ extra: [ExactHostname]) -> EgressFilter {
    EgressFilter(allowedHosts: allowedHosts + extra.map(HostRule.exact))
  }
}

/// `security.preset` (selective-hardening spec §10): defaults for the
/// hardening settings. A field written explicitly always wins.
package enum SecurityPreset: String, Sendable, Equatable, CaseIterable {
  /// An explicit relaxation: open egress, `proxy.mode` auto, direct pulls.
  /// Needs `network.transport` "vmnet".
  case networked
  /// No egress, provider credentials only through the proxy, staged pulls.
  case providerOnly = "provider-only"
  /// No egress, no provider proxy, staged pulls.
  case offline

  var egress: EgressMode { self == .networked ? .open : .none }
  var proxyMode: ProxyMode {
    switch self {
    case .networked: .auto
    case .providerOnly: .required
    case .offline: .off
    }
  }
  var pullMode: WorkspacePullMode { self == .networked ? .direct : .stage }
}

/// `computer_use` (docs/design/guest-driven-computer-use.md): guest display
/// access and frame rate.
package struct ComputerUseConfig: Sendable, Equatable {
  /// Frames per second the guest may take; nil when guest access is off.
  package let guestFrameRate: Int?

  package var guestAccess: Bool { guestFrameRate != nil }

  /// The runtime's `GuestCUProtocol.defaultFrameRate` and `frameRates`
  /// (iso-sandbox, a separate package).
  package static let defaultFrameRate = 4
  package static let frameRates = 1...10

  package init(guestFrameRate: Int?) { self.guestFrameRate = guestFrameRate }

  package static let off = ComputerUseConfig(guestFrameRate: nil)
}

/// `coreai` (docs/design/paravirtualized-coreai.md): accelerators for a new
/// macOS instance. Present only when enabled, which requires acknowledging
/// the host must run with AMFI relaxed.
package struct CoreAIConfig: Sendable, Equatable {
  package enum Accelerator: String, Sendable, CaseIterable {
    case gpu
    case neuralEngine = "neural_engine"
  }

  /// Non-empty, without repeats, in configured order.
  package let accelerators: [Accelerator]
  /// `acknowledge_reduced_host_security`: always true for an enabled value.
  package let acknowledged: Bool

  /// Nil unless `accelerators` is non-empty, unique and `acknowledged`.
  package init?(accelerators: [Accelerator], acknowledged: Bool) {
    guard !accelerators.isEmpty, Set(accelerators).count == accelerators.count, acknowledged
    else { return nil }
    self.accelerators = accelerators
    self.acknowledged = acknowledged
  }

  /// `gpu,neural_engine`, as the runtime's `macos create --coreai` takes it.
  package var runtimeArgument: String { accelerators.map(\.rawValue).joined(separator: ",") }
}

/// `limits` (selective-hardening spec §8).
package struct LimitsConfig: Sendable, Equatable {
  /// Each boot ends this long after it starts, enforced by the sandbox owner
  /// on the host clock. nil: no limit.
  package let sessionTTL: SessionTTL?

  package init(sessionTTL: SessionTTL?) { self.sessionTTL = sessionTTL }

  /// DEF-01: an 8h boot lifetime unless configured otherwise.
  package static let defaults = LimitsConfig(sessionTTL: .eightHours)
}

/// `run` (docs/configuration.md#run).
package struct RunConfig: Sendable, Equatable {
  package let fanout: FanoutConfig

  package init(fanout: FanoutConfig) { self.fanout = fanout }

  package static let defaults = RunConfig(fanout: .defaults)
}

/// `run.fanout`: limits for `iso run --fanout N`.
package struct FanoutConfig: Sendable, Equatable {
  /// The largest N accepted, in `2...maxCeiling`.
  package let max: UInt8
  /// Host capacity held back from fan-out admission.
  package let reserve: FanoutReserve

  package static let maxCeiling: UInt8 = 16

  package init(max: UInt8, reserve: FanoutReserve) {
    self.max = max
    self.reserve = reserve
  }

  package static let defaults = FanoutConfig(max: 4, reserve: .defaults)
}

/// `run.fanout.reserve`: memory, vCPUs and disk that admission leaves free.
package struct FanoutReserve: Sendable, Equatable {
  package let memoryMiB: UInt32
  package let vcpus: UInt32
  package let diskGiB: UInt32

  package init(memoryMiB: UInt32, vcpus: UInt32, diskGiB: UInt32) {
    self.memoryMiB = memoryMiB
    self.vcpus = vcpus
    self.diskGiB = diskGiB
  }

  package static let defaults = FanoutReserve(memoryMiB: 4096, vcpus: 2, diskGiB: 20)
}

/// `editor`: how `iso code`, `iso zed` and `iso editor` run the local editor.
package struct EditorConfig: Sendable, Equatable {
  package let security: EditorSecurity
  /// Sorted and unique; empty unless the user widened the sandbox.
  package let allow: [EditorHostCapability]

  package init(security: EditorSecurity, allow: [EditorHostCapability]) {
    self.security = security
    self.allow = Array(Set(allow)).sorted { $0.rawValue < $1.rawValue }
  }

  package static let defaults = EditorConfig(security: .sandboxed, allow: [])
}

package enum EditorSecurity: String, Sendable, Equatable, CaseIterable {
  /// A new, isolated editor instance under Seatbelt, supervised by iso.
  case sandboxed
  /// The editor's own CLI, which may reach an already running editor.
  case unsafe
}

/// A widening of the `sandboxed` profile; the guest gains it too.
package enum EditorHostCapability: String, Sendable, Equatable, Hashable, CaseIterable {
  /// Read and replace the host pasteboard.
  case clipboard
  /// HTTPS (port 443) to any destination.
  case internet
}

/// How `iso pull` returns guest files: straight into the destination
/// (`direct`, the historical behavior) or through a reviewed stage.
package enum WorkspacePullMode: String, Sendable, Equatable {
  case direct
  case stage
}

/// Hard budgets a stage must fit before it can be applied.
package struct StageLimits: Sendable, Equatable {
  /// Staged entries of any type.
  package let maxFiles: UInt64
  /// Total regular-file bytes.
  package let maxBytes: ByteCount
  /// Largest single regular file.
  package let maxFileBytes: ByteCount

  package init(maxFiles: UInt64, maxBytes: ByteCount, maxFileBytes: ByteCount) {
    self.maxFiles = maxFiles
    self.maxBytes = maxBytes
    self.maxFileBytes = maxFileBytes
  }

  package static let defaults = StageLimits(
    maxFiles: 50_000, maxBytes: ByteCount(bytes: 1 << 30)!,
    maxFileBytes: ByteCount(bytes: 256 << 20)!)
}

package struct WorkspacePullConfig: Sendable, Equatable {
  package let mode: WorkspacePullMode
  package let limits: StageLimits

  package init(mode: WorkspacePullMode, limits: StageLimits) {
    self.mode = mode
    self.limits = limits
  }

  package static let defaults = WorkspacePullConfig(mode: .direct, limits: .defaults)
}

extension IsoConfig {
  /// One command's CLI overrides of `vm`; the file is never rewritten.
  package func overridingVM(vcpus: UInt8?, memory: VmMemory?, templateSize: GiB?) -> IsoConfig {
    let vm = VMConfig(
      vcpuCount: vcpus ?? self.vm.vcpuCount, memory: memory ?? self.vm.memory,
      templateSize: templateSize ?? self.vm.templateSize)
    return IsoConfig(
      dataDirectory: dataDirectory, vm: vm,
      sshPort: sshPort,
      github: github, setup: setup, claude: claude, codex: codex, antigravity: antigravity,
      codexAuth: codexAuth,
      proxy: proxy,
      guestEnvironment: guestEnvironment, profiles: profiles, postStart: postStart,
      forwardPorts: forwardPorts,
      updates: updates, appleContainer: appleContainer, workspacePull: workspacePull,
      egress: egress, egressFilter: egressFilter, limits: limits, securityPreset: securityPreset,
      editor: editor, execution: execution, policy: policy, network: network,
      workspaceInput: workspaceInput, revokedGrantIDs: revokedGrantIDs, computerUse: computerUse,
      coreAI: coreAI, run: run)
  }

  /// Every agent's section, by configuration key. Checks that apply to all
  /// agents iterate this rather than naming each one.
  package var agents: [(key: String, config: AgentConfig)] {
    [("claude", claude), ("codex", codex), ("antigravity", antigravity)]
  }

  /// MCP servers whose headers are client-resolved values (HTTP/SSE servers
  /// with any header), which a remote guest must not receive. Sorted names.
  package var headeredMCPServerNames: [String] {
    func headered(_ servers: [String: MCPServer]) -> Set<String> {
      Set(
        servers.filter { _, server in
          switch server {
          case .stdio: false
          case .http(_, let headers), .sse(_, let headers): !headers.isEmpty
          }
        }.keys)
    }
    return agents.reduce(into: Set<String>()) { $0.formUnion(headered($1.config.mcpServers)) }
      .sorted()
  }

  /// This command's agents without header-bearing MCP servers (see
  /// ``headeredMCPServerNames``). Does not rewrite the config file.
  package func droppingHeaderedMCPServers() -> IsoConfig {
    func keep(_ servers: [String: MCPServer]) -> [String: MCPServer] {
      servers.filter { _, server in
        switch server {
        case .stdio: true
        case .http(_, let headers), .sse(_, let headers): headers.isEmpty
        }
      }
    }
    func agent(_ a: AgentConfig) -> AgentConfig {
      AgentConfig(
        apiKey: a.apiKey, envForward: a.envForward, marketplaces: a.marketplaces,
        plugins: a.plugins, mcpServers: keep(a.mcpServers), configDirectory: a.configDirectory,
        localModel: a.localModel)
    }
    return IsoConfig(
      dataDirectory: dataDirectory, vm: vm, sshPort: sshPort, github: github, setup: setup,
      claude: agent(claude), codex: agent(codex), antigravity: agent(antigravity),
      codexAuth: codexAuth, proxy: proxy,
      guestEnvironment: guestEnvironment, profiles: profiles, postStart: postStart,
      forwardPorts: forwardPorts, updates: updates, appleContainer: appleContainer,
      workspacePull: workspacePull, egress: egress, egressFilter: egressFilter, limits: limits,
      securityPreset: securityPreset, editor: editor, execution: execution, policy: policy,
      network: network, workspaceInput: workspaceInput, revokedGrantIDs: revokedGrantIDs,
      computerUse: computerUse, coreAI: coreAI, run: run)
  }

  /// Both agents with one more MCP server. Does not rewrite the config file.
  package func addingMCPServer(_ name: String, _ server: MCPServer) -> IsoConfig {
    func agent(_ a: AgentConfig) -> AgentConfig {
      var servers = a.mcpServers
      servers[name] = server
      return AgentConfig(
        apiKey: a.apiKey, envForward: a.envForward, marketplaces: a.marketplaces,
        plugins: a.plugins, mcpServers: servers, configDirectory: a.configDirectory,
        localModel: a.localModel)
    }
    return IsoConfig(
      dataDirectory: dataDirectory, vm: vm, sshPort: sshPort, github: github, setup: setup,
      claude: agent(claude), codex: agent(codex), antigravity: agent(antigravity),
      codexAuth: codexAuth, proxy: proxy,
      guestEnvironment: guestEnvironment, profiles: profiles, postStart: postStart,
      forwardPorts: forwardPorts, updates: updates, appleContainer: appleContainer,
      workspacePull: workspacePull, egress: egress, egressFilter: egressFilter, limits: limits,
      securityPreset: securityPreset, editor: editor, execution: execution, policy: policy,
      network: network, workspaceInput: workspaceInput, revokedGrantIDs: revokedGrantIDs,
      computerUse: computerUse, coreAI: coreAI, run: run)
  }

  /// This command's `proxy.mode` override. Does not rewrite the config file.
  package func overridingProxyMode(_ mode: ProxyMode) -> IsoConfig {
    IsoConfig(
      dataDirectory: dataDirectory, vm: vm, sshPort: sshPort, github: github, setup: setup,
      claude: claude, codex: codex, antigravity: antigravity,
      codexAuth: codexAuth,
      proxy: ProxyConfig(
        anthropic: proxy.anthropic, openai: proxy.openai, google: proxy.google, mode: mode),
      guestEnvironment: guestEnvironment, profiles: profiles, postStart: postStart,
      forwardPorts: forwardPorts, updates: updates, appleContainer: appleContainer,
      workspacePull: workspacePull, egress: egress, egressFilter: egressFilter, limits: limits,
      securityPreset: securityPreset, editor: editor, execution: execution, policy: policy,
      network: network, workspaceInput: workspaceInput, revokedGrantIDs: revokedGrantIDs,
      computerUse: computerUse, coreAI: coreAI, run: run)
  }

  /// The configuration under an instance's recorded transport.
  package func overridingTransport(_ transport: NetworkTransport) -> IsoConfig {
    IsoConfig(
      dataDirectory: dataDirectory, vm: vm, sshPort: sshPort, github: github, setup: setup,
      claude: claude, codex: codex, antigravity: antigravity,
      codexAuth: codexAuth, proxy: proxy,
      guestEnvironment: guestEnvironment, profiles: profiles, postStart: postStart,
      forwardPorts: forwardPorts, updates: updates, appleContainer: appleContainer,
      workspacePull: workspacePull, egress: egress, egressFilter: egressFilter, limits: limits,
      securityPreset: securityPreset, editor: editor, execution: execution, policy: policy,
      network: NetworkConfig(transport: transport), workspaceInput: workspaceInput,
      revokedGrantIDs: revokedGrantIDs, computerUse: computerUse, coreAI: coreAI, run: run)
  }

  /// Why `egress` cannot run over `network.transport`, or nil. Brokered has
  /// no route for unrestricted egress, so `open` would mean less than it says.
  package var transportConflict: String? {
    guard network.transport == .brokered, egress == .open else { return nil }
    return
      "egress \"open\" is invalid with network.transport \"brokered\" (the default): a brokered VM has no network device; use egress \"none\" or \"filtered\", or select \"network\": {\"transport\": \"vmnet\"} explicitly for open egress"
  }

  /// This command's egress override. Does not rewrite the config file.
  package func overridingEgress(_ mode: EgressMode, extraHosts: [ExactHostname] = []) -> IsoConfig {
    let filter = mode == .filtered ? egressFilter.allowing(extraHosts) : .empty
    return IsoConfig(
      dataDirectory: dataDirectory, vm: vm, sshPort: sshPort, github: github, setup: setup,
      claude: claude, codex: codex, antigravity: antigravity,
      codexAuth: codexAuth, proxy: proxy,
      guestEnvironment: guestEnvironment, profiles: profiles, postStart: postStart,
      forwardPorts: forwardPorts, updates: updates, appleContainer: appleContainer,
      workspacePull: workspacePull, egress: mode, egressFilter: filter, limits: limits,
      securityPreset: securityPreset, editor: editor, execution: execution, policy: policy,
      network: network, workspaceInput: workspaceInput, revokedGrantIDs: revokedGrantIDs,
      computerUse: computerUse, coreAI: coreAI, run: run)
  }
}

/// `workspace.input` v1 (INPUT-01): the trusted-host selection an outbound
/// snapshot is built from. Selectors are literal root-relative names.
package struct WorkspaceInputConfig: Sendable, Equatable {
  package enum Mode: String, Sendable, Equatable {
    /// Tracked working-tree files (read inertly from the Git index) plus
    /// the named untracked selections.
    case tracked
    /// Only the named selections.
    case paths
  }

  package struct Selector: Sendable, Equatable {
    package let path: String
    package let recursive: Bool

    package init(path: String, recursive: Bool) {
      self.path = path
      self.recursive = recursive
    }
  }

  package struct Limits: Sendable, Equatable {
    package let maxEntries: UInt64
    package let maxFileBytes: UInt64
    package let maxTotalBytes: UInt64

    /// The v1 ceilings; configuration may only lower them.
    package static let ceilings = Limits(
      maxEntries: 100_000, maxFileBytes: 1 << 30, maxTotalBytes: 4 << 30)

    package init(maxEntries: UInt64, maxFileBytes: UInt64, maxTotalBytes: UInt64) {
      self.maxEntries = maxEntries
      self.maxFileBytes = maxFileBytes
      self.maxTotalBytes = maxTotalBytes
    }
  }

  package let mode: Mode
  package let paths: [Selector]
  package let exclude: [String]
  package let secretAllow: [String]
  package let limits: Limits

  package init(
    mode: Mode, paths: [Selector], exclude: [String], secretAllow: [String], limits: Limits
  ) {
    self.mode = mode
    self.paths = paths
    self.exclude = exclude
    self.secretAllow = secretAllow
    self.limits = limits
  }

  package static let defaults = WorkspaceInputConfig(
    mode: .tracked, paths: [], exclude: [], secretAllow: [], limits: .ceilings)

  /// A literal, normalized, root-relative selector: no absolute path, `..`,
  /// empty/`.` component, control character or glob. `"."` alone is the root.
  package static func validSelector(_ path: String) -> Bool {
    if path == "." { return true }
    guard !path.isEmpty, !path.hasPrefix("/"), !path.hasSuffix("/"), path.utf8.count <= 4096,
      !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
    else { return false }
    return path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
      !$0.isEmpty && $0 != "." && $0 != ".."
    }
  }
}
