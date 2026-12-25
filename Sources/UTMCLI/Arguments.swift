import Foundation
import UTMCore

/// Command-line arguments: positionals, `--flag` and `--key value`. Unknown options are errors. An option in
/// `repeated` may be given several times; any other option only once.
struct Arguments {
    private(set) var positional: [String] = []
    private var values: [String: [String]] = [:]
    private var present: Set<String> = []
    init(_ argv: [String], options: Set<String>, flags: Set<String>, repeated: Set<String> = []) throws {
        var i = 0
        while i < argv.count {
            let a = argv[i]
            if a == "--" { positional += argv[(i + 1)...]; break }
            if a.hasPrefix("--") {
                let k = String(a.dropFirst(2))
                if flags.contains(k) { present.insert(k) }
                else if options.contains(k) || repeated.contains(k) {
                    guard i + 1 < argv.count else { throw UTMError("option \(a) needs a value", code: 2) }
                    guard repeated.contains(k) || values[k] == nil else { throw UTMError("option \(a) was given twice", code: 2) }
                    values[k, default: []].append(argv[i + 1]); i += 1
                } else { throw UTMError("unknown option: \(a)", code: 2) }
            } else { positional.append(a) }
            i += 1
        }
    }
    func value(_ k: String) -> String? { values[k]?.last }
    func all(_ k: String) -> [String] { values[k] ?? [] }
    func flag(_ k: String) -> Bool { present.contains(k) }
    func required(_ k: String) throws -> String {
        guard let v = value(k), !v.isEmpty else { throw UTMError("--\(k) is required", code: 2) }
        return v
    }
    func number(_ k: String) throws -> Int? {
        guard let v = value(k) else { return nil }
        guard let n = Int(v), n > 0 else { throw UTMError("--\(k) must be a positive number", code: 2) }
        return n
    }
}
