import Foundation
import IsoCore

/// Renders a stage for review: a summary, one line per change, then text
/// diffs. Guest-derived strings pass through `neutralizeControls`; nothing here
/// runs a subprocess. Content is read descriptor-relative without following
/// links and must match the manifest's hashes, else the view is stale.
package struct StageReview {
  package let manifest: StageManifest
  let tree: String

  package init(_ selected: SelectedStage) {
    manifest = selected.manifest
    tree = selected.stage.tree
  }

  package init(manifest: StageManifest, tree: String) {
    self.manifest = manifest
    self.tree = tree
  }

  static let textLimit: UInt64 = 256 << 10
  static let lineLimit = 400
  static let maxDiffLines = 10_000

  /// Paths whose contents can make host tools run commands. Raw `.git`
  /// administration is never installed; the rest need named grants.
  static func conspicuous(_ path: String) -> String? {
    if ProtectedPaths.isReserved(path) { return "git administration is never installed" }
    return SensitivePaths.classify(path)
  }

  package func summary(instance: String) -> [String] {
    let counts = Dictionary(grouping: manifest.changes, by: \.operation).mapValues(\.count)
    var delta: Int64 = 0
    for change in manifest.changes {
      if case .file(let size, _, _) = change.new { delta += Int64(size) }
      if case .file(let size, _, _) = change.old { delta -= Int64(size) }
    }
    let create = if case .create = manifest.binding { " (will be created)" } else { "" }
    var lines = [
      "Stage \(manifest.id) of '\(instance)' -> \(neutralizeControls(manifest.destination))\(create)",
      "  \(counts[.add] ?? 0) added, \(counts[.modify] ?? 0) modified, \(counts[.typeChange] ?? 0) type changes; \(Self.signedBytes(delta)) (\(manifest.stagedEntries) entries staged)",
    ]
    for change in manifest.changes {
      let marker =
        switch change.operation {
        case .add: "A"
        case .modify: "M"
        case .typeChange: "T"
        }
      var line = "  \(marker) \(neutralizeControls(change.path))"
      switch change.new {
      case .directory: line += "/"
      case .symlink(let target): line += " -> \(neutralizeControls(target))"
      case .file(let size, _, let mode):
        line += " (\(size) B"
        if mode & 0o111 != 0 { line += ", executable" }
        line += ")"
      }
      if change.operation == .typeChange {
        line += " [\(change.old.kindName) -> \(change.new.kindName)]"
      }
      if let note = change.sensitive { line += "  ! withheld: \(note)" }
      lines.append(line)
    }
    if manifest.excludedCount > 0 {
      lines.append(
        "  \(manifest.excludedCount) git administration entries were received but are never installed"
      )
    }
    if !manifest.applicable {
      lines.append("This stage cannot be applied:")
      lines += manifest.issues.map { "  - \(neutralizeControls($0))" }
    } else if !manifest.sensitivePaths.isEmpty {
      lines.append(
        "Withheld until named: \(manifest.sensitivePaths.count) execution-sensitive path(s) apply only with --approve-sensitive for each."
      )
    }
    return lines
  }

  /// The command that applies this stage, naming every sensitive path it
  /// needs. Guest-named paths are neutralized for display, so a path with a
  /// control or format character shows as `?` rather than spoofing the hint.
  package func applyCommand(instance: String) -> String {
    neutralizeControls(
      (["iso pull \(instance) --apply --stage-id \(manifest.id)"]
        + manifest.sensitivePaths.map { "--approve-sensitive \(shellEscape($0))" })
        .joined(separator: " "))
  }

  /// Unified-style diffs for small UTF-8 text files. With `markOmitted`, every
  /// changed file whose diff is not shown gets an explicit line, so an approval never
  /// covers content silently. `stale` is set when content no longer matches.
  package func textDiffs(markOmitted: Bool = false) -> [String] {
    var stale = false
    return textDiffs(markOmitted: markOmitted, stale: &stale)
  }

  package func textDiffs(markOmitted: Bool, stale: inout Bool) -> [String] {
    var counts = LineCounts()
    return render(markOmitted: markOmitted, stale: &stale, counts: &counts)
  }

  /// Added and removed lines across the text diffs, counted from the edit
  /// scripts, so neither a truncated diff nor a content line starting `++`
  /// changes them.
  package func lineCounts() -> LineCounts {
    var stale = false
    var counts = LineCounts()
    _ = render(markOmitted: false, stale: &stale, counts: &counts)
    return counts
  }

  package struct LineCounts: Sendable, Equatable {
    package var added = 0
    package var removed = 0
    /// False when a changed file was not counted (binary, not UTF-8, too
    /// large, too many lines, or changed while read): the counts are then
    /// a lower bound.
    package var complete = true

    package init(added: Int = 0, removed: Int = 0, complete: Bool = true) {
      self.added = added
      self.removed = removed
      self.complete = complete
    }
  }

  func render(markOmitted: Bool, stale: inout Bool, counts: inout LineCounts) -> [String] {
    var lines: [String] = []
    let destinationView: StageDestinationView? =
      (try? ReturnDestination(path: manifest.destination, binding: manifest.binding).open())
      .map {
        StageDestinationView(
          ReturnDestination(path: manifest.destination, binding: manifest.binding), $0)
      }
    let stageRoot = open(tree, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    defer { if stageRoot >= 0 { close(stageRoot) } }
    if destinationView == nil || stageRoot < 0 { stale = true }
    for change in manifest.changes {
      guard case .file(let newSize, let newDigest, _) = change.new else { continue }
      var counted = false
      defer { if !counted { counts.complete = false } }
      let shown = neutralizeControls(change.path)
      let omitted =
        "(diff omitted for \(shown): binary, not UTF-8, or larger than \(Self.textLimit >> 10) KiB)"
      guard newSize <= Self.textLimit else {
        if markOmitted { lines.append(omitted) }
        continue
      }
      let old: [String]
      switch change.old {
      case .absent: old = []
      case .file(let size, let oldDigest, _) where size <= Self.textLimit:
        guard let view = destinationView,
          let read = try? view.read(change.path, limit: Int(Self.textLimit))
        else {
          stale = true
          continue
        }
        guard read.sha256 == oldDigest else {
          stale = true
          continue
        }
        guard let text = read.bytes.flatMap(Self.lines) else {
          if markOmitted { lines.append(omitted) }
          continue
        }
        old = text
      default:
        if markOmitted { lines.append(omitted) }
        continue
      }
      guard stageRoot >= 0,
        let read = Self.read(stageRoot, change.path, limit: Int(Self.textLimit))
      else {
        stale = true
        continue
      }
      guard read.sha256 == newDigest else {
        stale = true
        continue
      }
      guard let new = read.bytes.flatMap(Self.lines) else {
        if markOmitted { lines.append(omitted) }
        continue
      }
      lines.append("--- a/\(shown)")
      lines.append("+++ b/\(shown)")
      let diff = Self.diff(old: old, new: new)
      counts.added += diff.added
      counts.removed += diff.removed
      counted = diff.complete
      lines += diff.hunks
    }
    if stale {
      lines.append(
        "(this review is stale: the destination or stage changed while it was read; re-stage before applying)"
      )
    }
    return lines
  }

  /// Bytes (when at most `limit`) and the SHA-256 of `relative` below
  /// `root`, read without following links.
  static func read(_ root: Int32, _ relative: String, limit: Int) -> (
    bytes: [UInt8]?, sha256: String
  )? {
    var components = relative.split(separator: "/").map(String.init)
    guard let name = components.popLast(),
      let parent = try? StageApplier.openDirectory(root, components, label: "stage")
    else { return nil }
    defer { if parent != root { close(parent) } }
    let fd = openat(parent, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
      let digest = try? StageBuilder.sha256(fd: fd, path: relative)
    else { return nil }
    guard info.st_size <= limit, lseek(fd, 0, SEEK_SET) == 0,
      let bytes = try? StateStore.readBounded(fd, path: relative, limit: limit, tooLarge: "")
    else { return (nil, digest) }
    return (bytes, digest)
  }

  /// Split at every LF byte: `\r\n` is one `Character`, so a `Character`
  /// split would keep it inside a line and print an unmarked line.
  static func lines(_ bytes: [UInt8]) -> [String]? {
    guard !bytes.contains(0), String(validating: bytes, as: UTF8.self) != nil else { return nil }
    var lines = bytes.split(separator: 0x0A, omittingEmptySubsequences: false).map {
      String(decoding: $0, as: UTF8.self)
    }
    if lines.last == "" { lines.removeLast() }
    return lines
  }

  enum Line: Equatable {
    case same(String)
    case removed(String)
    case added(String)
  }

  /// One file's hunks and the lines its edit script adds and removes.
  struct Diff {
    var hunks: [String]
    var added = 0
    var removed = 0
    /// False when the diff was skipped and nothing was counted.
    var complete = true
  }

  static func hunks(old: [String], new: [String], context: Int = 3) -> [String] {
    diff(old: old, new: new, context: context).hunks
  }

  /// Myers edit script (`CollectionDifference`) rendered as hunks with three
  /// lines of context, capped at `lineLimit` output lines per file; the
  /// counts cover the whole script.
  static func diff(old: [String], new: [String], context: Int = 3) -> Diff {
    // Myers is O((N+M)·D): bound the work a guest-authored file can cause.
    guard old.count + new.count <= maxDiffLines else {
      return Diff(hunks: ["(diff skipped: more than \(maxDiffLines) lines)"], complete: false)
    }
    // Compared as bytes: `String` equality is canonical equivalence, which
    // would show `;` replaced by U+037E (or NFC by NFD) as unchanged.
    let difference = new.map { Array($0.utf8) }.difference(from: old.map { Array($0.utf8) })
    var removed = Set<Int>()
    var inserted = Set<Int>()
    for change in difference {
      switch change {
      case .remove(let offset, _, _): removed.insert(offset)
      case .insert(let offset, _, _): inserted.insert(offset)
      }
    }
    var script: [(line: Line, old: Int, new: Int)] = []
    var i = 0
    var j = 0
    while i < old.count || j < new.count {
      if i < old.count && removed.contains(i) {
        script.append((.removed(old[i]), i, j))
        i += 1
      } else if j < new.count && inserted.contains(j) {
        script.append((.added(new[j]), i, j))
        j += 1
      } else {
        script.append((.same(old[i]), i, j))
        i += 1
        j += 1
      }
    }
    let changed = script.indices.filter { if case .same = script[$0].line { false } else { true } }
    var result = Diff(hunks: [])
    for index in changed {
      if case .added = script[index].line { result.added += 1 } else { result.removed += 1 }
    }
    guard !changed.isEmpty else { return result }
    var output: [String] = []
    var start = changed[0]
    var index = 0
    while index < changed.count {
      var end = changed[index]
      while index + 1 < changed.count && changed[index + 1] - end <= 2 * context {
        index += 1
        end = changed[index]
      }
      let lower = max(start - context, 0)
      let upper = min(end + context, script.count - 1)
      output.append("@@ -\(script[lower].old + 1) +\(script[lower].new + 1) @@")
      for entry in script[lower...upper] {
        let text: String
        switch entry.line {
        case .same(let line): text = " " + line
        case .removed(let line): text = "-" + line
        case .added(let line): text = "+" + line
        }
        output.append(neutralizeControls(text))
      }
      index += 1
      if index < changed.count { start = changed[index] }
    }
    if output.count > lineLimit {
      let omitted = output.count - lineLimit
      output = Array(output.prefix(lineLimit)) + ["... \(omitted) more diff lines"]
    }
    result.hunks = output
    return result
  }

  static func signedBytes(_ delta: Int64) -> String {
    delta >= 0 ? "+\(delta) B" : "\(delta) B"
  }
}
