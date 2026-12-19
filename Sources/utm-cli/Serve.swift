import Foundation
import CLICore
import Recipes
import StockUTM
import GuestAccess
import AccessControl

func selfPath() -> String { URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0]).resolvingSymlinksInPath().path }

/// Brings one guest's granted keys in line with the grants: the single place that writes them. It runs only after
/// the guest has said that this boot's own provisioning is finished, and it replaces the whole file in one step.
struct Reconciler {
    let manager: InstanceManager
    let store: GrantStore
    /// Returns the applied state "bootID:digest", or nil with a reason when the guest is not there or not ready.
    func apply(_ i: Instance, now: Date = Date()) -> (state: String?, detail: String) {
        guard manager.status(i) == "started" else { return (nil, "not started") }
        guard let p = try? manager.profile(i), let c = try? manager.ssh(i), c.hasPinnedKey else { return (nil, "no pinned guest key yet") }
        let r = manager.readiness(c, p)
        guard r.ready else { return (nil, "guest not ready: \(r.line)") }
        let content = Policy.guestKeys(store.all(), instanceID: i.id, desktopPort: p.desktopPort, apiPort: p.apiPort, nologin: "/usr/sbin/nologin", now: now)
        let want = PackageDigest.sha256(content)
        let have = InstanceManager.fields(r.line)["grants_sha256"] ?? ""
        if have == want { return ("\(r.bootID):\(want)", "in place") }
        let a = c.run("\(p.grants) apply", input: content, timeout: 30)
        let f = InstanceManager.fields(a.out)
        guard a.ok, f["grants_sha256"] == want, f["boot_id"] == r.bootID else { return (nil, "guest refused the grants: \(a.out) \(a.stderr.trimmingCharacters(in: .whitespacesAndNewlines))") }
        return ("\(r.bootID):\(want)", "applied \(f["grants"] ?? "?") key(s)")
    }
}

final class ControlService {
    let paths = AccessPaths(home)
    let store: GrantStore
    let manager = InstanceManager(home: home, host: UTMApp())
    let config: ControlConfig
    var relays: [String: Relay] = [:]
    var applied: [String: String] = [:]
    var dirty = true
    let lock = NSLock()
    let reconcileQueue = DispatchQueue(label: "utm-cli.reconcile")
    var sshd: Process?
    var keepAwake: Process?
    var lastReconcile = Date.distantPast
    var lastSessions = ""

    init() throws {
        store = GrantStore(paths)
        guard let c = store.config() else { throw CLIError("remote control is not set up. Run: utm-cli access init --port <port> --endpoint <address>") }
        config = c
    }

    func log(_ s: String) {
        let line = "\(Clock.iso()) \(s)\n"
        FileHandle.standardError.write(Data(line.utf8))
        if let h = FileHandle(forWritingAtPath: paths.log.path) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
        else { try? Store.writeData(Data(line.utf8), paths.log) }
    }

    func instance(_ g: Grant) -> Instance? { (try? manager.get(g.instance)).flatMap { $0.id == g.instanceID ? $0 : nil } }

    func writeControlKeys() {
        let want = Policy.controlKeys(store.all(), gate: selfPath(), home: home.root.path)
        let have = (try? String(contentsOf: paths.authorizedKeys, encoding: .utf8))
        if have != want {
            if have != nil && !dirty { log("authorized_keys differed from the grants and was rewritten") }
            try? Store.writeData(Data(want.utf8), paths.authorizedKeys)
        }
    }

    /// Relays follow the grants: one listener per active grant with guest rights; ended grants lose listener and streams.
    func syncRelays() {
        let grants = store.all(), now = Date()
        lock.lock(); defer { lock.unlock() }
        for g in grants where g.active(now) && !g.guest.isEmpty && relays[g.id] == nil {
            let id = g.id
            let r = Relay(grant: id, port: g.relayPort) { [weak self] in
                guard let self, let g = self.store.find(id), g.active(), let i = self.instance(g), let e = self.manager.endpoint(i) else { return nil }
                return (e.host, e.port)
            }
            r.onEvent = { [weak self] in self?.log($0) }
            do { try r.start(); relays[id] = r } catch { log("grant \(id): \(error)") }
        }
        for (id, r) in relays where !(grants.first { $0.id == id }?.active(now) ?? false) {
            let g = grants.first { $0.id == id }
            let n = r.stop(); relays[id] = nil
            log("grant \(id) ended (\(g?.state(now) ?? "removed")): listener closed, \(n) open stream(s) cut")
            dirty = true
        }
    }

