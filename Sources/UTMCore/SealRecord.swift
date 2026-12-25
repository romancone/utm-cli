import Foundation

/// The guest's own record of the seal (/var/db/utm-base/seal.txt). The detached last phase of the seal appends
/// "sealed <item>" after each step that succeeded and "seal=complete <n> <time>" after the last one; the first
/// failed step ends it with "seal=failed: <reason>". A stopped machine alone says nothing about any of this.
public struct SealRecord: Equatable {
    public let lines: [String]
    public init(text: String) { lines = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init) }

    public enum Verdict: Equatable {
        case complete
        case failed(String)        // the guest reported a failed step
        case incomplete(String)    // items or the completion line are missing: interrupted, or never started
    }
    public func verdict(expecting items: [String]) -> Verdict {
        if let f = lines.first(where: { $0.hasPrefix("seal=failed") }) { return .failed(f) }
        let missing = items.filter { !lines.contains("sealed \($0)") }
        if !missing.isEmpty { return .incomplete("not confirmed: \(missing.joined(separator: ", "))") }
        let done = lines.contains { $0.range(of: "^seal=complete \(items.count) [0-9TZ:-]+$", options: .regularExpression) != nil }
        return done ? .complete : .incomplete("no completion line for \(items.count) items")
    }
    /// The items the guest script promises, read from the script itself so the two cannot drift apart.
    public static func items(inSealScript text: String) throws -> [String] {
        for line in text.split(separator: "\n") where line.hasPrefix("SEAL_ITEMS=\"") && line.hasSuffix("\"") {
            let items = line.dropFirst("SEAL_ITEMS=\"".count).dropLast().split(separator: " ").map(String.init)
            if !items.isEmpty { return items }
        }
        throw UTMError("the guest seal script names no SEAL_ITEMS")
    }
}
