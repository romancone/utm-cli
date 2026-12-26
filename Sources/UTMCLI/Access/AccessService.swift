import Foundation
import UTMCore
import StockUTM

/// `utm-cli access serve`: the control service, in the owner's login session. It runs the endpoint's SSH server
/// as a child, answers the gate and the owner's commands on a private socket, and keeps keys and streams in line
/// with the grants. It ends when it is told to or when its SSH server ends; nothing is left listening.
final class AccessService {
    let session = Session()
    let store: AccessStore
    let config: AccessConfig
    let controller: AccessController
    let started = Stamp.iso()
    var children: [Process] = []
    var signals: [DispatchSourceSignal] = []

    init() throws {
        store = AccessStore(session.data)
        guard let c = store.config() else { throw UTMError(.missingData, "remote access is not set up. Run: utm-cli access init --endpoint <address[:port]>") }
        config = c
        controller = AccessController(store: store, control: session.copies, gate: try plainPath(executablePath(), "utm-cli"), data: try plainPath(session.data.root.path, "the data folder"))
    }

    func log(_ text: String) {
        let line = Data("\(Stamp.iso()) \(text)\n".utf8)
        FileHandle.standardError.write(line)
        if let h = FileHandle(forWritingAtPath: store.log.path) { _ = try? h.seekToEnd(); try? h.write(contentsOf: line); try? h.close() }
        else { FileManager.default.createFile(atPath: store.log.path, contents: line, attributes: [.posixPermissions: 0o600]) }
    }

    func owner(_ request: [String: String], _ reply: (String) -> Void) -> Int32 {
        switch request["op"] {
        case "ping": reply("listening on \(config.listen):\(config.port) since \(started)")
        case "sync": for l in controller.sync(guestsNow: true) { reply(l) }
        case "sessions": for (fingerprint, times) in controller.sessions() { for t in times { reply("\(fingerprint)\t\(Stamp.iso(t))") } }
        // Asked from inside the service, so the answer is about this process's own permission to control UTM.
        case "utm": do { reply("UTM \(try session.utm.version()) answers the service") } catch { reply("\(error)"); return 1 }
        default: return 2
        }
        return 0
    }

    func stop(_ why: String) -> Never {
        log("stopping (\(why)): the SSH server, the listeners and every open connection are closed")
        controller.stop()
        for c in children where c.isRunning { c.terminate() }
        unlink(store.socket.path)
        exit(0)
    }

    func run() throws -> Never {
        // One service per data folder: the lock goes with this process, however it ends.
        let lock = open(store.directory.appendingPathComponent("serve.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw UTMError(.state, "the control service is already running for \(store.directory.path)") }
        signal(SIGPIPE, SIG_IGN)
        session.copies.log = { [unowned self] in self.log($0) }
        controller.log = { [unowned self] in self.log($0) }
        try Files.write(AccessPolicy.sshdConfig(config, store), to: store.sshdConfig)
        controller.sync()
        try session.runner.require("checking the SSH server's settings", "/usr/sbin/sshd", ["-t", "-f", store.sshdConfig.path])
        // The socket first: if it cannot be opened, no SSH server was started that would be left behind.
        try ControlSocket.serve(path: store.socket.path) { [unowned self] request, reply in
            guard let fingerprint = request["gate"] else { return self.owner(request, reply) }
            return self.controller.handle(fingerprint: fingerprint, command: request["command"] ?? "", client: request["client"] ?? "?", reply: reply)
        }
        // An SSH server left by a service that ended without stopping it still holds the port: it is ended first.
        // It is recognised by its recorded process and by running with this endpoint's settings file.
        let pidFile = store.directory.appendingPathComponent("sshd.pid")
        if let old = Files.text(pidFile).flatMap({ Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }),
           session.runner.run("/bin/ps", ["-o", "command=", "-p", String(old)]).out.contains("sshd") && session.runner.run("/bin/ps", ["-o", "command=", "-p", String(old)]).out.contains(store.sshdConfig.path) {
            log("an SSH server of an earlier run (process \(old)) still held the endpoint; it is ended")
            kill(old, SIGTERM)
            for _ in 0..<30 where kill(old, 0) == 0 { Thread.sleep(forTimeInterval: 0.1) }
        }
        if !Files.exists(store.sshdLog) { FileManager.default.createFile(atPath: store.sshdLog.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        let sshd = Process(), sshdLog = FileHandle(forWritingAtPath: store.sshdLog.path)
        _ = try? sshdLog?.seekToEnd()
        sshd.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd"); sshd.arguments = ["-D", "-e", "-f", store.sshdConfig.path]
        sshd.standardInput = FileHandle.nullDevice; sshd.standardOutput = FileHandle.nullDevice; sshd.standardError = sshdLog
        sshd.terminationHandler = { [unowned self] p in self.stop("the SSH server ended with status \(p.terminationStatus)") }
        try sshd.run()
        // Remote control needs the Mac awake; this holds only while the service runs.
        let awake = Process()
        awake.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate"); awake.arguments = ["-i", "-s", "-w", String(getpid())]
        try? awake.run()
        children = [sshd, awake]
        for s in [SIGTERM, SIGINT, SIGHUP] {
            signal(s, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: s, queue: .global())
            source.setEventHandler { [unowned self] in self.stop("signal \(s)") }
            source.resume(); signals.append(source)
        }
        log("control service started: SSH on \(config.listen):\(config.port), \(store.active().count) valid grant(s)")
        while true { Thread.sleep(forTimeInterval: 1); controller.sync() }
    }
}

/// A path that goes into a forced command, which the owner's shell reads: plain characters only.
func plainPath(_ path: String, _ what: String) throws -> String {
    guard path.range(of: "^/[A-Za-z0-9/._-]+\\z", options: .regularExpression) != nil else {
        throw UTMError(.invalidInput, "\(what) is at \(path); remote access needs a path of letters, digits, dots, underscores and hyphens")
    }
    return path
}

/// The forced command of every granted key. It hands the request to the owner's control service and prints the
/// answer. It runs nothing else: there is no shell behind it.
func gateCommand(_ argv: [String]) throws -> Never {
    let a = try Arguments(argv, options: ["data"], flags: [])
    let env = ProcessInfo.processInfo.environment
    let request = ["gate": a.positional.first ?? "", "command": env["SSH_ORIGINAL_COMMAND"] ?? "", "client": env["SSH_CONNECTION"]?.split(separator: " ").first.map(String.init) ?? "?"]
    let store = AccessStore(DataRoot(URL(fileURLWithPath: try a.required("data"))))
    guard let status = ControlSocket.call(path: store.socket.path, request, line: { print($0) }) else { print("unavailable: the owner's control service is not running"); exit(69) }
    exit(status)
}
