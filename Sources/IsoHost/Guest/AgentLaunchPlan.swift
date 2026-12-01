import Foundation
import IsoConfiguration
import IsoCore

/// How an adapter runs without a terminal, for `iso run --fanout`. The
/// caller's arguments must carry the prompt.
package enum AgentHeadlessMode: Sendable, Equatable {
  /// The adapter puts these arguments first (`claude -p`, `codex exec`).
  case leading([String])
  /// A definition without a compiled adapter is headless only when it
  /// declares `launch.terminal: "never"`.
  case definitionTerminalNever
}

/// What a compiled adapter will do. Definitions select an entry; they do not
/// supply its code, credential destination, or broker routes.
package struct AgentAdapterContract: Sendable, Equatable {
  package static let contractVersion = 1
  package let id: AgentAdapterID
  package let contractVersion: Int
  /// Empty means the declared guest executable is used as given (`none`).
  package let logicalExecutables: Set<String>
  package let supportsAsk: Bool
  package let terminalModes: Set<AgentTerminalMode>
  /// Flags the adapter injects. A definition must not set them.
  package let managedFlags: Set<String>
  package let providerName: String?
  /// Nil: the adapter declares no headless mode, so fan-out refuses it.
  package var headless: AgentHeadlessMode? = nil

  package func manages(_ argument: String) -> Bool {
    managedFlags.contains(AgentDispatch.flagName(argument))
  }

  package static let none = AgentAdapterContract(
    id: .none, contractVersion: contractVersion, logicalExecutables: [], supportsAsk: false,
    terminalModes: Set(AgentTerminalMode.allCases), managedFlags: [], providerName: nil,
    headless: .definitionTerminalNever)
  package static let claude = AgentAdapterContract(
    id: .claude, contractVersion: contractVersion, logicalExecutables: ["claude"],
    supportsAsk: true, terminalModes: Set(AgentTerminalMode.allCases),
    managedFlags: ["--permission-mode", "--dangerously-skip-permissions"],
    providerName: "anthropic", headless: .leading(["-p"]))
  package static let codex = AgentAdapterContract(
    id: .codex, contractVersion: contractVersion, logicalExecutables: ["codex"],
    supportsAsk: true, terminalModes: Set(AgentTerminalMode.allCases),
    managedFlags: ["--dangerously-bypass-approvals-and-sandbox"], providerName: "openai",
    headless: .leading(["exec"]))
  package static let antigravity = AgentAdapterContract(
    id: .antigravity, contractVersion: contractVersion, logicalExecutables: ["agy"],
    supportsAsk: true, terminalModes: Set(AgentTerminalMode.allCases),
    managedFlags: [AntigravityChecks.bypassFlag], providerName: "google")
}

package enum AgentAdapterRegistry {
  package static func contract(_ id: AgentAdapterID) -> AgentAdapterContract? {
    switch id.rawValue {
    case AgentAdapterID.none.rawValue: AgentAdapterContract.none
    case AgentAdapterID.claude.rawValue: AgentAdapterContract.claude
    case AgentAdapterID.codex.rawValue: AgentAdapterContract.codex
    case AgentAdapterID.antigravity.rawValue: AgentAdapterContract.antigravity
    default: nil
    }
  }
}

package enum EnvironmentSelectionOrigin: String, Sendable, Equatable {
  case command = "cli"
  case definition
  case configurationDefault = "configuration-default"
}

package struct ResolvedAgentEnvironment: Sendable, Equatable {
  package let image: ImageName
  package let profiles: [String]
  package let origin: EnvironmentSelectionOrigin
}

/// Immutable plan built before side effects. It holds no credentials and no
/// caller passthrough arguments.
package struct AgentLaunchPlan: Sendable, Equatable {
  package let definition: AgentDefinition
  package let source: AgentDefinitionSource
  package let definitionHash: String
  package let adapter: AgentAdapterContract
  package let environment: ResolvedAgentEnvironment
  package let argv: [String]
  package let workingDirectory: GuestPath
  package let terminal: AgentTerminalMode
  package let defaults: [GuestEnvironmentDefault]
  package let networkHints: [ExactHostname]
  package let ask: Bool
  package var unresolved: [String]
}

