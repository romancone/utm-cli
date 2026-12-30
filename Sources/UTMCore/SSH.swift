import Foundation

/// What a command sent to a guest came to. A failed connection is never mistaken for an answer of the program.
public enum RemoteOutcome: Equatable {
    case exited(status: Int32, stdout: String, stderr: String)
    case transport(String)      // ssh itself failed: no connection, refused key, timeout, broken session
    public var succeeded: Bool { if case .exited(0, _, _) = self { return true }; return false }
    public var stdout: String { if case .exited(_, let o, _) = self { return o.trimmingCharacters(in: .whitespacesAndNewlines) }; return "" }
    public var output: String {
        switch self {
        case .exited(_, let o, let e): return (o + e).trimmingCharacters(in: .whitespacesAndNewlines)
        case .transport(let m): return m
        }
    }
    public var status: Int32? { if case .exited(let s, _, _) = self { return s }; return nil }
    public static func classify(_ r: ProcessResult) -> RemoteOutcome {
        // OpenSSH exits 255 for its own errors. Otherwise it passes the guest program's status on, 124 and 127
        // included, so those are transport failures only when ssh itself never started or was ended at its time limit.
        if r.status == 255 || r.local != nil { return .transport(r.err.isEmpty ? "ssh exited \(r.status)" : r.err) }
        return .exited(status: r.status, stdout: r.stdout, stderr: r.stderr)
    }
}

public enum ShellQuote {
    /// One argument for the guest's shell, in single quotes.
    public static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    public static func join(_ args: [String]) -> String { args.map(quote).joined(separator: " ") }
}

