import Foundation
import CLICore
import StockUTM

/// A named, writable copy of a registered image. It belongs to utm-cli: it lives under the utm-cli home folder,
/// has its own identity, key and seed, and is the only kind of VM utm-cli will ever start, stop or remove.
public struct Instance: Codable, Equatable {
    public var name: String
    public var id: String                 // UTM's identifier of the VM; the stable identity used to confirm removal
    public var guest: String
    public var recipe: String
    public var image: String
    public var imageDigest: String
    public var mac: String
    public var sshPort: Int?              // loopback port of the Mac that reaches guest SSH (QEMU); nil on the shared network
    public var network: String            // "isolated", "outbound" (QEMU user network) or "shared" (Apple NAT)
    public var created: String
    public var desktop: Bool
}

public struct InstancePaths {
    public let dir: URL
    public var record: URL { dir.appendingPathComponent("instance.json") }
    public var package: URL { dir.appendingPathComponent("vm.utm") }
    public var access: URL { dir.appendingPathComponent("access") }
    public var key: URL { access.appendingPathComponent("key") }
    public var knownHosts: URL { access.appendingPathComponent("known_hosts") }
    public var seed: URL { access.appendingPathComponent("seed.iso") }
    public var desktopCredential: URL { access.appendingPathComponent("desktop-credential") }
}

public struct ImageSource { public let name: String, package: URL, recipe: String, guest: String, digest: String
    public init(name: String, package: URL, recipe: String, guest: String, digest: String) { self.name = name; self.package = package; self.recipe = recipe; self.guest = guest; self.digest = digest } }

public final class InstanceManager {
    public let home: Home
    public let host: VMHost
    public var log: (String) -> Void = { _ in }
    public init(home: Home, host: VMHost) { self.home = home; self.host = host }

    public func paths(_ name: String) -> InstancePaths { InstancePaths(dir: home.instances.appendingPathComponent(name)) }
    public func all() -> [Instance] {
        ((try? FileManager.default.contentsOfDirectory(atPath: home.instances.path)) ?? []).sorted().compactMap { Store.read(Instance.self, paths($0).record) }
    }
    public func get(_ name: String) throws -> Instance {
        guard Names.valid(name), let i = Store.read(Instance.self, paths(name).record) else { throw CLIError("no instance named \(name)") }
        return i
    }
    public func profile(_ i: Instance) throws -> GuestProfile {
        guard let p = GuestProfile.named(i.guest) else { throw CLIError("guest \(i.guest) is not supported") }
        return p
    }

    public static func freePort(from start: Int = 42200, avoiding used: Set<Int> = []) -> Int? {
        for port in start..<(start + 400) where !used.contains(port) {
            let s = socket(AF_INET, SOCK_STREAM, 0); guard s >= 0 else { continue }
            defer { close(s) }
            var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(port).bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
            let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
            if ok { return port }
        }
        return nil
    }