package enum AgentLaunchPlanner {
  /// Local compatibility only. Does not resolve credentials, start a VM, or
  /// merge network hints into any allowlist.
  package static func plan(
    definition: AgentDefinition, source: AgentDefinitionSource, definitionHash: String,
    cliImage: ImageName?, cliProfiles: [String], ask: Bool
  ) throws -> AgentLaunchPlan {
    if cliImage != nil, !cliProfiles.isEmpty {
      throw HostError(
        "`--image` and `--profile` are mutually exclusive; profiles derive their own image name")
    }
    guard let adapter = AgentAdapterRegistry.contract(definition.authAdapter) else {
      throw HostError("unknown adapter '\(definition.authAdapter)'")
    }
    let logical = definition.launch.argv[0]
    if !adapter.logicalExecutables.isEmpty && !adapter.logicalExecutables.contains(logical) {
      throw HostError(
        "adapter '\(adapter.id)' does not accept executable '\(logical)' (expected \(adapter.logicalExecutables.sorted().joined(separator: ", ")))"
      )
    }
    if ask && !adapter.supportsAsk {
      throw HostError("adapter '\(adapter.id)' does not support --ask")
    }
    guard adapter.terminalModes.contains(definition.launch.terminal) else {
      throw HostError(
        "adapter '\(adapter.id)' does not support terminal mode '\(definition.launch.terminal.rawValue)'"
      )
    }
    for flag in definition.launch.argv where adapter.manages(flag) {
      throw HostError(
        "definition argv must not set adapter-managed flag \(flag); pass --ask or omit it")
    }
    let environment = try resolveEnvironment(
      definition: definition, cliImage: cliImage, cliProfiles: cliProfiles)
    var unresolved = [
      "guest executable presence",
      "runtime readiness",
    ]
    if environment.origin != .configurationDefault || environment.image != .default {
      unresolved.append("image preparation")
    }
    return AgentLaunchPlan(
      definition: definition, source: source, definitionHash: definitionHash, adapter: adapter,
      environment: environment, argv: definition.launch.argv,
      workingDirectory: definition.launch.workingDirectory, terminal: definition.launch.terminal,
      defaults: definition.launch.environment, networkHints: definition.networkHints, ask: ask,
      unresolved: unresolved)
  }

  package static func resolveEnvironment(
    definition: AgentDefinition, cliImage: ImageName?, cliProfiles: [String]
  ) throws -> ResolvedAgentEnvironment {
    if !cliProfiles.isEmpty {
      let names = Array(Set(cliProfiles)).sorted {
        $0.utf8.lexicographicallyPrecedes($1.utf8)
      }
      let image: ImageName
      do { image = try ImageName(names.joined(separator: "-")) } catch {
        throw ContextError(
          "Cannot derive an image name from profile list: \(names.joined(separator: ", "))",
          cause: error)
      }
      return ResolvedAgentEnvironment(image: image, profiles: names, origin: .command)
    }
    if let cliImage {
      return ResolvedAgentEnvironment(image: cliImage, profiles: [], origin: .command)
    }
    switch definition.environment {
    case .image(let image):
      return ResolvedAgentEnvironment(image: image, profiles: [], origin: .definition)
    case .profiles(let profiles):
      let names = Array(Set(profiles)).sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
      let image: ImageName
      do { image = try ImageName(names.joined(separator: "-")) } catch {
        throw ContextError(
          "Cannot derive an image name from profile list: \(names.joined(separator: ", "))",
          cause: error)
      }
      return ResolvedAgentEnvironment(image: image, profiles: names, origin: .definition)
    case nil:
      return ResolvedAgentEnvironment(image: .default, profiles: [], origin: .configurationDefault)
    }
  }
}

/// Guest argv a reviewed adapter will execute. Passthrough is appended here
/// and is not part of the stored plan.
package struct AgentInvocation: Sendable, Equatable {
  package let argv: [String]
  package let workingDirectory: GuestPath
  package let allocatePTY: Bool
  package let defaults: [GuestEnvironmentDefault]
}

