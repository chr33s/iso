import Foundation
import Testing

@testable import IsoCLI

@Test func runParsesAgentWorkspaceAndRefusesJSONWithoutDryRun() throws {
  let run = try #require(
    try IsoCommand.parseAsRoot([
      "run", "claude", "--workspace", ".", "--ask", "--", "--model", "opus",
    ])
      as? RunCommand)
  #expect(run.agent == "claude")
  #expect(run.ask)
  #expect(run.workspace == ".")
  #expect(run.args == ["--model", "opus"])
  #expect(throws: (any Error).self) { try IsoCommand.parseAsRoot(["run", "claude", "--json"]) }
  let preview = try #require(
    try IsoCommand.parseAsRoot(["run", "codex", "--dry-run", "--json", "--rm"]) as? RunCommand)
  #expect(preview.dryRun && preview.json && preview.remove)
  #expect(try IsoCommand.parseAsRoot(["agent", "list"]) is AgentListCommand)
  #expect(try IsoCommand.parseAsRoot(["images", "inspect", "default"]) is ImagesInspect)
  #expect(try IsoCommand.parseAsRoot(["images", "cache", "status"]) is ImagesCacheStatus)
}

@Test func followedLogsPrintCompleteLinesThenTheCheck() throws {
  let root = FileManager.default.temporaryDirectory.appending(
    path: "iso-follow-\(UUID().uuidString)"
  )
  .path
  try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(atPath: root) }
  let agent = root + "/agent.log"
  let check = root + "/check.log"
  var follower = LogFollower(agent: agent, check: check)
  try Data("one\ntw".utf8).write(to: URL(fileURLWithPath: agent))
  #expect(follower.poll(final: false) == ["one"])
  try Data("one\ntwo\n".utf8).write(to: URL(fileURLWithPath: agent))
  #expect(follower.poll(final: false) == ["two"])
  try Data("ok".utf8).write(to: URL(fileURLWithPath: check))
  #expect(follower.poll(final: false) == ["--- check ---"])
  #expect(follower.poll(final: true) == ["ok"])
  #expect(follower.poll(final: true).isEmpty)
}
