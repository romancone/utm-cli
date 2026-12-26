import Foundation

/// One grant's stream to its guest's SSH server: a listener on a loopback port of the Mac that copies bytes to the
/// guest and back. It lives in the owner's control service, outside the guest, so ending a grant cuts every
/// shell, tunnel and desktop connection of that grant at once, whatever the guest or the remote side does.
/// Only the time a connection was opened is kept: nothing of what it carries.
public final class Relay {
    public let port: Int
    private let target: () -> (host: String, port: Int)?
    private var listener: Int32 = -1
    private let lock = NSLock()
    private var open: [Int: (client: Int32, guest: Int32, since: Date)] = [:]
    private var next = 1, stopped = false

    public init(port: Int, target: @escaping () -> (host: String, port: Int)?) { self.port = port; self.target = target }

    static func address(_ host: String, _ port: Int) -> sockaddr_in {
        var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(port).bigEndian; a.sin_addr.s_addr = inet_addr(host); return a
    }
    static func with<T>(_ a: sockaddr_in, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var a = a
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    }
    static func quiet(_ fd: Int32) { var one: Int32 = 1; setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) }

    public func start() throws {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        var one: Int32 = 1; setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        guard s >= 0, Relay.with(Relay.address("127.0.0.1", port), { bind(s, $0, $1) }) == 0, listen(s, 16) == 0 else {
            if s >= 0 { close(s) }
            throw UTMError("cannot listen on 127.0.0.1:\(port): \(String(cString: strerror(errno)))")
        }
        listener = s
        Thread.detachNewThread { [weak self] in
            while true {
                let c = accept(s, nil, nil)
                if c < 0 { if errno == EINTR { continue }; return }
                Thread.detachNewThread { self?.serve(c) ?? { close(c) }() }
            }
        }
    }

    private func serve(_ c: Int32) {
        Relay.quiet(c)
        // The guest's side is tried a few times: a forwarded port that is handed two connections in the same
        // moment can refuse one of them.
        var u: Int32 = -1
        if let t = target() {
            for attempt in 0..<5 where u < 0 {
                if attempt > 0 { usleep(200_000) }
                let s = socket(AF_INET, SOCK_STREAM, 0)
                if s >= 0, Relay.with(Relay.address(t.host, t.port), { connect(s, $0, $1) }) == 0 { u = s } else if s >= 0 { close(s) }
            }
        }
        guard u >= 0 else { close(c); return }
        Relay.quiet(u)
        lock.lock()
        if stopped { lock.unlock(); close(c); close(u); return }
        let id = next; next += 1
        open[id] = (c, u, Date())
        lock.unlock()
        let both = DispatchGroup()
        for (from, to) in [(c, u), (u, c)] {
            both.enter()
            Thread.detachNewThread {
                var buffer = [UInt8](repeating: 0, count: 65536)
                copy: while true {
                    let n = read(from, &buffer, buffer.count)
                    if n <= 0 { break }
                    var sent = 0
                    while sent < n { let w = buffer.withUnsafeBytes { write(to, $0.baseAddress! + sent, n - sent) }; if w <= 0 { break copy }; sent += w }
                }
                shutdown(from, SHUT_RDWR); shutdown(to, SHUT_RDWR); both.leave()
            }
        }
        both.wait()
        lock.lock(); open[id] = nil; lock.unlock()
        close(c); close(u)
    }

    /// When each open connection was opened, oldest first.
    public var connections: [Date] { lock.lock(); defer { lock.unlock() }; return open.values.map(\.since).sorted() }

    /// Closes the listener and cuts every open connection. Returns how many were cut.
    @discardableResult public func stop() -> Int {
        lock.lock(); stopped = true; let cut = Array(open.values); lock.unlock()
        if listener >= 0 { shutdown(listener, SHUT_RDWR); close(listener); listener = -1 }
        for c in cut { shutdown(c.client, SHUT_RDWR); shutdown(c.guest, SHUT_RDWR) }
        return cut.count
    }
}

