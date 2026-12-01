import Foundation
import SwiftSignalKit

/// Opt-in, in-memory diagnostics. Mutable state is accessed only through Atomic.
public final class IODiagnostics: @unchecked Sendable {
    public static let shared = IODiagnostics()

    public enum Category: String, Sendable {
        case badge
        case camera
        case proxy
    }

    public struct Snapshot: Equatable, Sendable {
        public let isEnabled: Bool
        public let lines: [String]
    }

    private let state = Atomic(value: Snapshot(isEnabled: false, lines: []))

    private init() {}

    public var snapshot: Snapshot {
        return self.state.with { $0 }
    }

    public func setEnabled(_ enabled: Bool) {
        let _ = self.state.modify { state in
            return Snapshot(isEnabled: enabled, lines: enabled ? state.lines : [])
        }
    }

    public func clear() {
        let _ = self.state.modify { Snapshot(isEnabled: $0.isEnabled, lines: []) }
    }

    /// Pass only diagnostics intended for display, such as a stage or aggregate counter.
    public func record(_ category: Category, _ event: @autoclosure () -> String) {
        guard self.state.with({ $0.isEnabled }) else { return }
        let message = event().prefix(160).split(whereSeparator: { $0.isNewline }).joined(separator: " ")
        guard !message.isEmpty else { return }
        let _ = self.state.modify { state in
            guard state.isEnabled else { return state }
            let line = "[\(category.rawValue)] \(message)"
            return Snapshot(isEnabled: true, lines: Array((state.lines + [line]).suffix(64)))
        }
    }
}
