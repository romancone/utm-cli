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
    public var seedDrive: String? = nil    // identifier of the first-boot seed drive: the only drive drop-seed detaches
    public var suppliedKey: String? = nil  // the public key file given at creation; nil when the copy made its own key
}

/// What Screen Sharing in a copy is, as the guest's helper reported it, and what became of the forward.
public struct ScreenSharingStatus: Equatable {
    public enum Forward: Equatable {
        case none                       // no forward was recorded
        case closed(port: Int)          // its process was running and has ended
        case notRunning(port: Int)      // a forward was recorded, but its process had ended before
        public var description: String {
            switch self {
            case .none: return "no forward was recorded"
            case .closed(let p): return "the forward on 127.0.0.1:\(p) is closed: its process has ended"
            case .notRunning(let p): return "the forward recorded on 127.0.0.1:\(p) was not running any more"
            }
        }
    }
    public let line: String             // the helper's status line
    public let enabled: Bool            // the copy's switch
    public let serviceLoaded: Bool      // the service runs in the guest: something listens there
    public let permission: String       // granted, missing(n/2) or unreadable: macOS's own consent for the service
    public var forward: Forward = .none
    /// Whether a viewer can show and control the desktop. A listener without the permission accepts a connection
    /// and shows nothing.
    public var consented: Bool { permission == "granted" }
    public init(line: String) {
        self.line = line
        let fields = line.split(separator: " ").map(String.init)
        enabled = fields.contains("screen_sharing=enabled")
        serviceLoaded = fields.contains("service=loaded")
        permission = fields.first { $0.hasPrefix("permission=") }.map { String($0.dropFirst("permission=".count)) } ?? ""
    }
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

