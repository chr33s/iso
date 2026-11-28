// Derived from trailofbits/coop.
// Modified by chr33s: ported/adapted for the Swift implementation.
// SPDX-License-Identifier: Apache-2.0

import IsoCore

/// Loud per-key translation report (Rust `devcontainer::Report`).
package struct DevcontainerReport: Sendable, Equatable, Encodable {
  package enum Status: String, Sendable, Equatable, Encodable {
    case applied
    case overridden
    case unsupported
    case invalid
  }

  package enum Source: String, Sendable, Equatable, Encodable {
    case cli
    case devcontainer

    var label: String {
      switch self {
      case .cli: "CLI"
      case .devcontainer: "devcontainer.json"
      }
    }
  }

  /// `key` is the dotted devcontainer path; `value` the effective value.
  package struct Entry: Sendable, Equatable, Encodable {
    package let key: String
    package let status: Status
    package let source: Source
    package let value: String
    package let note: String
  }

  package var entries: [Entry] = []
  package var sourcePath: String?
  /// Discovered files that lost to the winner (workspace first).
  package var ignoredPaths: [String] = []

  package init() {}

  package mutating func push(
    _ key: String, _ status: Status, _ source: Source, _ value: String, _ note: String = ""
  ) {
    entries.append(Entry(key: key, status: status, source: source, value: value, note: note))
  }

  /// Plain-text table for stderr. Cells are untrusted and precede a consent
  /// prompt: each stays on its own row (`tableCell`), so file content can
  /// neither forge a row nor push the real ones off the screen.
  package func render() -> String {
    var out = ""
    if let sourcePath { out += "devcontainer.json: \(displaySafe(sourcePath))\n" }
    for ignored in ignoredPaths {
      out += "  ignored: \(displaySafe(ignored)) (workspace's takes precedence)\n"
    }
    guard !entries.isEmpty else {
      out += "  (no recognised keys)\n"
      return out
    }
    let headers = ["Key", "Status", "Source", "Value", "Note"]
    let rows = entries.map {
      [
        tableCell($0.key), $0.status.rawValue, $0.source.label, tableCell($0.value),
        tableCell($0.note),
      ]
    }
    var widths = headers.map(\.unicodeScalars.count)
    for row in rows {
      for (index, cell) in row.enumerated() {
        widths[index] = max(widths[index], min(cell.unicodeScalars.count, tablePadLimit))
      }
    }
    func line(_ cells: [String]) {
      out += cells.enumerated().map { index, cell in
        let count = cell.unicodeScalars.count
        return count >= widths[index]
          ? cell : cell + String(repeating: " ", count: widths[index] - count)
      }.joined(separator: "  ")
      out += "\n"
    }
    line(headers)
    line(widths.map { String(repeating: "-", count: $0) })
    for row in rows { line(row) }
    return out
  }

  enum CodingKeys: String, CodingKey {
    case entries
    case sourcePath = "source_path"
    case ignoredPaths = "ignored_paths"
  }

  package func encode(to encoder: any Encoder) throws {
    var values = encoder.container(keyedBy: CodingKeys.self)
    try values.encode(entries, forKey: .entries)
    try values.encode(sourcePath, forKey: .sourcePath)
    try values.encode(ignoredPaths, forKey: .ignoredPaths)
  }

}

/// The longest table cell, in scalars; the rest is counted, not shown.
let tableCellLimit = 256
/// The widest a column is padded to: a longer cell overflows its own row
/// instead of filling every other row with spaces.
let tablePadLimit = 160

/// `displaySafe` for one table cell: line breaks and tabs become `?` too
/// (every Unicode line and paragraph separator included), and a long value
/// is cut with the number of scalars left out.
func tableCell(_ text: String) -> String {
  var out = String.UnicodeScalarView()
  var omitted = 0
  for scalar in displaySafe(text).unicodeScalars {
    guard out.count < tableCellLimit else {
      omitted += 1
      continue
    }
    let category = scalar.properties.generalCategory
    let breaks =
      scalar == "\n" || scalar == "\t" || category == .lineSeparator
      || category == .paragraphSeparator
    out.append(breaks ? "?" : scalar)
  }
  return omitted == 0 ? String(out) : String(out) + "… (+\(omitted))"
}

/// Replace control (other than newline and tab) and format characters so
/// file content cannot drive the terminal; unlike `sanitizeForDisplay` it
/// keeps surrounding whitespace.
func displaySafe(_ text: String) -> String {
  var out = String.UnicodeScalarView()
  for scalar in text.unicodeScalars {
    let category = scalar.properties.generalCategory
    let unsafe = (category == .control && scalar != "\n" && scalar != "\t") || category == .format
    out.append(unsafe ? "?" : scalar)
  }
  return String(out)
}
