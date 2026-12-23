import Foundation

/// The record of one working copy. It is written last when a copy is created, so a folder without it is a copy
/// that is still being made, or one whose creation failed and was not this process's to remove.
public struct CopyRecord: Codable, Equatable {
    public struct Tunnel: Codable, Equatable { public let process: OwnedProcess; public let port: Int }
    public var name: String
    public var id: String                  // UTM's identifier of the machine: the identity checked before any cleanup
    public var profile: Profile
    public var base: String                // the sealed bundle it was cloned from
    public var baseDigest: String
    public var mac: [String]
    public var machineIdentifier: String   // SHA-256 of the copy's own Apple machine identifier
    public var baseIdentity: HardwareIdentity
    public var created: String
    public var address: String?
    public var seedAttached: Bool
    public var tunnel: Tunnel?
}

public extension CopyRecord {
    var identity: HardwareIdentity { HardwareIdentity(uuid: id, mac: mac, machineIdentifier: machineIdentifier) }
}

public enum StopOutcome: Equatable {
    case alreadyStopped
    case shutDownOverSSH(seconds: Int)
    case stoppedOnRequest(seconds: Int)
    case forced(seconds: Int)
    public var description: String {
        switch self {
        case .alreadyStopped: return "already stopped"
        case .shutDownOverSSH(let s): return "shut down over SSH, \(s) s"
        case .stoppedOnRequest(let s): return "stopped on request, \(s) s"
        case .forced(let s): return "forced: the guest did not shut down on request, \(s) s"
        }
    }
    public var wasForced: Bool { if case .forced = self { return true }; return false }
}