/// Requests and replies as lines on a Unix socket in the owner's private folder. The gate (the forced command of
/// the control endpoint) and the owner's own commands reach the control service through it and no other way.
public enum ControlSocket {
    static func address(_ path: String) -> sockaddr_un? {
        var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: a.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &a.sun_path) { p in for (i, b) in bytes.enumerated() { p[i] = b } }
        return a
    }
    static func send(_ fd: Int32, _ text: String) { let d = Array((text + "\n").utf8); _ = d.withUnsafeBytes { write(fd, $0.baseAddress, d.count) } }

    /// `handler(request, reply)` runs on its own thread per connection; `reply` sends one line. What it returns
    /// is sent as the last line, "exit N".
    public static func serve(path: String, handler: @escaping ([String: String], @escaping (String) -> Void) -> Int32) throws {
        unlink(path)
        guard var a = address(path) else { throw UTMError("the control socket path is too long: \(path)") }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        let old = umask(0o177)
        let bound = s >= 0 && withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }) == 0
        umask(old)
        guard bound, listen(s, 16) == 0 else { if s >= 0 { close(s) }; throw UTMError("cannot open the control socket at \(path)") }
        Thread.detachNewThread {
            while true {
                let c = accept(s, nil, nil)
                if c < 0 { if errno == EINTR { continue }; return }
                Thread.detachNewThread {
                    Relay.quiet(c)
                    var line = [UInt8](), b: UInt8 = 0
                    while line.count < 4096, read(c, &b, 1) == 1, b != 10 { line.append(b) }
                    let request = (try? JSONDecoder().decode([String: String].self, from: Data(line))) ?? [:]
                    let code = request.isEmpty ? 2 : handler(request) { text in for l in text.split(separator: "\n", omittingEmptySubsequences: false) { send(c, String(l)) } }
                    send(c, "exit \(code)")
                    close(c)
                }
            }
        }
    }

    /// Sends one request and hands every reply line to `line`. Returns the service's status, or nil when no
    /// service answers.
    public static func call(path: String, _ request: [String: String], line: (String) -> Void) -> Int32? {
        guard var a = address(path), let body = try? JSONEncoder().encode(request) else { return nil }
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return nil }
        defer { close(s) }
        guard withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }) == 0 else { return nil }
        send(s, String(decoding: body, as: UTF8.self))
        var buffer = [UInt8](), b: UInt8 = 0, status: Int32?
        while read(s, &b, 1) == 1 {
            guard b == 10 else { buffer.append(b); continue }
            let l = String(decoding: buffer, as: UTF8.self); buffer.removeAll()
            if l.hasPrefix("exit ") { status = Int32(l.dropFirst(5)) } else { line(l) }
        }
        return status
    }
}

/// The control service's decisions and state, apart from how it is started: which requests of the gate are
/// carried out, one relay per valid grant, the endpoint's key list, the guests' key lists. Everything that
/// changes a guest's key list goes through `guests`, one writer after another.
public final class AccessController {
    public let store: AccessStore
    let control: InstanceControl
    let gate: String, data: String
    public var log: (String) -> Void = { _ in }
    private var relays: [String: Relay] = [:]       // by fingerprint
    private let lock = NSLock()
    private let guests = DispatchQueue(label: "utm-cli.access.guest-keys")
    private var lastGuestPass = Date.distantPast

    public init(store: AccessStore, control: InstanceControl, gate: String, data: String) { self.store = store; self.control = control; self.gate = gate; self.data = data }

