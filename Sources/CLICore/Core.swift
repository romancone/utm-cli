import Foundation

public struct CLIError: Error, CustomStringConvertible {
    public let message: String; public let code: Int32
    public init(_ message: String, code: Int32 = 1) { self.message = message; self.code = code }
    public var description: String { message }
}

public struct ProcessResult {
    public let status: Int32; public let stdout: String; public let stderr: String
    public var ok: Bool { status == 0 }
    public var out: String { stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
}

public enum Shell {
    /// Runs one program with an argument vector. No shell is involved, so no argument is ever interpreted.
    @discardableResult
    public static func run(_ executable: String, _ arguments: [String], input: Data? = nil, timeout: TimeInterval? = nil,
                           environment: [String: String]? = nil) -> ProcessResult {
        let p = Process(); p.executableURL = URL(fileURLWithPath: executable); p.arguments = arguments
        if let environment { p.environment = environment }
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out; p.standardError = err; p.standardInput = input == nil ? FileHandle.nullDevice : inp
        do { try p.run() } catch { return ProcessResult(status: 127, stdout: "", stderr: "cannot run \(executable): \(error.localizedDescription)") }
        var o = Data(), e = Data()
        let g = DispatchGroup()
        DispatchQueue.global().async(group: g) { o = out.fileHandleForReading.readDataToEndOfFile() }
        DispatchQueue.global().async(group: g) { e = err.fileHandleForReading.readDataToEndOfFile() }
        if let input { DispatchQueue.global().async { inp.fileHandleForWriting.write(input); try? inp.fileHandleForWriting.close() } }
        var timedOut = false
        if let timeout {
            let end = Date().addingTimeInterval(timeout)
            while p.isRunning && Date() < end { usleep(50_000) }
            if p.isRunning { timedOut = true; p.terminate(); usleep(500_000); if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
        }
        p.waitUntilExit(); g.wait()
        let so = String(decoding: o, as: UTF8.self), se = String(decoding: e, as: UTF8.self)
        return ProcessResult(status: timedOut ? 124 : p.terminationStatus, stdout: so, stderr: timedOut ? se + "\n[timed out after \(Int(timeout ?? 0)) s]" : se)
    }
    public static func run(_ executable: String, _ arguments: [String], input: String, timeout: TimeInterval? = nil) -> ProcessResult {
        run(executable, arguments, input: Data(input.utf8), timeout: timeout)
    }
    public static func which(_ name: String) -> String? {
        for d in (ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin").split(separator: ":") {
            let p = "\(d)/\(name)"; if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }
}

public enum Clock {
    public static func iso(_ d: Date = Date()) -> String { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f.string(from: d) }
    public static func parse(_ s: String) -> Date? { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f.date(from: s) }
    /// "30m", "2h", "7d" or an ISO 8601 time. Nothing else.
    public static func expiry(_ s: String, now: Date = Date()) -> Date? {
        if let d = parse(s) { return d }
        guard let unit = s.last, let n = Double(s.dropLast()), n > 0 else { return nil }
        switch unit { case "m": return now.addingTimeInterval(n * 60); case "h": return now.addingTimeInterval(n * 3600); case "d": return now.addingTimeInterval(n * 86400); default: return nil }
    }
    /// OpenSSH expiry-time in UTC, to the second: YYYYMMDDHHMMSSZ.
    public static func sshExpiry(_ d: Date) -> String { stamp(d, "yyyyMMddHHmmss") }
    /// The same to the minute, rounded up (YYYYMMDDHHMMZ): never earlier than the real expiry. Used for the copy of a
    /// key inside a guest, where the exact end is enforced from outside.
    public static func sshExpiryMinute(_ d: Date) -> String { stamp(Date(timeIntervalSince1970: (d.timeIntervalSince1970 / 60).rounded(.up) * 60), "yyyyMMddHHmm") }
    static func stamp(_ d: Date, _ format: String) -> String { let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = format; return f.string(from: d) + "Z" }
}

/// Where utm-cli keeps its own state. Nothing else on the Mac is written without an explicit command.
public struct Home {
    public let root: URL
    public init(_ root: URL? = nil) {
        if let root { self.root = root }
        else if let e = ProcessInfo.processInfo.environment["UTM_CLI_HOME"], !e.isEmpty { self.root = URL(fileURLWithPath: e) }
        else { self.root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".utm-cli") }
    }
    public var images: URL { root.appendingPathComponent("images.json") }
    public var instances: URL { root.appendingPathComponent("instances") }
    public var access: URL { root.appendingPathComponent("access") }
    public var models: URL { root.appendingPathComponent("models") }
    public func ensure(_ url: URL) throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
}

public enum Store {
    public static func read<T: Decodable>(_ type: T.Type, _ url: URL) -> T? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }
    /// Atomic replace, mode 600.
    public static func write<T: Encodable>(_ value: T, _ url: URL) throws {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try writeData(try e.encode(value) + Data("\n".utf8), url)
    }
    public static func writeData(_ data: Data, _ url: URL, mode: Int = 0o600) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UInt32.random(in: 0...UInt32.max))")
        guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: mode]) else { throw CLIError("cannot write \(tmp.path)") }
        guard rename(tmp.path, url.path) == 0 else { try? FileManager.default.removeItem(at: tmp); throw CLIError("cannot replace \(url.path)") }
    }
}

/// Command-line arguments: positionals, `--flag` and `--key value`.
public struct Args {
    public private(set) var positional: [String] = []
    public private(set) var options: [String: [String]] = [:]
    public private(set) var flags: Set<String> = []
    public init(_ argv: [String], flags known: Set<String> = []) throws {
        var i = 0
        while i < argv.count {
            let a = argv[i]
            if a == "--" { positional += argv[(i + 1)...]; break }
            if a.hasPrefix("--") {
                let k = String(a.dropFirst(2))
                if known.contains(k) { flags.insert(k) }
                else { guard i + 1 < argv.count else { throw CLIError("option \(a) needs a value", code: 2) }; options[k, default: []].append(argv[i + 1]); i += 1 }
            } else { positional.append(a) }
            i += 1
        }
    }
    public func option(_ k: String) -> String? { options[k]?.last }
    public func all(_ k: String) -> [String] { options[k] ?? [] }
    public func flag(_ k: String) -> Bool { flags.contains(k) }
    public func require(_ k: String) throws -> String { guard let v = option(k) else { throw CLIError("missing --\(k)", code: 2) }; return v }
    public func arg(_ i: Int, _ what: String) throws -> String { guard positional.count > i else { throw CLIError("missing \(what)", code: 2) }; return positional[i] }
}

public enum Names {
    /// Names that go into paths, UTM and SSH configuration: lower-case letters, digits and hyphens, 1 to 40 characters.
    public static func valid(_ s: String) -> Bool { s.range(of: "^[a-z0-9][a-z0-9-]{0,39}$", options: .regularExpression) != nil }
    public static func shortID(_ n: Int = 8) -> String { String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(n)) }
}