package enum AgentDispatch {
  /// The option an argument names: `--flag=value` sets `--flag`, as the
  /// agent CLIs' parsers read it.
  static func flagName(_ argument: String) -> String {
    String(argument.prefix { $0 != "=" })
  }

  package static func invocation(
    plan: AgentLaunchPlan, passthrough: [String], guestUser: GuestUser, codexAccount: Bool,
    stdinIsTerminal: Bool, stdoutIsTerminal: Bool, headless: Bool = false
  ) throws -> AgentInvocation {
    guard plan.adapter.terminalModes.contains(plan.terminal) else {
      throw HostError(
        "adapter '\(plan.adapter.id)' does not support terminal mode '\(plan.terminal.rawValue)'")
    }
    var leading: [String] = []
    if headless {
      leading = try headlessArguments(plan, passthrough: passthrough)
    }
    let allocatePTY: Bool
    switch headless ? .never : plan.terminal {
    case .required:
      guard stdinIsTerminal && stdoutIsTerminal else {
        throw HostError("terminal mode 'required' needs a terminal on stdin and stdout")
      }
      allocatePTY = true
    case .never:
      allocatePTY = false
    case .auto:
      allocatePTY = stdinIsTerminal && stdoutIsTerminal
    }
    let defaults = Array(plan.argv.dropFirst())
    for flag in defaults + passthrough where plan.adapter.manages(flag) && plan.ask {
      throw HostError(
        "passthrough flag \(flag) conflicts with --ask on adapter '\(plan.adapter.id)'")
    }
    let binary: String
    var tail: [String]
    switch plan.adapter.id.rawValue {
    case AgentAdapterID.claude.rawValue:
      binary = guestUser.claudeBinary.rawValue
      tail = leading + defaults + passthrough
      if plan.ask {
        guard !tail.contains(where: { flagName($0) == "--permission-mode" }) else {
          throw HostError("passthrough flag --permission-mode conflicts with --ask")
        }
        tail = ["--permission-mode", "default"] + tail
      }
    case AgentAdapterID.codex.rawValue:
      let forwarded = defaults + passthrough
      let auth = ["login", "logout"].contains(forwarded.first ?? "")
      if !plan.ask && !auth
        && forwarded.contains(where: {
          flagName($0) == "--dangerously-bypass-approvals-and-sandbox"
        })
      {
        throw HostError(
          "passthrough flag --dangerously-bypass-approvals-and-sandbox conflicts with the adapter default"
        )
      }
      binary = (codexAccount ? GuestBinaries.codexAccount : GuestBinaries.codex).rawValue
      // `codex exec` takes the bypass flag after the subcommand.
      tail = leading + CodexChecks.launchArguments(ask: plan.ask, forwarded)
    case AgentAdapterID.antigravity.rawValue:
      binary = GuestBinaries.agy.rawValue
      tail = AntigravityChecks.launchArguments(ask: plan.ask, defaults + passthrough)
    case AgentAdapterID.none.rawValue:
      binary = plan.argv[0]
      tail = defaults + passthrough
    default:
      throw HostError("unknown adapter '\(plan.adapter.id)'")
    }
    return AgentInvocation(
      argv: [binary] + tail, workingDirectory: plan.workingDirectory, allocatePTY: allocatePTY,
      defaults: plan.defaults)
  }

  /// Why `plan` cannot run headless, or nil. Checked before any VM starts.
  package static func headlessRefusal(_ plan: AgentLaunchPlan, passthrough: [String]) -> String? {
    switch plan.adapter.headless {
    case nil:
      return
        "agent '\(plan.definition.id)' (adapter '\(plan.adapter.id)') declares no headless mode; fan-out runs agents without a terminal"
    case .definitionTerminalNever?:
      guard plan.terminal == .never else {
        return
          "agent '\(plan.definition.id)' must declare launch.terminal \"never\" to run headless"
      }
    case .leading?:
      break
    }
    if passthrough.isEmpty {
      return
        "fan-out needs a non-interactive prompt in the agent arguments after `--`"
    }
    return nil
  }

  static func headlessArguments(_ plan: AgentLaunchPlan, passthrough: [String]) throws -> [String] {
    if let refusal = headlessRefusal(plan, passthrough: passthrough) { throw HostError(refusal) }
    if case .leading(let arguments)? = plan.adapter.headless { return arguments }
    return []
  }
}
