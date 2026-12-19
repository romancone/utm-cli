import Foundation
import CLICore

func makeAddr(_ host: String, _ port: Int) -> sockaddr_in {
    var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
    a.sin_port = in_port_t(port).bigEndian; a.sin_addr.s_addr = inet_addr(host); return a
}
func withSockaddr<T>(_ a: inout sockaddr_in, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
    withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
}

/// One grant's stream to its guest's SSH server: a listener on a loopback port of the Mac that copies bytes to the
/// guest and back. It lives in the owner's control service, outside the guest, so the owner can cut every shell,
/// tunnel and desktop connection of one grant at once, whatever the guest or the remote viewer does.
public final class Relay {
    public struct Connection: Codable, Equatable { public let id: Int; public let grant: String; public let since: String; public var bytesIn: Int; public var bytesOut: Int }
    public let grant: String, port: Int
    private let target: () -> (host: String, port: Int)?
    private var listener: Int32 = -1
    private let lock = NSLock()
    private var conns: [Int: (a: Int32, b: Int32, info: Connection)] = [:]
    private var next = 1
    private var stopped = false
    public var onEvent: (String) -> Void = { _ in }

    public init(grant: String, port: Int, target: @escaping () -> (host: String, port: Int)?) { self.grant = grant; self.port = port; self.target = target }

    public func start() throws {
        let s = socket(AF_INET, SOCK_STREAM, 0); guard s >= 0 else { throw CLIError("relay: no socket") }
        var one: Int32 = 1; setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var a = makeAddr("127.0.0.1", port)
        guard withSockaddr(&a, { bind(s, $0, $1) }) == 0, listen(s, 16) == 0 else { close(s); throw CLIError("relay: cannot listen on 127.0.0.1:\(port): \(String(cString: strerror(errno)))") }
        listener = s
        Thread.detachNewThread { [weak self] in self?.acceptLoop(s) }
    }

    private func acceptLoop(_ s: Int32) {
        while true {
            let c = accept(s, nil, nil)
            if c < 0 { if errno == EINTR { continue }; return }
            lock.lock(); let dead = stopped; lock.unlock()
            if dead { close(c); return }
            Thread.detachNewThread { [weak self] in self?.serve(c) }
        }
    }

    private func serve(_ c: Int32) {
        var one: Int32 = 1; setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        guard let t = target() else { onEvent("grant \(grant): stream refused, the VM has no SSH endpoint now"); close(c); return }
        let u = socket(AF_INET, SOCK_STREAM, 0)
        setsockopt(u, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var a = makeAddr(t.host, t.port)
        guard u >= 0, withSockaddr(&a, { connect(u, $0, $1) }) == 0 else { onEvent("grant \(grant): stream refused, guest SSH does not answer"); close(c); if u >= 0 { close(u) }; return }
        lock.lock()
        if stopped { lock.unlock(); close(c); close(u); return }
        let id = next; next += 1
        conns[id] = (c, u, Connection(id: id, grant: grant, since: Clock.iso(), bytesIn: 0, bytesOut: 0))
        lock.unlock()
        onEvent("grant \(grant): stream \(id) opened")
        let g = DispatchGroup()
        for (from, to, inbound) in [(c, u, true), (u, c, false)] {
            g.enter()
            Thread.detachNewThread { [weak self] in
                var buf = [UInt8](repeating: 0, count: 65536)
                outer: while true {
                    let n = read(from, &buf, buf.count)
                    if n <= 0 { break }
                    var off = 0
                    while off < n { let w = buf.withUnsafeBytes { write(to, $0.baseAddress! + off, n - off) }; if w <= 0 { break outer }; off += w }
                    if let self { self.lock.lock(); if inbound { self.conns[id]?.info.bytesIn += n } else { self.conns[id]?.info.bytesOut += n }; self.lock.unlock() }
                }
                shutdown(from, SHUT_RDWR); shutdown(to, SHUT_RDWR); g.leave()
            }
        }
        g.wait()
        lock.lock(); conns[id] = nil; lock.unlock()
        close(c); close(u)
        onEvent("grant \(grant): stream \(id) closed")
    }

    public var connections: [Connection] { lock.lock(); defer { lock.unlock() }; return conns.values.map(\.info).sorted { $0.id < $1.id } }

    /// Cuts every open stream of this grant. The listener stays, so a still valid grant can connect again.
    @discardableResult public func disconnectAll() -> Int {
        lock.lock(); let open = Array(conns.values); lock.unlock()
        for c in open { shutdown(c.a, SHUT_RDWR); shutdown(c.b, SHUT_RDWR) }
        return open.count
    }
    /// Cuts every stream and closes the listener: used on expiry and revocation.
    @discardableResult public func stop() -> Int {
        lock.lock(); stopped = true; lock.unlock()
        if listener >= 0 { shutdown(listener, SHUT_RDWR); close(listener); listener = -1 }
        return disconnectAll()
    }
}

/// A line-based request and reply channel on a Unix socket in the owner's private folder. The gate (the forced
/// command of the control endpoint) and the owner's own commands talk to the control service through it.
public enum ControlSocket {
    static func address(_ path: String) -> sockaddr_un? {
        var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8); guard bytes.count < MemoryLayout.size(ofValue: a.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &a.sun_path) { p in for (i, b) in bytes.enumerated() { p[i] = b } }
        return a
    }