/// Key-only SSH to one guest. The host key of the guest is kept in a file of its own.
public struct GuestSSH {
    public let user: String, host: String, key: URL, knownHosts: URL
    public let port: Int
    public var acceptNewHostKey = true
    public let runner: CommandRunner
    public init(user: String, host: String, port: Int = 22, key: URL, knownHosts: URL, runner: CommandRunner) {
        self.user = user; self.host = host; self.port = port; self.key = key; self.knownHosts = knownHosts; self.runner = runner
    }
    /// One host-key file as OpenSSH's configuration parser reads it. The value of UserKnownHostsFile is a list
    /// split at spaces and expanded at "%", so the path goes in double quotes with its own quotes, backslashes and
    /// percent signs escaped. This is configuration syntax, not the shell's.
    public static func knownHostsOption(_ file: URL) -> String {
        let escaped = file.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "%", with: "%%")
        return "UserKnownHostsFile=\"\(escaped)\""
    }
    /// Options that ssh and scp both take. The port is not among them: the two spell it differently.
    var shared: [String] {
        ["-i", key.path, "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5",
         "-o", GuestSSH.knownHostsOption(knownHosts), "-o", "StrictHostKeyChecking=\(acceptNewHostKey ? "accept-new" : "yes")",
         "-o", "LogLevel=ERROR", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=6"]
    }
    /// The options of ssh for this guest.
    public var options: [String] { shared + (port == 22 ? [] : ["-p", String(port)]) }
    public var destination: String { "\(user)@\(host)" }
    /// Runs one command line in the guest's shell.
    public func run(_ command: String, input: Data? = nil, timeout: TimeInterval? = 120) -> RemoteOutcome {
        RemoteOutcome.classify(runner.run("/usr/bin/ssh", options + [destination, command], input: input, timeout: timeout))
    }
    /// The same, where anything but exit status 0 is an error that names the step.
    @discardableResult
    public func require(_ what: String, _ command: String, input: Data? = nil, timeout: TimeInterval? = 120) throws -> String {
        switch run(command, input: input, timeout: timeout) {
        case .exited(0, let o, _): return o.trimmingCharacters(in: .whitespacesAndNewlines)
        case .exited(let s, let o, let e): throw UTMError("\(what) failed in the guest (exit \(s)): \((e.isEmpty ? o : e).trimmingCharacters(in: .whitespacesAndNewlines))")
        case .transport(let m): throw UTMError("\(what): no SSH connection to the guest: \(m)")
        }
    }
    /// `sudo` with the password on standard input, followed by further input lines. Nothing secret is an argument.
    public func sudo(_ arguments: [String], password: String, moreInput: String = "", timeout: TimeInterval? = 300) -> RemoteOutcome {
        run("sudo -S -p '' " + ShellQuote.join(arguments), input: Data((password + "\n" + moreInput).utf8), timeout: timeout)
    }
    public func copy(_ local: URL, to remote: String, recursive: Bool = false) throws {
        let args = ["-q"] + (recursive ? ["-r"] : []) + shared + (port == 22 ? [] : ["-P", String(port)]) + [local.path, "\(destination):\(remote)"]
        try runner.require("copying \(local.lastPathComponent) to the guest", "/usr/bin/scp", args, timeout: 600)
    }
    public func reachable() -> Bool { run("true", timeout: 15).succeeded }
    /// Tries until the guest answers on SSH with this key.
    public func waitUntilReachable(seconds: Int, sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> Bool {
        let end = Date().addingTimeInterval(TimeInterval(seconds))
        repeat { if reachable() { return true }; sleep(2) } while Date() < end
        return false
    }
    public func hostKeyFingerprint() -> String? {
        let r = runner.run("/usr/bin/ssh-keygen", ["-lf", knownHosts.path])
        return r.ok ? r.out.split(separator: "\n").first.flatMap { $0.split(separator: " ").dropFirst().first }.map(String.init) : nil
    }
}

public enum Network {
    /// Whether a TCP port accepts a connection within the timeout.
    public static func portOpen(_ host: String, _ port: Int, timeout: Int = 3, runner: CommandRunner) -> Bool {
        runner.run("/usr/bin/nc", ["-z", "-G", String(timeout), host, String(port)], timeout: TimeInterval(timeout + 3)).ok
    }
    /// Whether this account can listen on a loopback port right now: nothing else holds it.
    public static func loopbackPortFree(_ port: Int) -> Bool {
        // Asked first, before this function binds the address itself: a listener on every address (0.0.0.0 or ::)
        // leaves 127.0.0.1 bindable, and a forward there would take that program's loopback traffic.
        guard !loopbackAccepts(port) else { return false }
        let s = socket(AF_INET, SOCK_STREAM, 0); guard s >= 0 else { return false }
        defer { close(s) }
        // As ssh binds its forwards: a port whose last listener has just closed is free, not held by its old connections.
        var yes: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(port).bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
    }
    /// Whether something accepts a connection to this Mac's loopback address on that port right now, over IPv4 or IPv6.
    public static func loopbackAccepts(_ port: Int) -> Bool {
        let c4 = socket(AF_INET, SOCK_STREAM, 0)
        if c4 >= 0 {
            defer { close(c4) }
            var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(port).bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
            if withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(c4, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0 { return true }
        }
        let c6 = socket(AF_INET6, SOCK_STREAM, 0)
        if c6 >= 0 {
            defer { close(c6) }
            var a = sockaddr_in6(); a.sin6_family = sa_family_t(AF_INET6); a.sin6_port = in_port_t(port).bigEndian; a.sin6_addr = in6addr_loopback
            if withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(c6, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }) == 0 { return true }
        }
        return false
    }
    public static func freeLoopbackPort(in range: ClosedRange<Int>, except taken: Set<Int> = []) -> Int? {
        range.first { !taken.contains($0) && loopbackPortFree($0) }
    }
}

/// A process this program started and may later stop. It is recognised by its identifier together with the time
/// it started, so an identifier that the system gave to another process afterwards is never signalled.
public struct OwnedProcess: Codable, Equatable {
    public let pid: Int32
    public let started: String      // `ps -o lstart=` of the process when it was recorded
    /// Whether `started` is in UTC. A record of an earlier version has no mark and holds the local time of its day.
    public var utc: Bool? = nil
    public init(pid: Int32, started: String, utc: Bool? = nil) { self.pid = pid; self.started = started; self.utc = utc }
    /// The start time as `ps` prints it. It is asked for in UTC: `ps` prints local time, and the same process
    /// would otherwise look like another one after a change of the time zone or of daylight saving time.
    public static func startTime(of pid: Int32, runner: CommandRunner, zone: String? = "UTC") -> String? {
        let r = runner.run("/bin/ps", ["-o", "lstart=", "-p", String(pid)], input: nil, timeout: nil, environment: zone.map { ["TZ": $0] }, directory: nil)
        return r.ok && !r.out.isEmpty ? r.out : nil
    }
    public static func record(pid: Int32, runner: CommandRunner) -> OwnedProcess? {
        startTime(of: pid, runner: runner).map { OwnedProcess(pid: pid, started: $0, utc: true) }
    }
    /// A marked record is compared in UTC only, an unmarked one in local time only: a time that happens to be
    /// equal in the other zone is another process.
    public func isAlive(runner: CommandRunner) -> Bool { OwnedProcess.startTime(of: pid, runner: runner, zone: utc == true ? "UTC" : nil) == started }
    /// Stops the process if it is still the one that was recorded. Returns whether a signal was sent.
    @discardableResult
    public func stop(runner: CommandRunner, signal: (Int32, Int32) -> Void = { _ = kill($0, $1) }) -> Bool {
        guard isAlive(runner: runner) else { return false }
        signal(pid, SIGTERM)
        return true
    }
}