/// The one owner of working copies: their names, state folders, machines in UTM and forwarding processes.
/// It creates, starts, stops and removes only what its own records name, and checks UTM's side before it removes.
public final class CopyManager {
    public static let login = BaseBuilder.login
    let runner: CommandRunner
    let vm: VMController
    let data: DataRoot
    public var log: (String) -> Void = { _ in }
    public var sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }

    public init(runner: CommandRunner, vm: VMController, data: DataRoot) { self.runner = runner; self.vm = vm; self.data = data }

    public func directory(_ name: String) -> URL { data.instances.appendingPathComponent(name) }
    func recordFile(_ name: String) -> URL { directory(name).appendingPathComponent("copy.json") }
    public func keyFile(_ name: String) -> URL { directory(name).appendingPathComponent("key") }
    func knownHosts(_ name: String) -> URL { directory(name).appendingPathComponent("known_hosts") }

    public func load(_ name: String) throws -> CopyRecord {
        guard Names.valid(name), let r = try? Files.readJSON(CopyRecord.self, from: recordFile(name)) else { throw UTMError("no copy named \(name)") }
        return r
    }
    func save(_ r: CopyRecord) throws { try Files.writeJSON(r, to: recordFile(r.name)) }
    public func all() -> [CopyRecord] {
        ((try? FileManager.default.contentsOfDirectory(atPath: data.instances.path)) ?? []).sorted().compactMap { try? load($0) }
    }
    public func ssh(_ r: CopyRecord) throws -> GuestSSH {
        guard let address = r.address else { throw UTMError("\(r.name) has not been started yet") }
        return GuestSSH(user: CopyManager.login, host: address, key: keyFile(r.name), knownHosts: knownHosts(r.name), runner: runner)
    }

    // MARK: Create

    public struct CreateOptions {
        public var publicKey: URL?
        public var skipBaseCheck = false
        public init() {}
    }

    /// A writable clone of a sealed base, registered in UTM with its own identifier, hardware address, SSH key and
    /// first-boot seed. The base is only read. A failure removes what this call made and nothing else.
    @discardableResult
    public func create(base: URL, name: String, profile: Profile, options: CreateOptions = CreateOptions()) throws -> CopyRecord {
        guard Names.valid(name) else { throw UTMError("use a host name of 1 to 63 lower-case letters, digits or hyphens: \(name)", code: 2) }
        let base = base.standardizedFileURL
        let manifest = try BaseManifest.load(forBundle: base)
        guard Files.exists(base.appendingPathComponent("config.plist")) else { throw UTMError("not a UTM bundle: \(base.path)") }
        let baseConfig = try BundleConfig(bundle: base)
        guard baseConfig.backend == "Apple" else { throw UTMError("\(base.lastPathComponent) is not a macOS base") }

        try Files.makeDirectory(data.instances); try Files.makeDirectory(data.staging)
        // The name is reserved by creating its folder, which only one caller can do.
        let reserved: OwnedDirectory
        do { reserved = try OwnedDirectory.create(directory(name)) }
        catch { throw UTMError("a copy named \(name) exists already, or is being created: \(directory(name).path)") }
        // The machine this call brings into UTM: known by the identifier this call chose for it (checked to be
        // unused beforehand) or by the one UTM returned. Nothing else is ever removed on failure. The cleanup is
        // in place before anything else can fail, so a reserved name is never left without its copy.
        var mine: Set<String> = []
        var done = false
        var scratchSpace: OwnedDirectory?
        defer {
            scratchSpace?.remove()
            if !done {
                // A listing that fails does not mean the machine is absent: removal is tried then as well.
                for id in mine where (try? vm.exists(id)) != false { try? vm.delete(id) }
                reserved.remove()
            }
        }
        let scratch = try OwnedDirectory.create(data.staging.appendingPathComponent("\(name).\(UUID().uuidString.prefix(8))"))
        scratchSpace = scratch

        if !options.skipBaseCheck {
            log("comparing the base with its manifest")
            guard try Digest.tree(base).digest == manifest.bundle.tree_sha256 else { throw UTMError("the base does not match its manifest: \(base.path)") }
        }
        let key = keyFile(name)
        if let given = options.publicKey {
            try FileManager.default.copyItem(at: given, to: key.appendingPathExtension("pub"))
            let privateKey = given.deletingPathExtension()
            if given.pathExtension == "pub", Files.exists(privateKey) { try FileManager.default.createSymbolicLink(at: key, withDestinationURL: privateKey.standardizedFileURL) }
        } else {
            try runner.require("making the copy's SSH key", "/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", name, "-f", key.path])
        }
        let seed = try Seed(hostname: name, profile: profile, publicKey: Files.text(key.appendingPathExtension("pub")) ?? "")

        // The clone is made writable before UTM sees it: UTM keeps the permissions of what it imports, and a
        // read-only machine in UTM can be neither cloned nor removed.
        let stage = scratch.url.appendingPathComponent("\(name).utm")
        try runner.require("cloning the base", "/bin/cp", ["-cR", base.path, stage.path], timeout: 1800)
        Files.setWritable(stage, true)
        guard try CopyManager.readOnlyEntries(stage).isEmpty else { throw UTMError("the clone still has read-only files; it is not imported") }
        var config = try BundleConfig(bundle: stage)
        // Every copy is a different Mac: its own UTM identifier, hardware addresses and Apple machine identifier.
        let personal = config.personalize(name: name)
        try config.freshMachineIdentifier()
        let identity = try HardwareIdentity(config: config)
        let baseIdentity = try HardwareIdentity(config: baseConfig)
        let seedFile = config.attachSeed()
        try seed.writeImage(to: stage.appendingPathComponent("Data").appendingPathComponent(seedFile), scratch: scratch.url, runner: runner)
        try config.write(to: stage)
        // The gate, before UTM sees the copy and so before any boot: nothing inherited from the base, nothing
        // shared with another copy. What is written to the bundle is read back and compared, not assumed.
        let written = try HardwareIdentity(config: try BundleConfig(bundle: stage))
        guard written == identity, personal.uuid == identity.uuid else { throw UTMError("the copy's configuration does not hold the identity it was given") }
        if let why = identity.refusal(against: [baseIdentity] + all().map(\.identity)) { throw UTMError("refused before first boot: \(why)") }
        guard try !vm.exists(identity.uuid) else { throw UTMError("UTM already lists a machine with the new identifier") }

        mine.insert(identity.uuid)
        let got = try vm.importBundle(stage)
        mine.insert(got)
        guard got == identity.uuid else { throw UTMError("UTM registered the copy under an unexpected identifier: \(got)") }
        let record = CopyRecord(name: name, id: got, profile: profile, base: base.path, baseDigest: manifest.bundle.tree_sha256, mac: identity.mac,
                                machineIdentifier: identity.machineIdentifier, baseIdentity: baseIdentity, created: Stamp.iso(), address: nil, seedAttached: true, tunnel: nil)
        try save(record)
        done = true
        return record
    }

    static func readOnlyEntries(_ root: URL) throws -> [String] {
        var out: [String] = []
        let fm = FileManager.default
        var all = [root]
        if let e = fm.enumerator(at: root, includingPropertiesForKeys: nil) { for case let u as URL in e { all.append(u) } }
        for u in all {
            let mode = (try fm.attributesOfItem(atPath: u.path)[.posixPermissions] as? Int) ?? 0
            if mode & 0o200 == 0 { out.append(u.path) }
        }
        return out
    }

    // MARK: Ownership

    /// The machine in UTM that this copy's record names, checked to be that copy: same identifier and same name.
    /// Anything else is not this program's to stop or remove.
    func ownedMachine(_ r: CopyRecord) throws -> VMInfo? {
        guard let info = try vm.list().first(where: { $0.id == r.id }) else { return nil }
        guard info.name == r.name else { throw UTMError("UTM's machine \(r.id) is named \(info.name), not \(r.name); it is left alone") }
        return info
    }

    // MARK: Lifecycle

    /// Starts a copy and waits for SSH with its key. The first start sets the copy up and restarts it once.
    @discardableResult
    public func start(_ name: String, show: Bool = false, waitSeconds: Int = 420) throws -> (address: String, seconds: Int, hostKey: String) {
        var r = try load(name)
        guard let info = try ownedMachine(r) else { throw UTMError("UTM no longer lists \(name)") }
        guard info.status == "stopped" else { throw UTMError("\(name) is not stopped (\(info.status))") }
        // Before every boot: the identity this copy was given is still its own alone, and the machine UTM holds
        // still has it. The record alone does not show a hardware address changed in UTM afterwards, so the
        // addresses are read from UTM. (UTM does not report the Apple machine identifier of a registered machine.)
        let others = [r.baseIdentity] + all().filter({ $0.name != name }).map(\.identity)
        if let why = r.identity.refusal(against: others) { throw UTMError("\(name) is not started: \(why)") }
        let current = try vm.hardwareAddresses(r.id).map { $0.lowercased() }
        guard current == r.mac.map({ $0.lowercased() }) else {
            throw UTMError("\(name) is not started: its hardware address in UTM (\(current.joined(separator: ", "))) is not the one it was given (\(r.mac.joined(separator: ", ")))")
        }
        let began = Date()
        try vm.start(r.id)
        let end = began.addingTimeInterval(TimeInterval(waitSeconds))
        var ready: (String, GuestSSH)?
        while Date() < end {
            // The address can change across the copy's own restart, so it is read again on every try.
            if let ip = vm.ipv4(r.id), Network.portOpen(ip, 22, timeout: 2, runner: runner) {
                let s = GuestSSH(user: CopyManager.login, host: ip, key: keyFile(name), knownHosts: knownHosts(name), runner: runner)
                if s.reachable() { ready = (ip, s); break }
            }
            sleep(1)
        }
        guard let (ip, session) = ready else { throw UTMError("\(name) did not accept its key on SSH within \(waitSeconds) s; it is not ready") }
        r.address = ip; try save(r)
        if !show { for _ in 0..<6 { if (try? vm.minimizeWindow(named: name)) == true { break }; sleep(2) } }
        return (ip, Int(Date().timeIntervalSince(began)), session.hostKeyFingerprint() ?? "")
    }

    /// Stops a copy and says how. UTM's stop request reaches macOS as a press of the power button, which an
    /// unattended guest ignores or answers with a confirmation window. So the copy is shut down over SSH where its
    /// account may (developer and desktop), then asked, then forced after its disks are flushed.
    @discardableResult
    public func stop(_ name: String) throws -> StopOutcome {
        var r = try load(name)
        closeTunnel(&r); try save(r)
        guard let info = try ownedMachine(r) else { throw UTMError("UTM no longer lists \(name)") }
        guard info.status != "stopped" else { return .alreadyStopped }
        let began = Date()
        func elapsed() -> Int { Int(Date().timeIntervalSince(began)) }
        if let session = try? ssh(r) {
            if session.run("sudo -n true", timeout: 15).succeeded {
                _ = session.run("sudo -n /sbin/shutdown -h now", timeout: 20)   // the guest may close the connection first
                if vm.wait(r.id, status: "stopped", seconds: 60, sleep: sleep) { return .shutDownOverSSH(seconds: elapsed()) }
            } else { _ = session.run("sync", timeout: 15) }
        }
        try? vm.stop(r.id, by: .request)
        if vm.wait(r.id, status: "stopped", seconds: 30, sleep: sleep) { return .stoppedOnRequest(seconds: elapsed()) }
        try vm.stop(r.id, by: .force)
        guard vm.wait(r.id, status: "stopped", seconds: 30, sleep: sleep) else { throw UTMError("\(name) did not stop") }
        return .forced(seconds: elapsed())
    }

    public func dropSeed(_ name: String) throws {
        var r = try load(name)
        guard let info = try ownedMachine(r), info.status == "stopped" else { throw UTMError("stop \(name) first") }
        guard try vm.keepFirstDriveOnly(r.id) == 1 else { throw UTMError("the seed disk is still attached") }
        r.seedAttached = false; try save(r)
    }

    /// Removes a stopped copy: its machine in UTM, if it is still this copy's, and then its state folder.
    public func remove(_ name: String) throws {
        var r = try load(name)
        closeTunnel(&r)
        if let info = try ownedMachine(r) {
            guard info.status == "stopped" else { throw UTMError("stop \(name) first") }
            try vm.delete(r.id)
        }
        OwnedDirectory(url: directory(name)).remove()
    }

    public func credential(_ name: String) throws -> String {
        try ssh(try load(name)).require("reading the copy's password", "cat /var/db/utm-base/credential")
    }

    // MARK: Screen Sharing through SSH

    func closeTunnel(_ r: inout CopyRecord) {
        if let t = r.tunnel { t.process.stop(runner: runner) }
        r.tunnel = nil
    }
    /// Forwards a loopback port of the Mac to the guest's Screen Sharing. The forward is an ssh process this
    /// program starts and records; it is the only way in, because the guest firewall lets only SSH through.
    public func openScreenTunnel(_ name: String, spawn: (String, [String]) throws -> Int32 = CopyManager.spawnDetached) throws -> Int {
        var r = try load(name)
        guard r.profile == .desktop else { throw UTMError("\(name) does not use the desktop profile") }
        let session = try ssh(r)
        closeTunnel(&r)
        guard let port = Network.freeLoopbackPort(in: 5901...5999) else { throw UTMError("no free local port between 5901 and 5999") }
        var options = session.options
        if let i = options.firstIndex(of: "StrictHostKeyChecking=accept-new") { options[i] = "StrictHostKeyChecking=yes" }
        let pid = try spawn("/usr/bin/ssh", ["-N", "-o", "ExitOnForwardFailure=yes"] + options + ["-L", "127.0.0.1:\(port):127.0.0.1:5900", session.destination])
        var open = false
        for _ in 0..<20 { if Network.portOpen("127.0.0.1", port, timeout: 1, runner: runner) { open = true; break }; sleep(0.5) }
        guard open, let process = OwnedProcess.record(pid: pid, runner: runner) else {
            _ = kill(pid, SIGTERM)
            throw UTMError("the forward to \(name) did not come up; is Screen Sharing on in the copy?")
        }
        // Until the record names the forward, nothing else could close it: a failed save ends it here.
        r.tunnel = .init(process: process, port: port)
        do { try save(r) } catch { process.stop(runner: runner); throw error }
        return port
    }
    /// Starts a program that keeps running after this one ends, without a terminal.
    public static func spawnDetached(_ executable: String, _ arguments: [String]) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable); p.arguments = arguments
        p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run()
        return p.processIdentifier
    }
}