    func reconcileGuests(force: Bool) -> [String] {
        var report: [String] = []
        let ids = Set(store.all().map(\.instance))
        for name in ids.sorted() {
            guard let i = try? manager.get(name) else { continue }
            let r = Reconciler(manager: manager, store: store).apply(i)
            if let s = r.state {
                if applied[i.id] != s || force { report.append("\(name): \(r.detail)"); if applied[i.id] != s { log("guest \(name): granted keys \(r.detail)") } }
                applied[i.id] = s
            } else { applied[i.id] = nil; report.append("\(name): pending (\(r.detail))") }
        }
        return report
    }

    func writeSessions() {
        lock.lock(); let all = relays.values.flatMap(\.connections); lock.unlock()
        let text = (try? String(decoding: JSONEncoder().encode(all), as: UTF8.self)) ?? "[]"
        if text != lastSessions { lastSessions = text; try? Store.writeData(Data(text.utf8), paths.sessions) }
    }

    func tick() {
        writeControlKeys(); syncRelays(); writeSessions()
        let due = dirty || Date().timeIntervalSince(lastReconcile) >= 5
        if due { dirty = false; lastReconcile = Date(); reconcileQueue.async { _ = self.reconcileGuests(force: false) } }
    }

    func handleGate(_ req: [String: String], _ reply: @escaping (String) -> Void) -> Int32 {
        let id = req["grant"] ?? "", raw = req["command"] ?? "", client = req["client"] ?? "?"
        guard let r = ControlRequest.parse(raw) else { log("gate \(id) from \(client): refused, malformed request"); reply("refused: not a control command. Send one of: status, start, stop, restart"); return 2 }
        let g = store.find(id)
        let d = Policy.authorize(r, grant: g, instanceExists: { name, iid in (try? self.manager.get(name))?.id == iid })
        guard d == .allow, let g, let i = instance(g) else {
            var why = "unknown"; if case .deny(let m) = d { why = m }
            log("gate \(id) from \(client): denied \(r.action): \(why)"); reply("denied: \(why)"); return 77
        }
        log("gate \(id) from \(client): \(r.action) \(i.name)")
        do {
            switch r.action {
            case "help", "whoami":
                reply("VM \(i.name) (\(i.guest)). Grant \(g.id) \"\(g.label)\", valid until \(g.expires).")
                reply("control: \(g.control.isEmpty ? "none" : g.control.joined(separator: ", "))   guest: \(g.guest.isEmpty ? "none" : g.guest.joined(separator: ", "))")
            case "status":
                let s = manager.status(i); reply("power: \(s)")
                if s == "started", let c = try? manager.ssh(i), c.hasPinnedKey, let p = try? manager.profile(i) { let x = manager.readiness(c, p); reply("guest: \(x.ready ? "ready" : "not ready yet")") }
                reply("grant: valid until \(g.expires)")
            case "start":
                let t0 = try manager.start(i); reply("power: started; waiting for the guest")
                _ = try manager.waitReady(i)
                let rep = reconcileQueue.sync { self.reconcileGuests(force: true) }
                reply("guest: ready after \(Int(Date().timeIntervalSince(t0))) s"); for l in rep where l.hasPrefix(i.name) { reply("access: \(l.dropFirst(i.name.count + 2))") }
            case "stop": reply("stopped: \(try manager.stop(i))")
            case "restart":
                reply("stopped: \(try manager.stop(i))")
                let t0 = try manager.start(i); reply("power: started; waiting for the guest"); _ = try manager.waitReady(i)
                let rep = reconcileQueue.sync { self.reconcileGuests(force: true) }
                reply("guest: ready after \(Int(Date().timeIntervalSince(t0))) s"); for l in rep where l.hasPrefix(i.name) { reply("access: \(l.dropFirst(i.name.count + 2))") }
            default: reply("refused"); return 2
            }
            return 0
        } catch { log("gate \(id): \(r.action) failed: \(error)"); reply("failed: \(error)"); return 1 }
    }

