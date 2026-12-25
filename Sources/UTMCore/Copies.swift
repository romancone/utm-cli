import Foundation

/// The record of one working copy, and the plan it is made from. It is written as soon as the copy's name is
/// reserved, in state `creating`, with the whole identity the copy will have. So a creation that is interrupted
/// can be finished later with the same identity, storage and first-boot seed, and is never finished with others.
public struct CopyRecord: Codable, Equatable {
    public enum State: String, Codable { case creating, ready }
    public struct Tunnel: Codable, Equatable { public let process: OwnedProcess; public let port: Int }
    public var state: State
    public var name: String
    public var id: String                  // UTM's identifier of the machine: the identity checked before any cleanup
    public var screenSharing: Bool         // as last switched through this program; the guest holds the truth
    public var base: String                // the sealed bundle it was cloned from
    public var baseDigest: String
    public var mac: [String]
    public var machineIdentifier: String   // SHA-256 of the copy's own Apple machine identifier
    public var plannedMachineIdentifier: Data?   // the identifier itself, kept only until the machine is registered
    public var instanceID: String          // the first-boot binding, with the copy's SSH key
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
    /// The copies whose records can be read. For listing only: decisions about identity use `records`.
    public func all() -> [CopyRecord] { entries().compactMap { try? load($0) } }
    /// The folders in the instances folder whose record cannot be read.
    public func unreadable() -> [String] { entries().filter { (try? load($0)) == nil } }
    func entries() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: data.instances.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }
    /// Every other copy's record, for the identity comparison. A folder whose record cannot be read may hold any
    /// identity, so it is an error, never "no copy": nothing is created or started past it.
    func records(except name: String) throws -> [CopyRecord] {
        try entries().filter { $0 != name }.map { entry in
            guard let r = try? Files.readJSON(CopyRecord.self, from: data.instances.appendingPathComponent(entry).appendingPathComponent("copy.json")), r.name == entry else {
                throw UTMError("the identity record of \(data.instances.appendingPathComponent(entry).path) cannot be read, so a reused identity cannot be ruled out. Repair it or remove that folder; nothing is created or started until then")
            }
            return r
        }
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
    /// Thrown by `checkpoint` to stand for a creation that stops where it is: a killed process, a crash, a power
    /// cut. Nothing is cleaned up after it, exactly as nothing would be.
    struct Interruption: Error {}
    /// Called between the steps of a creation. Tests interrupt a creation here.
    var checkpoint: (String) throws -> Void = { _ in }

    /// A writable clone of a sealed base, registered in UTM with its own identifier, hardware address, Apple
    /// machine identifier, SSH key and first-boot seed. The base is only read.
    ///
    /// The name is reserved and the copy's whole identity is recorded before anything is cloned. A creation that
    /// fails removes what it made. A creation that is interrupted leaves its record; the same call again finishes
    /// it with the recorded identity, the same key and the same seed, and adopts the machine if UTM already holds
    /// it. It never makes a second machine or a second identity for the same record.
    @discardableResult
    public func create(base: URL, name: String, options: CreateOptions = CreateOptions()) throws -> CopyRecord {
        guard Names.valid(name) else { throw UTMError("use a host name of 1 to 63 lower-case letters, digits or hyphens: \(name)", code: 2) }
        let base = base.standardizedFileURL
        let manifest = try BaseManifest.load(forBundle: base)
        guard Files.exists(base.appendingPathComponent("config.plist")) else { throw UTMError("not a UTM bundle: \(base.path)") }
        let baseConfig = try BundleConfig(bundle: base)
        guard baseConfig.backend == "Apple" else { throw UTMError("\(base.lastPathComponent) is not a macOS base") }
        let baseIdentity = try HardwareIdentity(config: baseConfig)

        try Files.makeDirectory(data.instances)
        let folder = directory(name)
        // The name is reserved by creating its folder, which only one caller can do. A folder that is there
        // already is another copy, unless its record says its creation was never finished.
        let reservedNow = mkdir(folder.path, 0o700) == 0
        if !reservedNow {
            guard errno == EEXIST, let earlier = try? load(name), earlier.state == .creating else {
                throw UTMError("a copy named \(name) exists already: \(folder.path)")
            }
        }
        // One process at a time works on a creation. The system drops the lock when its holder ends, however it ends.
        let lock = open(folder.appendingPathComponent(".lock").path, O_CREAT | O_RDWR, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            if lock >= 0 { close(lock) }
            throw UTMError("\(name) is being created by another process")
        }
        defer { close(lock) }

        var record: CopyRecord
        if reservedNow {
            // The plan: everything that makes this copy a Mac of its own, decided once and written down first.
            let identifier = BundleConfig.newMachineIdentifier()
            record = CopyRecord(state: .creating, name: name, id: UUID().uuidString, screenSharing: false, base: base.path,
                                baseDigest: manifest.bundle.tree_sha256, mac: (0..<baseConfig.adapterCount).map { _ in BundleConfig.randomMAC() },
                                machineIdentifier: Digest.sha256(identifier), plannedMachineIdentifier: identifier, instanceID: UUID().uuidString.lowercased(),
                                baseIdentity: baseIdentity, created: Stamp.iso(), address: nil, seedAttached: true, tunnel: nil)
            do { try save(record) } catch { OwnedDirectory(url: folder).remove(); throw error }
        } else {
            record = try load(name)
            guard record.base == base.path, record.baseDigest == manifest.bundle.tree_sha256, record.baseIdentity == baseIdentity else {
                throw UTMError("the creation of \(name) was interrupted and was for another base (\(record.base)). Run it again with that one, or remove it with: utm-cli copy remove \(name)")
            }
            log("finishing the interrupted creation of \(name) with its recorded identity")
        }
        let identity = record.identity

        // From here a failure removes what this copy consists of: its machine, if UTM holds it under this copy's
        // identifier and name, and its folder. An interruption removes nothing.
        var done = false, interrupted = false
        defer {
            if !done && !interrupted {
                if (try? ownedMachine(record)) != nil { try? vm.delete(record.id) }
                OwnedDirectory(url: folder).remove()
            }
        }
        do {
            try checkpoint("planned")
            let key = keyFile(name), publicKey = key.appendingPathExtension("pub")
            if !Files.exists(publicKey) {
                if let given = options.publicKey {
                    try FileManager.default.copyItem(at: given, to: publicKey)
                    let privateKey = given.deletingPathExtension()
                    if given.pathExtension == "pub", Files.exists(privateKey) { try FileManager.default.createSymbolicLink(at: key, withDestinationURL: privateKey.standardizedFileURL) }
                } else {
                    try? FileManager.default.removeItem(at: key)
                    try runner.require("making the copy's SSH key", "/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", name, "-f", key.path])
                }
            }
            let seed = try Seed(hostname: name, publicKey: Files.text(publicKey) ?? "", instanceID: record.instanceID)
            // The gate, before UTM sees the copy and so before any boot: nothing inherited from the base, nothing
            // shared with another copy, and no other copy whose identity is unknown.
            if let why = identity.refusal(against: [baseIdentity] + (try records(except: name)).map(\.identity)) { throw UTMError("refused before first boot: \(why)") }

            if try ownedMachine(record) != nil {
                // UTM registered the machine before the interruption. It is this copy's storage now: it is kept,
                // not imported a second time.
                log("UTM already holds the machine of \(name); it is kept")
            } else {
                guard let identifier = record.plannedMachineIdentifier, Digest.sha256(identifier) == record.machineIdentifier else {
                    throw UTMError("the record of \(name) no longer holds its planned Apple machine identifier")
                }
                if !options.skipBaseCheck {
                    log("comparing the base with its manifest")
                    guard try Digest.tree(base).digest == manifest.bundle.tree_sha256 else { throw UTMError("the base does not match its manifest: \(base.path)") }
                }
                // The clone is made writable before UTM sees it: UTM keeps the permissions of what it imports, and
                // a read-only machine in UTM can be neither cloned nor removed. A clone left by an interrupted
                // creation was never started, so it is made again from the base.
                let staging = folder.appendingPathComponent("staging")
                OwnedDirectory(url: staging).remove()
                try Files.makeDirectory(staging)
                let stage = staging.appendingPathComponent("\(name).utm")
                try runner.require("cloning the base", "/bin/cp", ["-cR", base.path, stage.path], timeout: 1800)
                Files.setWritable(stage, true)
                guard try CopyManager.readOnlyEntries(stage).isEmpty else { throw UTMError("the clone still has read-only files; it is not imported") }
                var config = try BundleConfig(bundle: stage)
                try config.apply(name: name, uuid: record.id, mac: record.mac, machineIdentifier: identifier)
                let seedFile = config.attachSeed()
                try seed.writeImage(to: stage.appendingPathComponent("Data").appendingPathComponent(seedFile), scratch: staging, runner: runner)
                try config.write(to: stage)
                // What is written to the bundle is read back and compared, not assumed.
                guard try HardwareIdentity(config: try BundleConfig(bundle: stage)).same(as: identity) else { throw UTMError("the copy's configuration does not hold the identity it was given") }
                try checkpoint("staged")
                let got = try vm.importBundle(stage)
                guard got == record.id else {
                    try? vm.delete(got)
                    throw UTMError("UTM registered the copy under an unexpected identifier: \(got)")
                }
                try checkpoint("imported")
            }
            // What UTM holds is what was planned, before the copy is called ready and so before it can be started.
            try verifyRegistered(record)
            OwnedDirectory(url: folder.appendingPathComponent("staging")).remove()
            record.state = .ready; record.plannedMachineIdentifier = nil
            try save(record)
            done = true
            return record
        } catch is Interruption { interrupted = true; throw Interruption() }
    }

    /// The hardware identity of the machine as UTM holds it, read from the bundle UTM registered, must be the one
    /// in the copy's record. A record alone says what the copy was given, not what it would boot with.
    func verifyRegistered(_ r: CopyRecord) throws {
        let bundle = try vm.registeredBundle(r.id)
        let config: BundleConfig, effective: HardwareIdentity
        do { config = try BundleConfig(bundle: bundle); effective = try HardwareIdentity(config: config) }
        catch { throw UTMError("the configuration UTM holds for \(r.name) cannot be read (\(error)); its hardware identity cannot be verified") }
        guard config.name == r.name else { throw UTMError("the machine UTM holds under the identifier of \(r.name) is named \(config.name)") }
        guard effective.same(as: r.identity) else {
            var changed: [String] = []
            if effective.uuid.lowercased() != r.id.lowercased() { changed.append("UTM identifier") }
            if effective.mac.map({ $0.lowercased() }) != r.mac.map({ $0.lowercased() }) { changed.append("hardware address") }
            if effective.machineIdentifier.lowercased() != r.machineIdentifier.lowercased() { changed.append("Apple machine identifier") }
            throw UTMError("the machine UTM holds for \(r.name) does not have the identity the copy was given: \(changed.joined(separator: ", ")) differ")
        }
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

    /// A copy whose creation was finished. One that was interrupted is not started, stopped or used.
    func ready(_ name: String) throws -> CopyRecord {
        let r = try load(name)
        guard r.state == .ready else { throw UTMError("the creation of \(name) was interrupted. Finish it with the same copy create command, or remove it with: utm-cli copy remove \(name)") }
        return r
    }

    // MARK: Lifecycle

    /// Starts a copy and waits for SSH with its key. The first start sets the copy up and restarts it once.
    @discardableResult
    public func start(_ name: String, show: Bool = false, waitSeconds: Int = 420) throws -> (address: String, seconds: Int, hostKey: String) {
        var r = try ready(name)
        guard let info = try ownedMachine(r) else { throw UTMError("UTM no longer lists \(name)") }
        guard info.status == "stopped" else { throw UTMError("\(name) is not stopped (\(info.status))") }
        // Before every boot: the identity this copy was given is still its own alone, no other copy's identity is
        // unknown, and the machine UTM holds still has exactly that identity.
        if let why = r.identity.refusal(against: [r.baseIdentity] + (try records(except: name)).map(\.identity)) { throw UTMError("\(name) is not started: \(why)") }
        do { try verifyRegistered(r) } catch let e as UTMError { throw UTMError("\(name) is not started: \(e.message)") }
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
    /// unattended guest ignores or answers with a confirmation window. So the copy is shut down over SSH if its
    /// account may do that (a standard account, as every copy has, may not), then asked, then forced after its disks
    /// are flushed.
    @discardableResult
    public func stop(_ name: String) throws -> StopOutcome {
        var r = try ready(name)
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
        var r = try ready(name)
        guard let info = try ownedMachine(r), info.status == "stopped" else { throw UTMError("stop \(name) first") }
        guard try vm.keepFirstDriveOnly(r.id) == 1 else { throw UTMError("the seed disk is still attached") }
        r.seedAttached = false; try save(r)
    }

    /// Removes a stopped copy: its machine in UTM, if it is still this copy's, and then its state folder.
    public func remove(_ name: String) throws {
        var r = try load(name)
        if r.state == .creating {
            // Not while another process is still creating it.
            let lock = open(directory(name).appendingPathComponent(".lock").path, O_CREAT | O_RDWR, 0o600)
            guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { if lock >= 0 { close(lock) }; throw UTMError("\(name) is being created by another process") }
            close(lock)
        }
        closeTunnel(&r)
        if let info = try ownedMachine(r) {
            guard info.status == "stopped" else { throw UTMError("stop \(name) first") }
            try vm.delete(r.id)
        }
        OwnedDirectory(url: directory(name)).remove()
    }

    public func credential(_ name: String) throws -> String {
        try ssh(try ready(name)).require("reading the copy's password", "cat /var/db/utm-base/credential")
    }

    // MARK: Screen Sharing through SSH

    static let screenHelper = "\(BaseBuilder.guestLib)/utm-base-desktop"
    /// Switches Screen Sharing in a running copy, over SSH. The copy's account may run the guest's helper for this
    /// and nothing else as root. The setting stays across restarts until it is switched off. Returns the helper's
    /// status line. Switching on fails unless the service is then running: the helper starts it only behind the
    /// guest firewall.
    @discardableResult
    public func setScreenSharing(_ name: String, on: Bool) throws -> String {
        var r = try ready(name)
        let session = try ssh(r)
        if !on { closeTunnel(&r) }
        let status = try session.require("switching Screen Sharing \(on ? "on" : "off") in \(name)", "sudo -n \(CopyManager.screenHelper) \(on ? "enable" : "disable")")
        let fields = Set(status.split(separator: "\n").last?.split(separator: " ").map(String.init) ?? [])
        let wanted: Set<String> = on ? ["screen_sharing=enabled", "service=loaded"] : ["screen_sharing=disabled", "service=not-loaded"]
        guard wanted.isSubset(of: fields) else { throw UTMError("Screen Sharing was not switched \(on ? "on" : "off") in \(name): \(status)") }
        r.screenSharing = on; try save(r)
        return status.split(separator: "\n").last.map(String.init) ?? status
    }

    func closeTunnel(_ r: inout CopyRecord) {
        if let t = r.tunnel { t.process.stop(runner: runner) }
        r.tunnel = nil
    }
    /// Forwards a loopback port of the Mac to the guest's Screen Sharing. The forward is an ssh process this
    /// program starts and records; it is the only way in, because the guest firewall lets only SSH through.
    public func openScreenTunnel(_ name: String, spawn: (String, [String]) throws -> Int32 = CopyManager.spawnDetached) throws -> Int {
        var r = try ready(name)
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
            throw UTMError("the forward to \(name) did not come up; switch Screen Sharing on in the copy first")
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