    /// The record in the folder of that name. A record that names another copy is not this copy's: it is refused,
    /// so nothing is started, stopped or removed on the word of a record that was moved or copied.
    public func load(_ name: String) throws -> CopyRecord {
        guard Names.valid(name), let r = try? Files.readJSON(CopyRecord.self, from: recordFile(name)) else { throw UTMError("no copy named \(name)") }
        guard r.name == name else { throw UTMError("the record in \(directory(name).path) is of a copy named \(r.name), not \(name); nothing is done on its word") }
        return r
    }
    func save(_ r: CopyRecord) throws { try Files.writeJSON(r, to: recordFile(r.name)) }
    /// The copies whose records can be read. For listing only: decisions about identity use `records`.
    public func all() -> [CopyRecord] { ((try? entries()) ?? []).compactMap { try? load($0) } }
    /// The folders in the instances folder whose record cannot be read.
    public func unreadable() -> [String] { ((try? entries()) ?? []).filter { (try? load($0)) == nil } }
    /// The folders of the instances folder. A folder that does not exist yet holds no copy; one that cannot be
    /// listed is an error, because copies whose records were not seen may hold any identity.
    public func entries() throws -> [String] {
        var info = stat()
        if lstat(data.instances.path, &info) != 0 && errno == ENOENT { return [] }
        do { return try FileManager.default.contentsOfDirectory(atPath: data.instances.path).filter { !$0.hasPrefix(".") }.sorted() }
        catch { throw UTMError("the copies in \(data.instances.path) cannot be listed (\(error.localizedDescription)), so a reused identity cannot be ruled out; nothing is created or started until then") }
    }
    /// One process at a time creates, finishes or removes the copy of a name. The lock is a file outside the
    /// copy's folder, so it is the same file before the folder exists and after it is gone, and the system drops
    /// it when its holder ends, however it ends. The caller gives it up with `unlockName`.
    func lockName(_ name: String) throws -> Int32 {
        let locks = data.instances.appendingPathComponent(".locks")
        try Files.makeDirectory(locks)
        let fd = open(locks.appendingPathComponent("\(name).lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if fd >= 0 { close(fd) }
            throw UTMError("\(name) is being created or removed by another process")
        }
        return fd
    }
    /// Gives the name's lock up. It is released, not only closed: a program this process is starting at that
    /// moment holds a duplicate of the descriptor until it has started, and closing alone would leave the lock held
    /// for that long.
    func unlockName(_ fd: Int32) { flock(fd, LOCK_UN); close(fd) }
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
        // The name's lock is held from before the name is reserved to the end, so a removal or a second creation
        // of the same name cannot run beside this one.
        let lock = try lockName(name)
        defer { unlockName(lock) }
        // The name is reserved by creating its folder, which only one caller can do. A folder that is there
        // already is another copy, unless its record says its creation was never finished.
        var reservedNow = mkdir(folder.path, 0o700) == 0
        if !reservedNow {
            guard errno == EEXIST else { throw UTMError("cannot create \(folder.path): \(String(cString: strerror(errno)))") }
            // An empty folder is a reservation that ended before its record was written: nothing was planned yet.
            if Files.isDirectory(folder), (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == true { reservedNow = true }
            else {
                guard let earlier = try? load(name), earlier.state == .creating else { throw UTMError("a copy named \(name) exists already: \(folder.path)") }
            }
        }

        var record: CopyRecord
        if reservedNow {
            // The plan: everything that makes this copy a Mac of its own, decided once and written down first.
            let identifier = BundleConfig.newMachineIdentifier()
            record = CopyRecord(state: .creating, name: name, id: UUID().uuidString, screenSharing: false, base: base.path,
                                baseDigest: manifest.bundle.tree_sha256, mac: (0..<baseConfig.adapterCount).map { _ in BundleConfig.randomMAC() },
                                machineIdentifier: Digest.sha256(identifier), plannedMachineIdentifier: identifier, instanceID: UUID().uuidString.lowercased(),
                                baseIdentity: baseIdentity, created: Stamp.iso(), address: nil, seedAttached: true, tunnel: nil,
                                seedDrive: UUID().uuidString, suppliedKey: options.publicKey?.standardizedFileURL.path)
            do { try save(record) } catch { OwnedDirectory(url: folder).remove(); throw error }
        } else {
            record = try load(name)
            guard record.base == base.path, record.baseDigest == manifest.bundle.tree_sha256, record.baseIdentity == baseIdentity else {
                throw UTMError("the creation of \(name) was interrupted and was for another base (\(record.base)). Run it again with that one, or remove it with: utm-cli copy remove \(name)")
            }
            if let given = options.publicKey?.standardizedFileURL.path, given != record.suppliedKey {
                throw UTMError("the creation of \(name) was started with \(record.suppliedKey.map { "the key \($0)" } ?? "a key of its own"); it is finished with that one")
            }
            log("finishing the interrupted creation of \(name) with its recorded identity")
        }
        let identity = record.identity

        // A failure of a creation this call started removes what it made: its machine, if UTM holds it under this
        // copy's identifier and name, and then its folder. A failure while an earlier creation is being finished
        // removes nothing, and neither does an interruption: the record and whatever UTM holds stay as they are,
        // to be finished by the same command or removed with copy remove.
        do {
            try checkpoint("planned")
            let key = keyFile(name), publicKey = key.appendingPathExtension("pub")
            if let given = record.suppliedKey.map({ URL(fileURLWithPath: $0) }) {
                // Two steps, each done only if it is missing, so a creation interrupted between them is completed.
                if !Files.exists(publicKey) {
                    guard let text = try? Data(contentsOf: given) else { throw UTMError("cannot read the key \(given.path)") }
                    try Files.write(text, to: publicKey, mode: 0o644)
                }
                try checkpoint("key copied")
                // A key given without its private half is used through the SSH agent: nothing is linked then.
                let privateKey = given.deletingPathExtension().standardizedFileURL
                if given.pathExtension == "pub", Files.exists(privateKey), (try? FileManager.default.destinationOfSymbolicLink(atPath: key.path)) != privateKey.path {
                    try? FileManager.default.removeItem(at: key)
                    try FileManager.default.createSymbolicLink(at: key, withDestinationURL: privateKey)
                }
            } else if !Files.exists(publicKey) {
                try? FileManager.default.removeItem(at: key)
                try runner.require("making the copy's SSH key", "/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", name, "-f", key.path])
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
                guard let seedDrive = record.seedDrive else { throw UTMError("the record of \(name) names no seed drive") }
                let seedFile = config.attachSeed(identifier: seedDrive)
                try seed.writeImage(to: stage.appendingPathComponent("Data").appendingPathComponent(seedFile), scratch: staging, runner: runner)
                try config.write(to: stage)
                // What is written to the bundle is read back and compared, not assumed.
                guard try HardwareIdentity(config: try BundleConfig(bundle: stage)).same(as: identity) else { throw UTMError("the copy's configuration does not hold the identity it was given") }
                try checkpoint("staged")
                let got = try vm.importBundle(stage)
                guard got == record.id else {
                    // What was imported a moment ago is this call's to remove; if that fails, the machine is named.
                    do { try vm.delete(got) } catch { throw UTMError("UTM registered the copy under an unexpected identifier, \(got), and that machine could not be removed (\(error)); remove it in UTM") }
                    throw UTMError("UTM registered the copy under an unexpected identifier: \(got)")
                }
                try checkpoint("imported")
            }
            // What UTM holds is what was planned, before the copy is called ready and so before it can be started.
            try verifyRegistered(record)
            OwnedDirectory(url: folder.appendingPathComponent("staging")).remove()
            record.state = .ready; record.plannedMachineIdentifier = nil
            try save(record)
            return record
        } catch is Interruption { throw Interruption() } catch {
            let code = (error as? UTMError)?.code ?? 1
            guard reservedNow else {
                throw UTMError("\(error). The creation of \(name) is not finished; its record and what UTM holds for it are kept. Run the same command again, or remove it with: utm-cli copy remove \(name)", code: code)
            }
            do { try discard(record) } catch let cleanup {
                throw UTMError("\(error). What the creation made could not be removed (\(cleanup)); the record of \(name) is kept in \(folder.path), so it can be removed with: utm-cli copy remove \(name)", code: code)
            }
            throw error
        }
    }