    func handleOwner(_ req: [String: String], _ reply: @escaping (String) -> Void) -> Int32 {
        switch req["op"] ?? "" {
        case "ping": reply("serving on \(config.listen):\(config.port)"); return 0
        case "reconcile":
            writeControlKeys(); syncRelays()
            for l in reconcileQueue.sync(execute: { self.reconcileGuests(force: true) }) { reply(l) }
            return 0
        case "disconnect":
            lock.lock(); let r = relays[req["grant"] ?? ""]; lock.unlock()
            guard let r else { reply("no open listener for that grant"); return 1 }
            let n = r.disconnectAll(); log("grant \(r.grant): disconnected by the owner, \(n) stream(s) cut"); reply("\(n) stream(s) cut"); return 0
        case "sessions":
            lock.lock(); let all = relays.values.flatMap(\.connections).sorted { $0.since < $1.since }; lock.unlock()
            for c in all { reply("\(c.grant)\tstream \(c.id)\tsince \(c.since)\t\(c.bytesIn) bytes in\t\(c.bytesOut) bytes out") }
            if all.isEmpty { reply("no open streams") }
            return 0
        default: reply("unknown request"); return 2
        }
    }

    func shutdown() -> Never {
        log("stopping: closing listeners and streams")
        lock.lock(); for r in relays.values { r.stop() }; lock.unlock()
        sshd?.terminate(); keepAwake?.terminate()
        unlink(paths.socket.path); unlink(paths.pid.path)
        exit(0)
    }

    func run() throws -> Never {
        if let old = (try? String(contentsOf: paths.pid, encoding: .utf8)).flatMap({ Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }), kill(old, 0) == 0 {
            throw CLIError("the control service is already running (pid \(old))")
        }
        signal(SIGPIPE, SIG_IGN)
        try Store.writeData(Data("\(getpid())\n".utf8), paths.pid)
        try Store.writeData(Data(Render.sshdConfig(config, paths).utf8), paths.sshdConfig)
        dirty = true; writeControlKeys()
        let t = Shell.run("/usr/sbin/sshd", ["-t", "-f", paths.sshdConfig.path])
        guard t.ok else { throw CLIError("the SSH server refused its configuration: \(t.stderr)") }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/sshd"); p.arguments = ["-D", "-e", "-f", paths.sshdConfig.path]
        let sshLog = paths.dir.appendingPathComponent("sshd.log")
        if !FileManager.default.fileExists(atPath: sshLog.path) { FileManager.default.createFile(atPath: sshLog.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        let sshLogHandle = FileHandle(forWritingAtPath: sshLog.path); sshLogHandle?.seekToEndOfFile()      // appended to, so a restart keeps the history
        p.standardError = sshLogHandle; p.standardOutput = FileHandle.nullDevice; p.standardInput = FileHandle.nullDevice
        p.terminationHandler = { [weak self] pr in self?.log("the SSH server ended (status \(pr.terminationStatus)); stopping"); self?.shutdown() }
        try p.run(); sshd = p
        // The Mac must stay awake for remote control to work; this holds only while the service runs.
        let k = Process(); k.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate"); k.arguments = ["-i", "-m", "-s", "-w", String(getpid())]
        try? k.run(); keepAwake = k
        try ControlSocket.serve(path: paths.socket.path) { [unowned self] req, reply in
            req["type"] == "gate" ? self.handleGate(req, reply) : self.handleOwner(req, reply)
        }
        for s in [SIGTERM, SIGINT, SIGHUP] {
            signal(s, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: s, queue: .global()); src.setEventHandler { [unowned self] in self.shutdown() }; src.resume()
            signalSources.append(src)
        }
        let n = store.all().filter { $0.active() }.count
        log("control service started: SSH on \(config.listen):\(config.port), \(n) valid grant(s) restored, \(store.all().count - n) ended grant(s) not restored")
        while true { tick(); usleep(1_000_000) }
    }
    var signalSources: [DispatchSourceSignal] = []
}

/// The forced command of the control endpoint. It passes the request to the owner's control service and prints the
/// answer. It runs nothing else: there is no shell behind it.
func cmdGate(_ a: Args) -> Int32 {
    let env = ProcessInfo.processInfo.environment
    let req = ["type": "gate", "grant": (try? a.arg(0, "grant")) ?? "", "command": env["SSH_ORIGINAL_COMMAND"] ?? "", "client": (env["SSH_CONNECTION"] ?? "").split(separator: " ").first.map(String.init) ?? "?"]
    guard let code = ControlSocket.call(path: AccessPaths(home).socket.path, request: req, line: { out($0) }) else { out("unavailable: the owner's control service is not running"); return 69 }
    return code
}
