import Foundation

/// An error with the message a person reads and the exit status of the command.
public struct UTMError: Error, CustomStringConvertible, Equatable {
    public let message: String
    public let code: Int32
    public init(_ message: String, code: Int32 = 1) { self.message = message; self.code = code }
    public var description: String { message }
}

public struct ProcessResult: Equatable {
    /// Why this program, not the one it ran, produced the result: the program never started, or was ended at its time limit.
    public enum LocalFailure: Equatable { case notStarted, timedOut }
    public let status: Int32
    public let stdout: String
    public let stderr: String
    public let local: LocalFailure?
    public init(status: Int32, stdout: String = "", stderr: String = "", local: LocalFailure? = nil) { self.status = status; self.stdout = stdout; self.stderr = stderr; self.local = local }
    public var ok: Bool { status == 0 }
    public var out: String { stdout.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var err: String { stderr.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Runs one program with an argument vector. No shell is involved, so no argument is ever interpreted.
/// Everything the host does outside its own process goes through this, which is what the tests replace.
public protocol CommandRunner {
    func run(_ executable: String, _ arguments: [String], input: Data?, timeout: TimeInterval?, environment: [String: String]?, directory: String?) -> ProcessResult
}
public extension CommandRunner {
    @discardableResult
    func run(_ executable: String, _ arguments: [String], input: Data? = nil, timeout: TimeInterval? = nil) -> ProcessResult {
        run(executable, arguments, input: input, timeout: timeout, environment: nil, directory: nil)
    }
    /// The same, but a failure is an error that names the step.
    @discardableResult
    func require(_ what: String, _ executable: String, _ arguments: [String], input: Data? = nil, timeout: TimeInterval? = nil,
                 environment: [String: String]? = nil, directory: String? = nil) throws -> ProcessResult {
        let r = run(executable, arguments, input: input, timeout: timeout, environment: environment, directory: directory)
        guard r.ok else { throw UTMError("\(what) failed (exit \(r.status)): \(r.err.isEmpty ? r.out : r.err)") }
        return r
    }
}

public struct SystemRunner: CommandRunner {
    public init() {}
    public func run(_ executable: String, _ arguments: [String], input: Data?, timeout: TimeInterval?, environment: [String: String]?, directory: String?) -> ProcessResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = arguments
        if let environment { p.environment = environment }
        if let directory { p.currentDirectoryURL = URL(fileURLWithPath: directory) }
        // Output goes to two private files, not pipes: a pipe stays open as long as any other program started at
        // the same moment still holds its end, and reading it would wait for that program too.
        let fm = FileManager.default
        let capture = fm.temporaryDirectory.appendingPathComponent("utm-cli-run-\(UUID().uuidString)")
        guard (try? fm.createDirectory(at: capture, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])) != nil else {
            return ProcessResult(status: 127, stderr: "cannot create \(capture.path)", local: .notStarted)
        }
        defer { try? fm.removeItem(at: capture) }
        let outFile = capture.appendingPathComponent("out"), errFile = capture.appendingPathComponent("err")
        fm.createFile(atPath: outFile.path, contents: nil, attributes: [.posixPermissions: 0o600])
        fm.createFile(atPath: errFile.path, contents: nil, attributes: [.posixPermissions: 0o600])
        guard let out = FileHandle(forWritingAtPath: outFile.path), let err = FileHandle(forWritingAtPath: errFile.path) else {
            return ProcessResult(status: 127, stderr: "cannot write in \(capture.path)", local: .notStarted)
        }
        let inp = Pipe()
        p.standardOutput = out; p.standardError = err
        p.standardInput = input == nil ? FileHandle.nullDevice : inp
        // The end of the program is signalled by its termination handler. (waitUntilExit depends on the calling
        // thread's run loop and can wait for ever when several threads use it at once.)
        let ended = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in ended.signal() }
        do { try p.run() } catch { return ProcessResult(status: 127, stderr: "cannot run \(executable): \(error.localizedDescription)", local: .notStarted) }
        try? out.close(); try? err.close()
        if let input {
            try? inp.fileHandleForReading.close()
            DispatchQueue.global().async { try? inp.fileHandleForWriting.write(contentsOf: input); try? inp.fileHandleForWriting.close() }
        }
        var timedOut = false
        if let timeout {
            if ended.wait(timeout: .now() + timeout) == .timedOut {
                timedOut = true
                p.terminate()
                if ended.wait(timeout: .now() + 2) == .timedOut { kill(p.processIdentifier, SIGKILL); ended.wait() }
            }
        } else { ended.wait() }
        let so = String(decoding: (try? Data(contentsOf: outFile)) ?? Data(), as: UTF8.self)
        let se = String(decoding: (try? Data(contentsOf: errFile)) ?? Data(), as: UTF8.self)
        if timedOut { return ProcessResult(status: 124, stdout: so, stderr: se + "\n[timed out after \(Int(timeout ?? 0)) s]", local: .timedOut) }
        // A program ended by a signal is a failure, whatever status the system reports for it.
        if p.terminationReason == .uncaughtSignal { return ProcessResult(status: 128 + p.terminationStatus, stdout: so, stderr: se) }
        return ProcessResult(status: p.terminationStatus, stdout: so, stderr: se)
    }
}