    /// Removes what a copy consists of: its machine, if UTM holds it under this copy's identifier and name, and
    /// only then its folder. Any doubt is an error and leaves the folder: a listing that fails, a machine of
    /// another name, a deletion UTM refuses or does not carry out, a folder that cannot be removed. The record
    /// then still names the machine, so the removal can be tried again.
    func discard(_ r: CopyRecord) throws {
        if let info = try ownedMachine(r) {
            guard info.status == "stopped" else { throw UTMError("stop \(r.name) first") }
            try vm.delete(r.id)
            guard try ownedMachine(r) == nil else { throw UTMError("UTM still lists the machine \(r.id) of \(r.name) after deleting it") }
        }
        try OwnedDirectory(url: directory(r.name)).removeOrThrow()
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
        try closeTunnel(&r); try save(r)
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

    /// Detaches the first-boot seed drive of a stopped copy, and only that drive: the one whose identifier the
    /// copy's record names, found in the configuration UTM holds. Any other drive stays attached. It is refused
    /// until the copy has finished its first start, because the seed is what sets the copy up, and whenever the
    /// seed cannot be told apart for certain.
    public func dropSeed(_ name: String) throws {
        var r = try ready(name)
        guard r.seedAttached else { throw UTMError("the seed disk of \(name) is detached already") }
        guard r.address != nil else { throw UTMError("\(name) has not finished its first start, which needs the seed disk; start it once first") }
        guard let info = try ownedMachine(r), info.status == "stopped" else { throw UTMError("stop \(name) first") }
        guard let seed = r.seedDrive else { throw UTMError("the record of \(name) does not name its seed disk, so it cannot be told from other drives; nothing is detached") }
        let drives = try BundleConfig(bundle: try vm.registeredBundle(r.id)).drives
        let matches = drives.indices.filter { drives[$0].identifier.caseInsensitiveCompare(seed) == .orderedSame }
        // The machine has no drive with the seed's identifier: it was detached before, and only the record is behind.
        if matches.isEmpty { log("the seed disk of \(name) is no longer attached in UTM; its record now says so"); r.seedAttached = false; try save(r); return }
        guard matches.count == 1, let at = matches.first, at > 0, drives[at].readOnly, drives[at].image.hasSuffix(".iso") else {
            throw UTMError("the seed disk of \(name) cannot be told apart for certain among its \(drives.count) drives; nothing is detached")
        }
        let wanted = drives.map(\.identifier).filter { $0.caseInsensitiveCompare(seed) != .orderedSame }
        let left = try vm.removeDrive(r.id, drive: drives[at].identifier)
        guard left.map({ $0.lowercased() }) == wanted.map({ $0.lowercased() }) else {
            throw UTMError("after detaching the seed disk \(name) has the drives \(left.joined(separator: ", ")), not \(wanted.joined(separator: ", ")); check the machine in UTM")
        }
        r.seedAttached = false; try save(r)
    }

    /// Removes a stopped copy: its machine in UTM, if it is still this copy's, and then its state folder. The
    /// name's lock is held throughout, so a creation of the same name cannot be finished beside the removal, and
    /// the record is read only once the lock is held.
    public func remove(_ name: String) throws {
        guard Names.valid(name), Files.exists(recordFile(name)) else { throw UTMError("no copy named \(name)") }
        let lock = try lockName(name)
        defer { unlockName(lock) }
        var r = try load(name)
        try closeTunnel(&r); try save(r)
        try discard(r)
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
    public func setScreenSharing(_ name: String, on: Bool) throws -> ScreenSharingStatus {
        var r = try ready(name)
        let session = try ssh(r)
        let output = try session.require("switching Screen Sharing \(on ? "on" : "off") in \(name)", "sudo -n \(CopyManager.screenHelper) \(on ? "enable" : "disable")")
        var status = ScreenSharingStatus(line: output.split(separator: "\n").last.map(String.init) ?? output)
        guard status.enabled == on, status.serviceLoaded == on, output.contains(on ? "screen_sharing=enabled" : "screen_sharing=disabled"), output.contains(on ? "service=loaded" : "service=not-loaded") else {
            throw UTMError("Screen Sharing was not switched \(on ? "on" : "off") in \(name): \(output)")
        }
        r.screenSharing = on; try save(r)
        // Off: the service is gone first, then the forward, and the forward counts as closed only once its
        // process has ended.
        if !on { status.forward = try closeTunnel(&r); try save(r) }
        return status
    }

    /// Ends the forward the record names and clears it from the record. The record is cleared only when the
    /// process is seen to have ended; one that does not end is an error and stays recorded.
    @discardableResult
    func closeTunnel(_ r: inout CopyRecord) throws -> ScreenSharingStatus.Forward {
        guard let t = r.tunnel else { return .none }
        let running = t.process.stop(runner: runner)
        if running {
            var ended = false
            for _ in 0..<20 where !ended { ended = !t.process.isAlive(runner: runner); if !ended { sleep(0.25) } }
            guard ended else { throw UTMError("the forward of \(r.name) on 127.0.0.1:\(t.port) (process \(t.process.pid)) did not end; it is still recorded") }
        }
        r.tunnel = nil
        return running ? .closed(port: t.port) : .notRunning(port: t.port)
    }
    /// The first bytes Screen Sharing sends through the forward: "RFB" when the guest's service answers. An open
    /// local port alone says only that ssh listens on the Mac.
    public func screenGreeting(port: Int) -> String {
        String(runner.run("/usr/bin/nc", ["-w", "5", "127.0.0.1", String(port)], input: Data(), timeout: 15).stdout.prefix(3))
    }
    /// Forwards a loopback port of the Mac to the guest's Screen Sharing. The forward is an ssh process this
    /// program starts and records; it is the only way in, because the guest firewall lets only SSH through.
    public func openScreenTunnel(_ name: String, spawn: (String, [String]) throws -> Int32 = CopyManager.spawnDetached) throws -> Int {
        var r = try ready(name)
        let session = try ssh(r)
        try closeTunnel(&r)
        guard let port = Network.freeLoopbackPort(in: 5901...5999) else { throw UTMError("no free local port between 5901 and 5999") }
        var options = session.options
        if let i = options.firstIndex(of: "StrictHostKeyChecking=accept-new") { options[i] = "StrictHostKeyChecking=yes" }
        let pid = try spawn("/usr/bin/ssh", ["-N", "-o", "ExitOnForwardFailure=yes"] + options + ["-L", "127.0.0.1:\(port):127.0.0.1:5900", session.destination])
        var open = false
        for _ in 0..<20 { if Network.portOpen("127.0.0.1", port, timeout: 1, runner: runner) { open = true; break }; sleep(0.5) }
        guard open, let process = OwnedProcess.record(pid: pid, runner: runner) else {
            _ = kill(pid, SIGTERM)
            throw UTMError("the SSH forward to \(name) did not come up")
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