    /// Copies the image (an APFS clone, so it is quick and takes no extra space at first), gives the copy its own
    /// identity, attaches a fresh access seed and registers the copy with UTM. The image is only read.
    public func create(name: String, from image: ImageSource, desktop: Bool, network: String, memoryMiB: Int? = nil, verifyImage: (URL) -> (ok: Bool, digest: String, detail: String)) throws -> Instance {
        guard Names.valid(name) else { throw CLIError("instance names are 1 to 40 lower-case letters, digits or hyphens") }
        guard let profile = GuestProfile.named(image.guest) else { throw CLIError("guest \(image.guest) is not supported") }
        let p = paths(name), fm = FileManager.default
        guard !fm.fileExists(atPath: p.dir.path) else { throw CLIError("an instance named \(name) already exists") }
        let v = verifyImage(image.package)
        guard v.ok, v.digest == image.digest else { throw CLIError("refused: image \(image.name) did not verify: \(v.detail)") }
        log("image verified: \(image.digest)")
        if profile.backend == "Apple" {
            let others = all().filter { GuestProfile.named($0.guest)?.backend == "Apple" }
            guard others.isEmpty else { throw CLIError("refused: instance \(others[0].name) is already a macOS copy. The macOS licence allows two additional copies on a Mac: the image and one instance. Remove that instance first") }
        }
        try home.ensure(home.instances)
        let partial = home.instances.appendingPathComponent(".\(name).partial")
        try? fm.removeItem(at: partial)
        try fm.createDirectory(at: partial, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var done = false
        defer { if !done { _ = Shell.run("/bin/chmod", ["-R", "u+w", partial.path]); try? fm.removeItem(at: partial) } }
        let pp = InstancePaths(dir: partial)
        let cp = Shell.run("/bin/cp", ["-cR", image.package.path, pp.package.path])
        guard cp.ok else { throw CLIError("copy failed: \(cp.stderr)") }
        _ = Shell.run("/bin/chmod", ["-R", "u+w", pp.package.path])
        try? fm.removeItem(at: pp.package.appendingPathComponent("screenshot.png"))
        try AccessSeed.create(in: pp.access, comment: "utm-cli-owner-\(name)")
        try fm.copyItem(at: pp.seed, to: pp.package.appendingPathComponent("Data/\(NativeConfig.seedDriveName)"))
        var config = try NativeConfig.read(pp.package)
        guard NativeConfig.backend(config) == profile.backend else { throw CLIError("the image's backend is not \(profile.backend)") }
        let ident = NativeConfig.personalize(&config, name: "utm-cli-\(name)")
        let mem = memoryMiB ?? NativeConfig.defaultMemoryMiB(image: NativeConfig.memoryMiB(config))
        guard (2048...262144).contains(mem) else { throw CLIError("--memory is in MiB, at least 2048") }
        NativeConfig.setMemory(&config, miB: mem); log("memory: \(mem) MiB")
        NativeConfig.attachSeed(&config)
        var port: Int?; var net = "shared"
        if profile.backend == "QEMU" {
            guard ["isolated", "outbound"].contains(network) else { throw CLIError("--network is isolated or outbound") }
            port = InstanceManager.freePort(avoiding: Set(all().compactMap(\.sshPort)))
            guard let port else { throw CLIError("no free loopback port for guest SSH") }
            NativeConfig.forwardSSH(&config, hostPort: port, isolated: network == "isolated"); net = network
        }
        try NativeConfig.write(config, pp.package)
        let inst = Instance(name: name, id: ident.id, guest: image.guest, recipe: image.recipe, image: image.name, imageDigest: image.digest, mac: ident.mac, sshPort: port,
                            network: net, created: Clock.iso(), desktop: desktop)
        try Store.write(inst, pp.record)
        try fm.moveItem(at: partial, to: p.dir); done = true
        do {
            try host.open(package: p.package.path)
            var found: VMRef?
            for _ in 0..<30 { found = try host.list().first { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == p.package.resolvingSymlinksInPath().path }; if found != nil { break }; usleep(500_000) }
            guard let f = found else { throw CLIError("UTM opened the copy but does not list it") }
            guard f.id == inst.id else { throw CLIError("UTM registered the copy under another identifier than written (\(f.id))") }
        } catch { try? fm.removeItem(at: p.dir); throw error }
        log("instance \(name) registered with UTM as \(inst.id)")
        return inst
    }

    public func vm(_ i: Instance) throws -> VMRef {
        guard let v = try host.list().first(where: { $0.id == i.id }) else { throw CLIError("UTM does not list instance \(i.name) (\(i.id)). Open UTM, or re-register it: open \(paths(i.name).package.path)") }
        let want = paths(i.name).package.resolvingSymlinksInPath().path
        guard URL(fileURLWithPath: v.path).resolvingSymlinksInPath().path == want else { throw CLIError("refused: UTM's VM \(i.id) is not at the instance's path") }
        return v
    }
    public func status(_ i: Instance) -> String { (try? vm(i).status) ?? "unknown" }

    public func endpoint(_ i: Instance) -> Endpoint? {
        if let p = i.sshPort { return Endpoint(host: "127.0.0.1", port: p) }
        return NATLease.address(forMAC: i.mac).map { Endpoint(host: $0, port: 22) }
    }
    public func alias(_ i: Instance) -> String { "utm-cli-guest-\(i.id.lowercased())" }
    public func ssh(_ i: Instance) throws -> SSHClient {
        guard let e = endpoint(i) else { throw CLIError("instance \(i.name) has no address yet (is it started?)") }
        let p = paths(i.name)
        return SSHClient(user: try profile(i).user, endpoint: e, key: p.key, knownHosts: p.knownHosts, alias: alias(i))
    }

    public func memory(_ i: Instance) -> Int { (try? NativeConfig.read(paths(i.name).package)).flatMap { NativeConfig.memoryMiB($0) } ?? 0 }
    /// Starts an instance. It refuses when the Mac would be left with less than its memory reserve (see
    /// NativeConfig.hostReserveMiB): a Mac that swaps makes every guest and every desktop session slow.
    @discardableResult public func start(_ i: Instance, overcommit: Bool = false) throws -> Date {
        let v = try vm(i)
        let t0 = Date()
        if v.status == "started" { return t0 }
        guard v.status == "stopped" else { throw CLIError("instance \(i.name) is \(v.status); it can be started only when stopped") }
        if !overcommit {
            let running = all().filter { $0.id != i.id && status($0) != "stopped" && status($0) != "unknown" }.map { memory($0) }.reduce(0, +)
            let f = NativeConfig.fits(wanted: memory(i), running: running)
            guard f.ok else { throw CLIError("refused: not enough memory to start \(i.name) and keep the Mac responsive: \(f.detail). Stop another instance, lower this one (utm-cli instance memory \(i.name) <MiB>), or start it with --overcommit") }
        }
        try host.start(id: i.id)
        let end = Date().addingTimeInterval(120)
        while Date() < end, status(i) != "started" { usleep(300_000) }
        guard status(i) == "started" else { throw CLIError("UTM does not report \(i.name) as started") }
        return t0
    }

    public struct Readiness { public let ready: Bool; public let bootID: String; public let line: String }
    /// One line from the guest's own helper: whether this boot's access provisioning has finished.
    public func readiness(_ c: SSHClient, _ profile: GuestProfile) -> Readiness {
        let r = c.run("\(profile.grants) status", timeout: 20)
        let f = InstanceManager.fields(r.out)
        return Readiness(ready: r.ok && f["ready"] == "yes", bootID: f["boot_id"] ?? "", line: r.ok ? r.out : r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    public static func fields(_ line: String) -> [String: String] {
        var d: [String: String] = [:]
        for t in line.split(separator: " ") { if let e = t.firstIndex(of: "=") { d[String(t[..<e])] = String(t[t.index(after: e)...]) } }
        return d
    }
    /// Waits until the guest says this boot is ready: the owner key works and the guest's provisioning has finished.
    /// The address is looked up on every try. There is no fixed delay: the guest's readiness marker decides.
    public func waitReady(_ i: Instance, deadline: TimeInterval = 300) throws -> (SSHClient, Readiness) {
        let p = try profile(i), end = Date().addingTimeInterval(deadline)
        var last = "no address"
        while Date() < end {
            if let c = try? ssh(i) {
                if c.pinHostKeyIfAbsent() {
                    let r = readiness(c, p)
                    if r.ready { return (c, r) }
                    last = r.line.isEmpty ? "no answer" : r.line
                } else { last = "SSH not answering at \(c.endpoint.host):\(c.endpoint.port)" }
            }
            guard status(i) == "started" else { throw CLIError("instance \(i.name) is no longer started") }
            usleep(1_000_000)
        }
        throw CLIError("instance \(i.name) was not ready after \(Int(deadline)) s: \(last)")
    }

    /// Asks the guest to shut down (over SSH if it answers, otherwise through UTM) and waits for UTM to report it
    /// stopped. Power is cut only with `force`.
    public func stop(_ i: Instance, deadline: TimeInterval = 120, force: Bool = false) throws -> String {
        let v = try vm(i)
        if v.status == "stopped" { return "already stopped" }
        var how = "UTM request"
        if let c = try? ssh(i), c.hasPinnedKey, let p = try? profile(i), c.run(p.shutdown, timeout: 20).status != 255 { how = "guest shutdown over SSH" }
        else { try? host.stop(id: i.id, by: "request") }
        let end = Date().addingTimeInterval(deadline)
        while Date() < end, status(i) != "stopped" { usleep(500_000) }
        if status(i) == "stopped" { return how }
        guard force else { throw CLIError("instance \(i.name) did not stop within \(Int(deadline)) s. Use --force to cut its power") }
        try host.stop(id: i.id, by: "force")
        let end2 = Date().addingTimeInterval(30)
        while Date() < end2, status(i) != "stopped" { usleep(500_000) }
        guard status(i) == "stopped" else { throw CLIError("instance \(i.name) could not be stopped") }
        return "forced"
    }

    /// Changes the memory of a stopped instance.
    public func setMemory(_ i: Instance, miB: Int) throws {
        guard (2048...262144).contains(miB) else { throw CLIError("memory is in MiB, at least 2048") }
        guard try vm(i).status == "stopped" else { throw CLIError("stop instance \(i.name) first") }
        let pkg = paths(i.name).package; var c = try NativeConfig.read(pkg)
        NativeConfig.setMemory(&c, miB: miB); try NativeConfig.write(c, pkg); try host.reloadConfiguration(id: i.id)
    }

    /// Attaches a copy of a disk image to a stopped instance as a data disk. The file is copied into the instance, so
    /// removing the instance removes it too and the original stays untouched.
    public func attachDisk(_ i: Instance, image: URL, readOnly: Bool) throws -> String {
        guard try vm(i).status == "stopped" else { throw CLIError("stop instance \(i.name) first") }
        let name = image.lastPathComponent
        guard name.range(of: "^[A-Za-z0-9._-]{1,80}$", options: .regularExpression) != nil, name != NativeConfig.seedDriveName else { throw CLIError("the disk image needs a plain file name") }
        let pkg = paths(i.name).package, dest = pkg.appendingPathComponent("Data/\(name)")
        guard !FileManager.default.fileExists(atPath: dest.path) else { throw CLIError("the instance already has a disk named \(name)") }
        try FileManager.default.copyItem(at: image, to: dest)
        var c = try NativeConfig.read(pkg)
        NativeConfig.attachDisk(&c, imageName: name, readOnly: readOnly)
        try NativeConfig.write(c, pkg)
        try host.reloadConfiguration(id: i.id)
        return name
    }

    /// Removes one stopped instance. `confirm` must be the instance's identifier: a name alone is not enough.
    /// Only a package inside the instance's own folder is ever deleted; images and other VMs are out of reach.
    public func remove(_ i: Instance, confirm: String, protected: [String]) throws {
        guard confirm == i.id else { throw CLIError("refused: confirm removal with the instance's identifier: --confirm \(i.id)") }
        let p = paths(i.name)
        let pkg = p.package.resolvingSymlinksInPath().path, root = home.instances.resolvingSymlinksInPath().path
        guard pkg.hasPrefix(root + "/\(i.name)/") else { throw CLIError("refused: the package is not inside the instance folder") }
        guard !protected.contains(where: { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path == pkg }) else { throw CLIError("refused: that path is a registered image") }
        if let v = try host.list().first(where: { $0.id == i.id }) {
            guard URL(fileURLWithPath: v.path).resolvingSymlinksInPath().path == pkg else { throw CLIError("refused: UTM's VM \(i.id) is not at the instance's path") }
            guard v.status == "stopped" else { throw CLIError("refused: instance \(i.name) is \(v.status). Stop it first") }
            try host.delete(id: i.id)
        }
        _ = Shell.run("/bin/chmod", ["-R", "u+w", p.dir.path])
        try? FileManager.default.removeItem(at: p.dir)
        guard !FileManager.default.fileExists(atPath: p.dir.path) else { throw CLIError("the instance folder could not be removed: \(p.dir.path)") }
    }
}
