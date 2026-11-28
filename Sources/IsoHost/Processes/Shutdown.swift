import Foundation
import IsoCore
import Synchronization

/// SIGINT/SIGTERM handling for long lifecycle operations: the first signal
/// sets a sticky flag instead of terminating so an interrupted create or boot
/// can clean up. Outside such a scope `ChildGroups` handlers apply.
package enum Shutdown {
  static let requested = Atomic<Bool>(false)

  /// The signals a scope turns into the flag.
  package enum Signals {
    case interruptOrTerminate
    /// SIGHUP as well. A closed terminal otherwise keeps its `ChildGroups`
    /// handling, which ends the children and iso at once; a scope takes it
    /// only when its cleanup must still run and does not need the terminal.
    case closedTerminalToo

    var numbers: [Int32] {
      switch self {
      case .interruptOrTerminate: [SIGINT, SIGTERM]
      case .closedTerminalToo: [SIGINT, SIGTERM, SIGHUP]
      }
    }
  }

  package static func install(_ signals: Signals = .interruptOrTerminate) -> Guard {
    let handler: @convention(c) (Int32) -> Void = { _ in
      Shutdown.requested.store(true, ordering: .relaxed)
    }
    return Guard(previous: signals.numbers.map { ($0, signal($0, handler)) })
  }

  package final class Guard: Sendable {
    let previous: [(Int32, sig_t?)]
    init(previous: [(Int32, sig_t?)]) { self.previous = previous }
    package func restore() {
      for (number, handler) in previous { signal(number, handler) }
    }
  }

  package static var isRequested: Bool { requested.load(ordering: .relaxed) }

  package static func check() throws(HostError) {
    if isRequested { throw HostError("Interrupted by signal — cleaning up") }
  }
}