/// Progress lines with the seconds since the start, on standard error and in a log file.
public final class StepLog {
    public let start = Date()
    public var logFile: URL?
    private var file: URL? { logFile }
    public var quiet = false
    public init(file: URL? = nil) { self.logFile = file }
    public var seconds: Int { Int(Date().timeIntervalSince(start)) }
    public func step(_ text: String) {
        let line = "[\(seconds)s] \(text)\n"
        if !quiet { FileHandle.standardError.write(Data(line.utf8)) }
        guard let file else { return }
        if let h = try? FileHandle(forWritingTo: file) { defer { try? h.close() }; _ = try? h.seekToEnd(); try? h.write(contentsOf: Data(line.utf8)) }
        else { try? Data(line.utf8).write(to: file) }
    }
    public func note(_ text: String) { if !quiet { FileHandle.standardError.write(Data((text + "\n").utf8)) } }
}

public enum Files {
    static let fm = FileManager.default
    /// Atomic replace with the given mode.
    public static func write(_ data: Data, to url: URL, mode: Int = 0o600) throws {
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(getpid()).\(UInt32.random(in: 0...UInt32.max))")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: mode]) else { throw UTMError("cannot write \(tmp.path)") }
        guard rename(tmp.path, url.path) == 0 else { try? fm.removeItem(at: tmp); throw UTMError("cannot replace \(url.path)") }
    }
    public static func write(_ text: String, to url: URL, mode: Int = 0o600) throws { try write(Data(text.utf8), to: url, mode: mode) }
    public static func writeJSON<T: Encodable>(_ value: T, to url: URL, mode: Int = 0o600) throws {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try write(try e.encode(value) + Data("\n".utf8), to: url, mode: mode)
    }
    public static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
    }
    public static func text(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }
    public static func exists(_ url: URL) -> Bool { fm.fileExists(atPath: url.path) }
    public static func isDirectory(_ url: URL) -> Bool { var d: ObjCBool = false; return fm.fileExists(atPath: url.path, isDirectory: &d) && d.boolValue }
    public static func makeDirectory(_ url: URL, mode: Int = 0o700) throws {
        try fm.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: mode])
    }
    /// Every regular file below a folder, as paths relative to it, sorted bytewise.
    public static func regularFiles(below root: URL) throws -> [String] {
        guard let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey], options: []) else { throw UTMError("cannot read \(root.path)") }
        var out: [String] = []
        let base = root.resolvingSymlinksInPath().path
        for case let u as URL in e where (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
            out.append(String(u.resolvingSymlinksInPath().path.dropFirst(base.count + 1)))
        }
        return out.sorted { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }
    }
    /// Makes a tree writable for its owner (so it can be removed) or read-only for everyone.
    public static func setWritable(_ root: URL, _ writable: Bool) {
        var all = [root]
        if let e = fm.enumerator(at: root, includingPropertiesForKeys: nil) { for case let u as URL in e { all.append(u) } }
        for u in all {
            guard let mode = (try? fm.attributesOfItem(atPath: u.path))?[.posixPermissions] as? Int else { continue }
            try? fm.setAttributes([.posixPermissions: writable ? (mode | 0o200) : (mode & ~0o222)], ofItemAtPath: u.path)
        }
    }
}

public enum Stamp {
    public static func iso(_ d: Date = Date()) -> String { let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f.string(from: d) }
    /// 20261223T101500Z
    public static func compact(_ d: Date = Date()) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f.string(from: d)
    }
}

/// Command-line arguments: positionals, `--flag` and `--key value`. Unknown options are errors.
public struct Arguments {
    public private(set) var positional: [String] = []
    private var values: [String: String] = [:]
    private var present: Set<String> = []
    public init(_ argv: [String], options: Set<String>, flags: Set<String>) throws {
        var i = 0
        while i < argv.count {
            let a = argv[i]
            if a == "--" { positional += argv[(i + 1)...]; break }
            if a.hasPrefix("--") {
                let k = String(a.dropFirst(2))
                if flags.contains(k) { present.insert(k) }
                else if options.contains(k) {
                    guard i + 1 < argv.count else { throw UTMError("option \(a) needs a value", code: 2) }
                    values[k] = argv[i + 1]; i += 1
                } else { throw UTMError("unknown option: \(a)", code: 2) }
            } else { positional.append(a) }
            i += 1
        }
    }
    public func value(_ k: String) -> String? { values[k] }
    public func flag(_ k: String) -> Bool { present.contains(k) }
    public func required(_ k: String) throws -> String {
        guard let v = values[k], !v.isEmpty else { throw UTMError("--\(k) is required", code: 2) }
        return v
    }
}
