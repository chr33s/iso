/// `iso run --fanout` session id: 12 lowercase hex characters, short enough
/// to embed in each branch's instance name.
package struct FanoutSessionID: Hashable, Sendable, CustomStringConvertible, Codable {
  package static let length = 12
  package let rawValue: String

  package init(_ raw: String) throws(ValidationError) {
    guard raw.utf8.count == Self.length,
      raw.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) })
    else {
      throw ValidationError("fan-out session id must be \(Self.length) lowercase hex characters")
    }
    rawValue = raw
  }

  package var description: String { rawValue }

  package init(from decoder: any Decoder) throws {
    let raw = try decoder.singleValueContainer().decode(String.self)
    do { try self.init(raw) } catch {
      throw DecodingError.dataCorrupted(
        .init(codingPath: decoder.codingPath, debugDescription: error.message))
    }
  }

  package func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(rawValue)
  }
}

/// A branch of a fan-out session, `1...16`.
package struct FanoutBranchIndex: Hashable, Comparable, Sendable, CustomStringConvertible, Codable {
  package static let maximum = 16
  package let value: Int

  package init(_ value: Int) throws(ValidationError) {
    guard (1...Self.maximum).contains(value) else {
      throw ValidationError("branch must be 1 to \(Self.maximum), got \(value)")
    }
    self.value = value
  }

  package var description: String { String(value) }
  package static func < (a: Self, b: Self) -> Bool { a.value < b.value }

  package init(from decoder: any Decoder) throws {
    let raw = try decoder.singleValueContainer().decode(Int.self)
    do { try self.init(raw) } catch {
      throw DecodingError.dataCorrupted(
        .init(codingPath: decoder.codingPath, debugDescription: error.message))
    }
  }

  package func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(value)
  }
}
