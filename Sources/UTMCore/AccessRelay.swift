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
    private var pending: [Int: (client: Int32, guest: Int32)] = [:]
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
                // A connection that slipped in while the relay was being stopped is closed unanswered, and no other is taken.
                guard let self, !self.isStopped else { close(c); return }
                Thread.detachNewThread { self.serve(c) }
            }
        }
    }

    private func serve(_ c: Int32) {
        Relay.quiet(c)
        // Known to `stop` from the first moment, with the guest's side while it is being tried: a connection still
        // waiting for the guest is cut like an open one.
        lock.lock()
        if stopped { lock.unlock(); close(c); return }
        let id = next; next += 1
        pending[id] = (c, -1)
        lock.unlock()
        // The guest's side is tried a few times, each with a deadline: a forwarded port that is handed two
        // connections in the same moment can refuse one of them, and a guest that is gone must not hold a thread.
        var u: Int32 = -1
        if let t = target() {
            for attempt in 0..<5 where u < 0 {
                if attempt > 0 { usleep(200_000) }
                let s = socket(AF_INET, SOCK_STREAM, 0)
                guard s >= 0 else { continue }
                lock.lock()
                if stopped { lock.unlock(); close(s); break }
                pending[id]?.guest = s
                lock.unlock()
                let connected = reach(s, t)
                // Out of the table before it is closed, so `stop` never touches a descriptor that was given back.
                lock.lock(); pending[id]?.guest = -1; let ended = stopped; lock.unlock()
                if connected && !ended { u = s } else { close(s) }
                if ended { break }
            }
        }
        lock.lock()
        pending[id] = nil
        guard u >= 0, !stopped else { lock.unlock(); close(c); if u >= 0 { close(u) }; return }
        Relay.quiet(u)
        open[id] = (c, u, Date())
        lock.unlock()
        let both = DispatchGroup()
        for (from, to) in [(c, u), (u, c)] {
            both.enter()
            Thread.detachNewThread {
                var buffer = [UInt8](repeating: 0, count: 65536)
                var finished = false        // this side said it has no more to send, and all it sent was passed on
                copy: while true {
                    let n = read(from, &buffer, buffer.count)
                    if n <= 0 { finished = n == 0; break }
                    var sent = 0
                    while sent < n { let w = buffer.withUnsafeBytes { write(to, $0.baseAddress! + sent, n - sent) }; if w <= 0 { break copy }; sent += w }
                }
                // A side that only stopped sending is passed on as that: the answer still on its way gets through.
                // Anything else ends both directions.
                if finished { shutdown(to, SHUT_WR) } else { shutdown(from, SHUT_RDWR); shutdown(to, SHUT_RDWR) }
                both.leave()
            }
        }
        both.wait()
        // Out of the table first, closed second: a descriptor `stop` still sees is always this relay's own.
        lock.lock(); open[id] = nil; lock.unlock()
        close(c); close(u)
    }
    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    /// Connects to the guest's side within five seconds and gives up within a tenth of one once the relay is
    /// stopped: the attempt never blocks, so stopping does not depend on shutting an unconnected socket down.
    private func reach(_ s: Int32, _ t: (host: String, port: Int)) -> Bool {
        let flags = fcntl(s, F_GETFL)
        _ = fcntl(s, F_SETFL, flags | O_NONBLOCK)
        if Relay.with(Relay.address(t.host, t.port), { connect(s, $0, $1) }) != 0 {
            guard errno == EINPROGRESS else { return false }
            var answered = false
            for _ in 0..<50 where !answered {
                if isStopped { return false }
                var p = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
                answered = poll(&p, 1, 100) > 0
            }
            var failure: Int32 = 0, size = socklen_t(MemoryLayout<Int32>.size)
            guard answered, getsockopt(s, SOL_SOCKET, SO_ERROR, &failure, &size) == 0, failure == 0 else { return false }
        }
        _ = fcntl(s, F_SETFL, flags)
        return true
    }

    /// When each open connection was opened, oldest first.
    public var connections: [Date] { lock.lock(); defer { lock.unlock() }; return open.values.map(\.since).sorted() }

    /// Closes the listener and cuts every open and every pending connection. Returns how many open ones were cut.
    @discardableResult public func stop() -> Int {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        if listener >= 0 { shutdown(listener, SHUT_RDWR); close(listener); listener = -1 }
        // Under the lock: none of these descriptors can have been closed, and so reused, before this line.
        for c in open.values { shutdown(c.client, SHUT_RDWR); shutdown(c.guest, SHUT_RDWR) }
        for c in pending.values { shutdown(c.client, SHUT_RDWR); if c.guest >= 0 { shutdown(c.guest, SHUT_RDWR) } }
        return open.count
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
    /// One relay for each valid grant, by the grant's place in the history: a later grant of the same key or the
    /// same instance is another entry and gets a relay of its own.
    private var relays: [Int: (relay: Relay, grant: Grant)] = [:]
    private let lock = NSLock()
    private let guests = DispatchQueue(label: "utm-cli.access.guest-keys")
    private var lastGuestPass = Date.distantPast
    private var passQueued = false
    private var failures: [String: String] = [:]    // the last failed key list change of each instance, to say it once
    private let passes = NSLock()                   // the part of `sync` that ends and starts streams, one at a time
    private var outcomes: [(at: Date, line: String)] = []      // what became of grants that ended, for the owner who asks next

    public init(store: AccessStore, control: InstanceControl, gate: String, data: String) { self.store = store; self.control = control; self.gate = gate; self.data = data }

    /// One pass: expired grants end, the endpoint's key list and the relays follow the grants, and every ended
    /// grant is reported once. The part that ends streams asks neither a guest nor the adapter and runs one at a
    /// time; what became of an ended grant (its guest key, the machine's power) is found out afterwards, before
    /// the answer when the owner asked (`guestsNow`), otherwise on the guests' own queue. Returns the report lines.
    @discardableResult public func sync(now: Date = Date(), guestsNow: Bool = false) -> [String] {
        var report: [String] = []
        passes.lock()
        _ = try? store.expire(now)
        let all = store.grants()
        let active = all.indices.filter { all[$0].active(now) }
        let keys = AccessPolicy.endpointKeys(active.map { all[$0] }, gate: gate, data: data, now: now)
        if Files.text(store.authorizedKeys) != keys { try? Files.write(keys, to: store.authorizedKeys) }
        lock.lock()
        // Ended first, so a new grant that reuses a pair's port finds it free.
        var ended: [(Grant, Int)] = []
        for (i, r) in relays where !(active.contains(i) && all[i] == r.grant) {
            ended.append((i < all.count && all[i].fingerprint == r.grant.fingerprint ? all[i] : r.grant, r.relay.stop())); relays[i] = nil
        }
        for i in active where relays[i] == nil {
            let g = all[i]
            let r = Relay(port: g.relayPort) { [weak self] in
                guard let self, self.store.active().contains(g), self.control.machine(g.instance)?.lowercased() == g.instanceID.lowercased() else { return nil }
                return self.control.guestSSH(g.instance)
            }
            do { try r.start(); relays[i] = (r, g) } catch { report.append("\(g.instance): \(error)") }
        }
        let due = guestsNow || !ended.isEmpty || now.timeIntervalSince(lastGuestPass) >= 10
        if due { lastGuestPass = now }
        lock.unlock()
        passes.unlock()
        for l in report { log(l) }

        // What became of each ended grant. This asks the guest and the adapter, so it never holds a pass up.
        let outcome: (Grant, Int) -> String = { [control] g, cut in
            let keys = control.setGuestKeys(g.instance, grant: nil).map { $0 == "written" ? "cleared" : $0 == "in place" ? "already clear" : "NOT cleared (\($0))" } ?? "not reachable now, cleared when the guest next answers"
            return "\(g.instance): access of \(g.fingerprint) (\(g.label)) \(g.reason ?? "ended"): new connections are refused, \(cut) open connection(s) closed, "
                + "guest key list \(keys), power \(control.power(g.instance)) (unchanged)"
        }
        if guestsNow {
            // The owner has just changed a grant and waits for the answer. Outcomes the service's own pass found
            // a moment ago are part of it: they are read after everything queued before this request has run.
            let mine = guests.sync { ended.map { outcome($0.0, $0.1) } }
            for l in mine { log(l) }
            let passed = guests.sync { guestPass() }
            lock.lock(); let earlier = outcomes.filter { now.timeIntervalSince($0.at) < 15 }.map(\.line); outcomes = []; lock.unlock()
            return report + earlier + mine + passed
        }
        for (g, cut) in ended {
            guests.async { [weak self] in
                guard let self else { return }
                let line = outcome(g, cut)
                self.log(line)
                self.lock.lock(); self.outcomes = (self.outcomes + [(now, line)]).suffix(20); self.lock.unlock()
            }
        }
        // The guests are looked at every ten seconds and when a grant has just ended. Only one pass waits at a time.
        if due {
            lock.lock(); let queue = !passQueued; passQueued = true; lock.unlock()
            if queue { guests.async { [weak self] in guard let self else { return }; self.lock.lock(); self.passQueued = false; self.lock.unlock(); _ = self.guestPass() } }
        }
        return report
    }
    /// Brings the key list of every running guest that was ever assigned in line with the grants as they are
    /// when it runs: the assigned user's key where there is one, none where the assignment has ended. Runs on the
    /// one queue that writes them.
    func guestPass() -> [String] {
        let all = store.grants(), now = Date()
        return Set(all.map(\.instance)).sorted().filter { control.power($0) == "started" }.compactMap { name in
            let g = all.first { $0.instance == name && $0.active(now) }
            guard let r = control.setGuestKeys(name, grant: g) else { return g == nil ? nil : "\(name): the guest does not answer yet; its key list is written when it does" }
            if r == "written" { log("\(name): guest key list \(g.map { "written for \($0.fingerprint)" } ?? "cleared")") }
            // A list the guest could not change is left as it was and said so, once for each new reason.
            lock.lock(); let news = r.hasPrefix("failed") && failures[name] != r; failures[name] = r.hasPrefix("failed") ? r : nil; lock.unlock()
            if news { log("\(name): guest key list left unchanged, \(r)") }
            return r.hasPrefix("failed") ? "\(name): guest key list left unchanged, \(r)" : g == nil ? nil : "\(name): guest key list \(r)"
        }
    }

    /// Open connections per fingerprint, with the time each was opened.
    public func sessions() -> [String: [Date]] {
        lock.lock(); defer { lock.unlock() }
        return Dictionary(relays.values.map { ($0.grant.fingerprint, $0.relay.connections) }, uniquingKeysWith: +)
    }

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
    /// After a start: the key of this very grant, if it is still the valid one for its instance.
    func writeGuestKeys(_ g: Grant, _ reply: (String) -> Void) {
        // A grant that was ended or replaced while the machine started is not this request's to write: nothing is
        // written or removed for it, and the pass that follows the change brings the guest in line.
        guard store.active().contains(g) else { reply("guest SSH: the assignment was changed while the instance started; your key was not written by this request"); return }
        let r: String? = guests.sync { store.active().contains(g) ? control.setGuestKeys(g.instance, grant: g) : nil }
        reply("guest SSH: \(r == nil ? "your key is not in place yet; try again in a moment" : r!.hasPrefix("failed") ? "your key could not be put in place; tell the owner (\(r!))" : "your key is in place")")
    }
    public func stop() { lock.lock(); for r in relays.values { r.relay.stop() }; relays = [:]; lock.unlock() }
}