    /// One pass: expired grants end, the endpoint's key list and the relays follow the grants, and every ended
    /// grant is reported once. Returns the report lines.
    @discardableResult public func sync(now: Date = Date(), guestsNow: Bool = false) -> [String] {
        var report: [String] = []
        _ = try? store.expire(now)
        let all = store.grants(), active = all.filter { $0.active(now) }
        let keys = AccessPolicy.endpointKeys(active, gate: gate, data: data, now: now)
        if Files.text(store.authorizedKeys) != keys { try? Files.write(keys, to: store.authorizedKeys) }
        lock.lock()
        for g in active where relays[g.fingerprint] == nil {
            let name = g.instance, id = g.instanceID, fingerprint = g.fingerprint
            let r = Relay(port: g.relayPort) { [weak self] in
                guard let self, self.store.active().contains(where: { $0.fingerprint == fingerprint && $0.instanceID == id }), self.control.machine(name) == id else { return nil }
                return self.control.guestSSH(name)
            }
            do { try r.start(); relays[fingerprint] = r } catch { report.append("\(name): \(error)") }
        }
        var ended: [(Grant?, Int)] = []
        for (fingerprint, r) in relays where !active.contains(where: { $0.fingerprint == fingerprint }) {
            ended.append((all.last { $0.fingerprint == fingerprint }, r.stop())); relays[fingerprint] = nil
        }
        lock.unlock()
        for (g, cut) in ended {
            guard let g else { continue }
            let keys = guests.sync { control.setGuestKeys(g.instance, grant: nil) }
            report.append("\(g.instance): access of \(g.fingerprint) (\(g.label)) \(g.reason ?? "ended"): new connections are refused, \(cut) open connection(s) closed, "
                + "guest key list \(keys.map { $0 == "written" ? "cleared" : "already clear" } ?? "not reachable now, cleared when the guest next answers"), power \(control.power(g.instance)) (unchanged)")
        }
        for l in report { log(l) }
        // The guests are looked at every ten seconds, and at once when the owner has just changed a grant.
        if guestsNow { lastGuestPass = now; report += guests.sync { guestPass(all, now) } }
        else if now.timeIntervalSince(lastGuestPass) >= 10 { lastGuestPass = now; guests.async { [weak self] in _ = self?.guestPass(all, now) } }
        return report
    }
    /// Brings the key list of every running guest that was ever assigned in line: the assigned user's key where
    /// there is one, none where the assignment has ended. Runs on the one queue that writes them.
    func guestPass(_ all: [Grant], _ now: Date) -> [String] {
        Set(all.map(\.instance)).sorted().filter { control.power($0) == "started" }.compactMap { name in
            let g = all.first { $0.instance == name && $0.active(now) }
            guard let r = control.setGuestKeys(name, grant: g) else { return g == nil ? nil : "\(name): the guest does not answer yet; its key list is written when it does" }
            if r == "written" { log("\(name): guest key list \(g.map { "written for \($0.fingerprint)" } ?? "cleared")") }
            return g == nil ? nil : "\(name): guest key list \(r)"
        }
    }

    /// Open connections per fingerprint, with the time each was opened.
    public func sessions() -> [String: [Date]] { lock.lock(); defer { lock.unlock() }; return relays.mapValues(\.connections) }

    /// One request of the gate. Returns the exit status of the remote user's command.
    public func handle(fingerprint: String, command: String, client: String, reply: (String) -> Void) -> Int32 {
        guard let request = ControlRequest.parse(command) else {
            log("\(fingerprint) from \(client): refused, not a control command")
            reply("refused: send one of: \(ControlRequest.actions.joined(separator: ", "))"); return 2
        }
        let grant = store.active().first { $0.fingerprint == fingerprint }
        if let why = AccessPolicy.denial(request, grant: grant, machine: control.machine) {
            log("\(fingerprint) from \(client): denied \(request.action): \(why)"); reply("denied: \(why)"); return 77
        }
        let g = grant!
        log("\(g.instance): \(request.action) by \(fingerprint) from \(client)")
        do {
            switch request.action {
            case "start": reply(try control.startInstance(g.instance)); writeGuestKeys(g, reply)
            case "restart": reply(try control.restartInstance(g.instance)); writeGuestKeys(g, reply)
            case "stop": reply(try control.stopInstance(g.instance))
            default: for l in try control.report(g.instance) { reply(l) }; reply("access: until \(g.until)")
            }
            return 0
        } catch { log("\(g.instance): \(request.action) failed: \(error)"); reply("failed: \(error)"); return 1 }
    }
    func writeGuestKeys(_ g: Grant, _ reply: (String) -> Void) {
        let r = guests.sync { control.setGuestKeys(g.instance, grant: store.active().first { $0.fingerprint == g.fingerprint }) }
        reply("guest SSH: \(r == nil ? "your key is not in place yet; try again in a moment" : "your key is in place")")
    }
    public func stop() { lock.lock(); for r in relays.values { r.stop() }; relays = [:]; lock.unlock() }
}
