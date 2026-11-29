import Foundation
import Synchronization

/// RFC 3339 UTC timestamps from one shared formatter per format: building an
/// `ISO8601DateFormatter` costs tens of microseconds, and audit records and
/// diagnostics stamp every entry. The formatter is not `Sendable`, so each sits
/// behind a lock. `Date.ISO8601FormatStyle` truncates fractional seconds
/// where this formatter rounds, so it would change the recorded bytes.
private let internetFormatter = Mutex(formatter([.withInternetDateTime]))
private let fractionalFormatter = Mutex(
  formatter([.withInternetDateTime, .withFractionalSeconds]))

private func formatter(_ options: ISO8601DateFormatter.Options) -> ISO8601DateFormatter {
  let formatter = ISO8601DateFormatter()
  formatter.formatOptions = options
  return formatter
}

/// `2026-01-02T03:04:05Z`.
package func utcTimestamp(_ date: Date = Date()) -> String {
  internetFormatter.withLock { $0.string(from: date) }
}

/// `2026-01-02T03:04:05.678Z`.
func utcTimestampWithFraction(_ date: Date = Date()) -> String {
  fractionalFormatter.withLock { $0.string(from: date) }
}