    /// `handler(request, reply)` runs on its own thread per connection; `reply` writes one line to the caller.
    /// Its return value is sent as the last line, "exit N".
    public static func serve(path: String, handler: @escaping ([String: String], @escaping (String) -> Void) -> Int32) throws {
        unlink(path)
        guard var a = address(path) else { throw CLIError("control socket path is too long") }
        let s = socket(AF_UNIX, SOCK_STREAM, 0); guard s >= 0 else { throw CLIError("no control socket") }
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } } == 0
        guard ok, chmod(path, 0o600) == 0, listen(s, 16) == 0 else { close(s); throw CLIError("cannot open the control socket at \(path)") }
        Thread.detachNewThread {
            while true {
                let c = accept(s, nil, nil); if c < 0 { if errno == EINTR { continue }; return }
                Thread.detachNewThread {
                    var one: Int32 = 1; setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                    var line = [UInt8](); var b: UInt8 = 0
                    while line.count < 4096, read(c, &b, 1) == 1, b != 10 { line.append(b) }
                    let req = (try? JSONDecoder().decode([String: String].self, from: Data(line))) ?? [:]
                    let reply: (String) -> Void = { text in for l in text.split(separator: "\n", omittingEmptySubsequences: false) { let d = Array((String(l) + "\n").utf8); _ = d.withUnsafeBytes { write(c, $0.baseAddress, d.count) } } }
                    let code = req.isEmpty ? 2 : handler(req, reply)
                    let d = Array("exit \(code)\n".utf8); _ = d.withUnsafeBytes { write(c, $0.baseAddress, d.count) }
                    close(c)
                }
            }
        }
    }

    /// Sends one request and passes every reply line to `line`. Returns the service's exit code, or nil if no service answers.
    public static func call(path: String, request: [String: String], line: (String) -> Void) -> Int32? {
        guard var a = address(path) else { return nil }
        let s = socket(AF_UNIX, SOCK_STREAM, 0); guard s >= 0 else { return nil }
        defer { close(s) }
        guard withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }) == 0 else { return nil }
        guard var d = try? JSONEncoder().encode(request) else { return nil }
        d.append(10); _ = d.withUnsafeBytes { write(s, $0.baseAddress, d.count) }
        var buf = [UInt8](), b: UInt8 = 0, last = ""
        while read(s, &b, 1) == 1 {
            if b == 10 { let l = String(decoding: buf, as: UTF8.self); buf.removeAll(); if l.hasPrefix("exit ") { last = l } else { line(l) } } else { buf.append(b) }
        }
        return last.isEmpty ? nil : Int32(last.dropFirst(5))
    }
}
