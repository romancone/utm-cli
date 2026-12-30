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
    public var guest: GuestKind? = nil     // nil in a record written before Ubuntu instances existed: a macOS copy
    public var sshPort: Int? = nil         // an Ubuntu instance's SSH port on the Mac's loopback address
    public var plan: LaunchPlan? = nil     // what the instance was created from; its settings may change later
    public var firstBoot: String? = nil    // when the guest was seen to have finished its first boot as this instance
    public var applied: String? = nil      // digest of the application files and environment last handed to the guest
    public var forwards: [PortForward]? = nil     // the application's interfaces as forwarded to this Mac's loopback
    public var fixedPorts: [String: Int]? = nil   // client ports the user fixed, by guest port; a client-side choice only
    public var guide: String? = nil        // where the application's guide is, as the caller named it at creation
    public var lastPorts: [Int: Int]? = nil       // the client port each guest port last had, tried first when a forward is opened again
    public var checks: [String: String]? = nil    // the caller's check of an interface, by its name: a path under its address
    public var login: String? = nil        // the instance's account; nil in a record written before every guest used the same name
    public var workspace: WorkspaceState? = nil   // the Web mode as last switched through this program; the guest holds the truth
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
    var kind: GuestKind { guest ?? .macos }
    /// The account of the instance. An instance made before every guest used the same name keeps the one it has.
    var account: String { login ?? kind.earlierLogin }
    /// The record's identity as a binding. The Apple machine identifier itself is in it only until the machine is registered.
    var binding: IdentityBinding {
        IdentityBinding(name: name, guest: kind, instanceID: instanceID, hardware: identity, machineIdentifier: plannedMachineIdentifier, seedDrive: seedDrive ?? "", sshPort: sshPort)
    }
}

/// What starting an instance came to.
public struct StartResult: Equatable, Codable {
    public let address: String          // where SSH answers: the guest's address, or the Mac's loopback address
    public let port: Int
    public let seconds: Int             // from the request to an accepted key
    public let hostKey: String
    public let alreadyRunning: Bool     // the instance was running; nothing was started
    public let firstBoot: Bool          // this start was the one that set the instance up
    public let application: String?     // what was done about the selected application, or nil for a bare guest
    public var connections: [Connection]? = nil   // the application's interfaces as reachable from this Mac
}

/// One instance as it is, read at the moment of asking: the record's side and the adapter's side, and whether
/// they agree. Reading it changes nothing.
public struct Observation: Equatable, Codable {
    public let name: String
    public let id: String
    public let guest: GuestKind
    public let recorded: String             // creating, ready
    public let power: String                // the adapter's status, or "absent" when it lists no such machine
    public let identity: String             // matches, differs: <what>, unreadable: <why>, absent
    public let base: String
    public let application: String?
    public let address: String?
    public let sshPort: Int?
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
    /// Whether the guest itself shut down, as opposed to having its power cut.
    public var graceful: Bool { !wasForced }
}

/// The one owner of working copies: their names, state folders, machines in UTM and forwarding processes.
/// It creates, starts, stops and removes only what its own records name, and checks UTM's side before it removes.
public final class CopyManager {
    public static let login = BaseBuilder.login
    let runner: CommandRunner
    let vm: VMAdapter
    let data: DataRoot
    let registry: IdentityRegistry
    public var log: (String) -> Void = { _ in }
    public var sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    /// Called once an instance that this call started answers on SSH. The core shows nothing itself; a front end
    /// with windows may tidy them here.
    public var afterStart: (String) -> Void = { _ in }
    /// Called once an instance is confirmed stopped by `stop` or `shutdownAndRelease` (not between the two halves
    /// of a restart). A front end with windows may put the stopped machine's away here.
    public var afterStop: (String) -> Void = { _ in }

    /// The adapter runs the machines, the data root holds the instances' state and the registry their
    /// identities. All three are the caller's; without a registry the identities are kept in the data root.
    public init(runner: CommandRunner, vm: VMAdapter, data: DataRoot, registry: IdentityRegistry? = nil) {
        self.runner = runner; self.vm = vm; self.data = data
        self.registry = registry ?? FileIdentityRegistry(directory: data.instances.appendingPathComponent(".identities"))
    }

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
    /// Runs one operation on an instance while holding its name's lock, so no other operation on the same name
    /// runs beside it, in this process or another: a second one is refused at once and changes nothing. The
    /// record is read inside, after the lock is held, so an operation never acts on what an earlier one left behind.
    func exclusively<T>(_ name: String, _ body: () throws -> T) throws -> T {
        guard Names.valid(name) else { throw UTMError(.invalidInput, "no copy named \(name)") }
        let lock = try lockName(name)
        defer { unlockName(lock) }
        return try body()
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
            throw UTMError(.state, "another operation on \(name) is in progress; it is not started a second time, and nothing was changed")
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
    /// Every other instance's identity: what the registry keeps, and the record of any instance the registry
    /// does not know (one made before identities were kept there).
    func others(except name: String) throws -> [IdentityBinding] {
        var out = try registry.bindings().filter { $0.name != name }
        let known = Set(out.map(\.name))
        for r in try records(except: name) where !known.contains(r.name) { out.append(r.binding) }
        return out
    }
    public func ssh(_ r: CopyRecord) throws -> GuestSSH {
        if r.kind.isLinux {
            guard let port = r.sshPort else { throw UTMError(.missingData, "the record of \(r.name) names no SSH port") }
            return GuestSSH(user: r.account, host: "127.0.0.1", port: port, key: keyFile(r.name), knownHosts: knownHosts(r.name), runner: runner)
        }
        guard let address = r.address else { throw UTMError(.state, "\(r.name) has not been started yet") }
        return GuestSSH(user: r.account, host: address, key: keyFile(r.name), knownHosts: knownHosts(r.name), runner: runner)
    }

    // MARK: Create

    public struct CreateOptions {
        public var publicKey: URL?
        public var skipBaseCheck = false
        /// A finished instance of the same name and the same inputs is an error, not the answer to a retry.
        public var existingIsError = false
        /// Where the application's guide is, kept with the instance and shown with its addresses.
        public var guide: String?
        public init() {}
    }
    /// Thrown by `checkpoint` to stand for a creation that stops where it is: a killed process, a crash, a power
    /// cut. Nothing is cleaned up after it, exactly as nothing would be.
    public struct Interruption: Error { public init() {} }
    /// Called between the steps of a creation: "planned", "key copied", "staged", "imported". A caller's tests
    /// interrupt a creation here by throwing `Interruption`.
    public var checkpoint: (String) throws -> Void = { _ in }

    /// A macOS copy of a sealed base with the base's own resources and no application: the plan is made here.
    @discardableResult
    public func create(base: URL, name: String, options: CreateOptions = CreateOptions()) throws -> CopyRecord {
        guard Names.valid(name) else { throw UTMError(.invalidInput, "use a host name of 1 to 63 lower-case letters, digits or hyphens: \(name)", code: 2) }
        let base = base.standardizedFileURL
        _ = try BaseManifest.load(forBundle: base)
        guard Files.exists(base.appendingPathComponent("config.plist")) else { throw UTMError(.missingData, "not a UTM bundle: \(base.path)") }
        let config = try BundleConfig(bundle: base)
        guard config.backend == "Apple" else { throw UTMError(.incompatible, "\(base.lastPathComponent) is not a macOS base") }
        let verified = try ArtifactVerifier(runner: runner).verifyLocal(bundle: base, deep: false)
        var o = options; o.existingIsError = true
        return try create(plan: try Planner.plan(name: name, base: verified, baseResources: Resources(cpuCores: config.cpuCores, memoryMiB: config.memoryMiB)), base: verified, options: o)
    }

    /// A writable clone of a verified base, registered with the adapter with its own identity, resources, SSH
    /// key and first-boot image. The base is only read.
    ///
    /// The name is reserved and the instance's whole identity is kept before anything is cloned. A creation that
    /// fails removes what it made. A creation that is interrupted leaves its record; the same call again finishes
    /// it with the kept identity, the same key and the same first-boot image, and adopts the machine if the
    /// adapter already holds it. The same call for a finished instance changes nothing and returns it. Other
    /// inputs under the same name are refused. It never makes a second machine or a second identity for a name.
    @discardableResult
    public func create(plan: LaunchPlan, base verified: VerifiedBase, options: CreateOptions = CreateOptions()) throws -> CopyRecord {
        guard Names.valid(plan.name) else { throw UTMError(.invalidInput, "use a host name of 1 to 63 lower-case letters, digits or hyphens: \(plan.name)", code: 2) }
        try Files.makeDirectory(data.instances)
        // The name's lock is held from before the name is reserved to the end, so a removal or a second creation
        // of the same name cannot run beside this one.
        let lock = try lockName(plan.name)
        defer { unlockName(lock) }
        return try createLocked(plan: plan, base: verified, options: options)
    }
    /// The same for a caller that holds the name's lock.
    func createLocked(plan: LaunchPlan, base verified: VerifiedBase, options: CreateOptions) throws -> CopyRecord {
        let name = plan.name, guest = plan.guest
        guard Names.valid(name) else { throw UTMError(.invalidInput, "use a host name of 1 to 63 lower-case letters, digits or hyphens: \(name)", code: 2) }
        guard verified.guest == guest, verified.pin == plan.base, verified.treeSHA256 == plan.baseTreeSHA256 else { throw UTMError(.conflictingInputs, "the plan of \(name) was made for another base than \(verified.bundle)") }
        // Before the name is reserved and so before anything is written: a plan is kept in the instance's record.
        // A plan can be changed after planning, so its markers are checked here again.
        try LaunchInputs.refuseMalformedSecrets(plan.secrets ?? [])
        try LaunchInputs.refuseSecretValues(settings: plan.settings, secrets: plan.secrets ?? [])
        let base = verified.bundleURL.standardizedFileURL
        guard Files.exists(base.appendingPathComponent("config.plist")) else { throw UTMError(.missingData, "not a UTM bundle: \(base.path)") }
        let baseConfig = try BundleConfig(bundle: base)
        guard baseConfig.backend == guest.bundleBackend else { throw UTMError(.incompatible, "\(base.lastPathComponent) is not a \(guest.rawValue) base") }
        let baseIdentity = try HardwareIdentity(config: baseConfig)

        try Files.makeDirectory(data.instances)
        let folder = directory(name)
        // The name is reserved by creating its folder, which only one caller can do. A folder that is there
        // already is another instance, unless its record says its creation was never finished.
        var reservedNow = mkdir(folder.path, 0o700) == 0
        if !reservedNow {
            guard errno == EEXIST else { throw UTMError("cannot create \(folder.path): \(String(cString: strerror(errno)))") }
            // An empty folder is a reservation that ended before its record was written: nothing was planned yet.
            if Files.isDirectory(folder), (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.isEmpty == true { reservedNow = true }
            else {
                guard let earlier = try? load(name) else { throw UTMError(.state, "a copy named \(name) exists already: \(folder.path)") }
                if earlier.state == .ready {
                    // A retry of a call that finished: the same inputs find the instance they made.
                    guard !options.existingIsError else { throw UTMError(.state, "a copy named \(name) exists already: \(folder.path)") }
                    try sameInputs(earlier, plan: plan, base: base, baseIdentity: baseIdentity, key: options.publicKey)
                    return earlier
                }
            }
        }

        var record: CopyRecord
        if reservedNow {
            // The plan: everything that makes this instance a machine of its own, decided once and kept first.
            // The registry answers with the identity of an earlier attempt at this name, if it holds one.
            let binding: IdentityBinding
            do {
                let taken = Set(try others(except: name).compactMap(\.sshPort))
                binding = try registry.reserveOrLoad(name, candidate: try Identities.generate(name: name, guest: guest, adapters: baseConfig.adapterCount, takenPorts: taken))
                guard binding.name == name, binding.guest == guest, binding.hardware.mac.count == baseConfig.adapterCount else {
                    throw UTMError(.identityConflict, "the identity kept for \(name) is of another kind of instance; release it or choose another name")
                }
            } catch { OwnedDirectory(url: folder).remove(); throw error }
            record = CopyRecord(state: .creating, name: name, id: binding.hardware.uuid, screenSharing: false, base: base.path,
                                baseDigest: plan.baseTreeSHA256, mac: binding.hardware.mac,
                                machineIdentifier: binding.hardware.machineIdentifier, plannedMachineIdentifier: binding.machineIdentifier, instanceID: binding.instanceID,
                                baseIdentity: baseIdentity, created: Stamp.iso(), address: nil, seedAttached: true, tunnel: nil,
                                seedDrive: binding.seedDrive, suppliedKey: options.publicKey?.standardizedFileURL.path,
                                guest: guest, sshPort: binding.sshPort, plan: plan)
            record.guide = options.guide
            record.login = GuestKind.login
            do { try save(record) } catch {
                // Nothing was made yet. If the identity cannot be released either, the error says so: it stays
                // kept for this name and `remove` releases it.
                let released: String
                do { try registry.release(name); released = "" } catch let second { released = ". Its identity could not be released (\(second)); it stays kept for \(name) until: utm-cli remove \(name)" }
                OwnedDirectory(url: folder).remove()
                throw UTMError("\(error)\(released)", code: (error as? UTMError)?.code ?? 1, kind: (error as? UTMError)?.kind ?? .other)
            }
        } else {
            record = try load(name)
            try sameInputs(record, plan: plan, base: base, baseIdentity: baseIdentity, key: options.publicKey)
            log("finishing the interrupted creation of \(name) with its recorded identity")
        }
        let binding = record.binding
        // Whether the adapter may hold a machine of this creation. Until then a failure has nothing of the
        // adapter's to remove, and its identifier, which may be the refused one, is never used to look.
        var adapterAsked = false

        // A failure of a creation this call started removes what it made: its machine, if the adapter holds it
        // under this instance's identifier and name, and then its folder and its kept identity. A failure while
        // an earlier creation is being finished removes nothing, and neither does an interruption: the record
        // and whatever the adapter holds stay as they are, to be finished by the same call or removed.
        do {
            try checkpoint("planned")
            let key = keyFile(name), publicKey = key.appendingPathExtension("pub")
            if let given = record.suppliedKey.map({ URL(fileURLWithPath: $0) }) {
                // Two steps, each done only if it is missing, so a creation interrupted between them is completed.
                if !Files.exists(publicKey) {
                    guard let text = try? Data(contentsOf: given) else { throw UTMError(.missingData, "cannot read the key \(given.path)") }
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
            // The gate, before the adapter sees the instance and so before any boot: nothing missing, nothing
            // inherited from the base, nothing shared with another instance, and no instance whose identity is unknown.
            if let why = Identities.refusal(binding, base: baseIdentity, others: try others(except: name)) { throw UTMError(.identityConflict, "refused before first boot: \(why)") }
            // The first-boot document is made, and so validated, before anything is cloned.
            let keyText = Files.text(publicKey) ?? ""
            let macSeed = guest == .macos ? try Seed(hostname: name, publicKey: keyText, instanceID: record.instanceID) : nil
            let cloudSeed = guest.isLinux ? try { var seed = try NoCloudSeed(hostname: name, publicKey: keyText, instanceID: record.instanceID, options: plan.firstBoot); seed.login = record.account; return seed }() : nil

            if !reservedNow, try ownedMachine(record) != nil {
                adapterAsked = true
                // The adapter registered the machine before the interruption. It is this instance's storage now:
                // it is kept, not imported a second time.
                log("UTM already holds the machine of \(name); it is kept")
            } else {
                if guest == .macos {
                    guard let identifier = record.plannedMachineIdentifier, Digest.sha256(identifier) == record.machineIdentifier else {
                        throw UTMError(.identityConflict, "the record of \(name) no longer holds its planned Apple machine identifier")
                    }
                }
                if !options.skipBaseCheck {
                    log("comparing the base with its manifest")
                    guard try Digest.tree(base).digest == plan.baseTreeSHA256 else { throw UTMError(.digestMismatch, "the base does not match its manifest: \(base.path)") }
                }
                // The clone is made writable before the adapter sees it: UTM keeps the permissions of what it
                // imports, and a read-only machine in UTM can be neither cloned nor removed. A clone left by an
                // interrupted creation was never started, so it is made again from the base.
                let staging = folder.appendingPathComponent("staging")
                OwnedDirectory(url: staging).remove()
                try Files.makeDirectory(staging)
                let stage = staging.appendingPathComponent("\(name).utm")
                try runner.require("cloning the base", "/bin/cp", ["-cR", base.path, stage.path], timeout: 1800)
                Files.setWritable(stage, true)
                guard try CopyManager.readOnlyEntries(stage).isEmpty else { throw UTMError("the clone still has read-only files; it is not imported") }
                var config = try BundleConfig(bundle: stage)
                try config.apply(name: name, uuid: record.id, mac: record.mac, machineIdentifier: record.plannedMachineIdentifier)
                config.setResources(cpuCores: plan.resources.cpuCores, memoryMiB: plan.resources.memoryMiB)
                if guest.isLinux {
                    guard let port = record.sshPort else { throw UTMError(.identityConflict, "the record of \(name) names no SSH port") }
                    try config.setLoopbackSSHForward(hostPort: port)
                }
                guard let seedDrive = record.seedDrive else { throw UTMError(.identityConflict, "the record of \(name) names no seed drive") }
                let seedFile = stage.appendingPathComponent("Data").appendingPathComponent(config.attachSeed(identifier: seedDrive))
                try macSeed?.writeImage(to: seedFile, scratch: staging, runner: runner)
                try cloudSeed?.writeImage(to: seedFile, scratch: staging, runner: runner)
                try config.write(to: stage)
                // What is written to the bundle is read back and compared, not assumed.
                let written = try BundleConfig(bundle: stage)
                guard try HardwareIdentity(config: written).same(as: record.identity) else { throw UTMError(.identityConflict, "the copy's configuration does not hold the identity it was given") }
                guard written.cpuCores == plan.resources.cpuCores, written.memoryMiB == plan.resources.memoryMiB else { throw UTMError("the copy's configuration does not hold the resources it was given") }
                try checkpoint("staged")
                adapterAsked = true
                let got = try vm.importBundle(stage)
                guard got == record.id else {
                    // What was imported a moment ago is this call's to remove; if that fails, the machine is named.
                    do { try vm.delete(got) } catch { throw UTMError(.adapter, "UTM registered the copy under an unexpected identifier, \(got), and that machine could not be removed (\(error)); remove it in UTM") }
                    throw UTMError(.adapter, "UTM registered the copy under an unexpected identifier: \(got)")
                }
                try checkpoint("imported")
            }
            // What the adapter holds is what was planned, before the instance is called ready and so before it can be started.
            try verifyRegistered(record)
            OwnedDirectory(url: folder.appendingPathComponent("staging")).remove()
            record.state = .ready; record.plannedMachineIdentifier = nil
            try save(record)
            return record
        } catch is Interruption { throw Interruption() } catch {
            let code = (error as? UTMError)?.code ?? 1, kind = (error as? UTMError)?.kind ?? .other
            guard reservedNow else {
                throw UTMError("\(error). The creation of \(name) is not finished; its record and what UTM holds for it are kept. Run the same command again, or remove it with: utm-cli copy remove \(name)", code: code, kind: kind)
            }
            do {
                if adapterAsked { try discard(record) }
                else { try registry.release(name); try OwnedDirectory(url: folder).removeOrThrow() }
            } catch let cleanup {
                throw UTMError("\(error). What the creation made could not be removed (\(cleanup)); the record of \(name) is kept in \(folder.path), so it can be removed with: utm-cli copy remove \(name)", code: code, kind: kind)
            }
            throw error
        }
    }

    /// A name stands for the inputs it was created with: the same base, the same plan apart from the
    /// application's settings, the same key. Anything else under the name is refused.
    func sameInputs(_ record: CopyRecord, plan: LaunchPlan, base: URL, baseIdentity: HardwareIdentity, key: URL?) throws {
        let unfinished = record.state == .creating
        let what = unfinished ? "the creation of \(record.name) was interrupted and" : "\(record.name) exists and"
        let hint = unfinished ? "Run it again with that one, or remove it with: utm-cli copy remove \(record.name)" : "Choose another name, or remove it first"
        guard record.base == base.path, record.baseDigest == plan.baseTreeSHA256, record.baseIdentity == baseIdentity else {
            throw UTMError(.conflictingInputs, "\(what) was for another base (\(record.base)). \(hint)")
        }
        if let earlier = record.plan, earlier.identityDigest != plan.identityDigest {
            var differs: [String] = []
            if earlier.resources != plan.resources { differs.append("resources") }
            if earlier.application != plan.application { differs.append("application") }
            if earlier.firstBoot != plan.firstBoot { differs.append("first-boot options") }
            throw UTMError(.conflictingInputs, "\(what) was for other inputs (\(differs.isEmpty ? "plan" : differs.joined(separator: ", "))). \(hint)")
        }
        if let earlier = record.plan, earlier.settings == plan.settings, earlier.secrets != plan.secrets || earlier.autostart != plan.autostart {
            throw UTMError(.conflictingInputs, "\(what) was for \(earlier.secrets != plan.secrets ? "other secret marks" : "another autostart choice"). \(hint)")
        }
        if let earlier = record.plan, earlier.settings != plan.settings {
            throw UTMError(.conflictingInputs, unfinished ? "\(what) was for other application settings. \(hint)"
                                                          : "\(what) has other application settings. Settings are fixed at creation; a VM with other settings is a new one: utm-cli replace \(record.name) --as <new name> --env KEY=VALUE")
        }
        if let given = key?.standardizedFileURL.path, given != record.suppliedKey {
            throw UTMError(.conflictingInputs, "\(what) was started with \(record.suppliedKey.map { "the key \($0)" } ?? "a key of its own"); it is finished with that one")
        }
    }

    /// Removes what a copy consists of: its machine, if UTM holds it under this copy's identifier and name, and
    /// only then its folder. Any doubt is an error and leaves the folder: a listing that fails, a machine of
    /// another name, a deletion UTM refuses or does not carry out, a folder that cannot be removed. The record
    /// then still names the machine, so the removal can be tried again.
    func discard(_ r: CopyRecord) throws {
        if let info = try ownedMachine(r) {
            guard info.status == "stopped" else { throw UTMError(.state, "stop \(r.name) first") }
            // The machine under this identifier and name must be seen to be the one this instance was given,
            // before the adapter is asked to delete anything. A configuration that cannot be read verifies
            // nothing, and one that holds another identity is not this instance's: either way nothing is
            // deleted and the record and the kept identity stay, so the removal can be tried again.
            let held: HardwareIdentity
            do { held = try HardwareIdentity(config: try BundleConfig(bundle: try vm.registeredBundle(r.id))) }
            catch { throw UTMError(.identityConflict, "the identity of the machine UTM holds as \(r.name) cannot be read (\(error)), so it is not verified to be this copy's; nothing is deleted") }
            guard held.same(as: r.identity) else {
                throw UTMError(.identityConflict, "the machine UTM holds as \(r.name) no longer has the identity this copy was given; nothing is deleted")
            }
            try vm.delete(r.id)
            guard try ownedMachine(r) == nil else { throw UTMError("UTM still lists the machine \(r.id) of \(r.name) after deleting it") }
        }
        // The identity is released while the record still names the instance: if the registry fails, the
        // removal can be tried again, and a later instance of the name never inherits this identity.
        try registry.release(r.name)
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
            throw UTMError(.identityConflict, "the machine UTM holds for \(r.name) does not have the identity the copy was given: \(changed.joined(separator: ", ")) differ")
        }
        if r.kind.isLinux {
            // The one way in is the loopback forward of the recorded port; anything else would open the guest elsewhere.
            guard let port = r.sshPort, config.forwards == [BundleConfig.Forward(hostAddress: "127.0.0.1", hostPort: port, guestPort: 22)] else {
                throw UTMError(.identityConflict, "the machine UTM holds for \(r.name) does not forward exactly 127.0.0.1:\(r.sshPort ?? 0) to its SSH port")
            }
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

    /// Where SSH of an instance answers right now, if it does: an Ubuntu guest on its loopback port, a macOS
    /// guest on the address the adapter reports, which can change across the guest's own restart.
    func reachableSession(_ r: CopyRecord) -> (address: String, session: GuestSSH)? {
        let host: String, port: Int
        if r.kind.isLinux { guard let p = r.sshPort else { return nil }; host = "127.0.0.1"; port = p }
        else { guard let ip = vm.ipv4(r.id) else { return nil }; host = ip; port = 22 }
        guard Network.portOpen(host, port, timeout: 2, runner: runner) else { return nil }
        let s = GuestSSH(user: r.account, host: host, port: port, key: keyFile(r.name), knownHosts: knownHosts(r.name), runner: runner)
        return s.reachable() ? (host, s) : nil
    }

    /// Starts an instance and waits for SSH with its key. Starting one that runs already starts nothing and
    /// succeeds once it answers. The first start sets the instance up; no later start does: the identity, the
    /// disk and the first-boot image are the ones of its creation. An instance with an application has it handed
    /// to the guest here, apart from the first boot; with `application` false that step is left for a later
    /// start, for a guest that first needs something the application reads.
    @discardableResult
    public func start(_ name: String, show: Bool = false, waitSeconds: Int = 420, application wanted: Bool = true, ports: [Int: Int]? = nil, checks: [String: String]? = nil, readySeconds: Int = 0) throws -> StartResult {
        try exclusively(name) { try startLocked(name, show: show, waitSeconds: waitSeconds, application: wanted, ports: ports, checks: checks, readySeconds: readySeconds) }
    }
    /// `ports` fixes client ports by guest port, replacing what was fixed before; nil keeps it. `checks` names, by
    /// interface, a path under its address that answers only when it works, replacing what was named before; nil
    /// keeps it. `readySeconds` is how long to wait for every interface to be reached; the instance stays up either way.
    func startLocked(_ name: String, show: Bool, waitSeconds: Int, application wanted: Bool, ports: [Int: Int]? = nil, checks: [String: String]? = nil, readySeconds: Int = 0) throws -> StartResult {
        var r = try ready(name)
        if let checks { try InterfaceProbe.validate(checks: checks, interfaces: try r.plan?.interfaces() ?? []) }
        if let ports {
            // Checked before anything boots: a port that cannot be had is the user's to change first. A port this
            // instance's own forward of the same guest port holds is its to keep; any other holder is a conflict.
            let mine = Dictionary((r.forwards ?? []).filter { $0.process.isAlive(runner: runner) }.map { ($0.clientPort, $0.guestPort) }, uniquingKeysWith: { first, _ in first })
            // Two guest ports on one port of this Mac is the user's mistake to hear about, not a table to build.
            var wanted: [Int: Int] = [:]
            for (g, c) in ports.sorted(by: { $0.key < $1.key }) {
                if let other = wanted[c] {
                    throw UTMError(.invalidInput, "the port \(c) on this Mac was given for two guest ports, \(other) and \(g). Each guest port needs a port of its own: give another with --port \(g)=<port>. Nothing was started or changed", code: 2)
                }
                wanted[c] = g
            }
            _ = try Forwarding.assign(guestPorts: orderedPorts(r), fixed: ports, isFree: { p in mine[p].map { $0 == wanted[p] } ?? Network.loopbackPortFree(p) }, anyFree: { Network.freeLoopbackPort(in: 20000...29999, except: $0) })
        }
        guard let info = try ownedMachine(r) else { throw UTMError(.adapter, "UTM no longer lists \(name)") }
        let alreadyRunning = info.status == "started"
        guard alreadyRunning || info.status == "stopped" else { throw UTMError(.state, "\(name) is not stopped (\(info.status))") }
        let began = Date()
        if !alreadyRunning {
            // A forward recorded for an earlier run leads nowhere once the machine has stopped, however it stopped.
            if r.forwards != nil { try closeForwards(&r); try save(r) }
            if r.workspace?.forward != nil { try closeWorkspaceForward(&r); try save(r) }
            // Before every boot: the identity this instance was given is still its own alone, no other
            // instance's identity is unknown, and the machine the adapter holds still has exactly that identity.
            if let why = Identities.refusal(r.binding, base: r.baseIdentity, others: try others(except: name)) { throw UTMError(.identityConflict, "\(name) is not started: \(why)") }
            do { try verifyRegistered(r) } catch let e as UTMError { throw UTMError("\(name) is not started: \(e.message)", code: e.code, kind: e.kind) }
            try vm.start(r.id)
        }
        let end = began.addingTimeInterval(TimeInterval(waitSeconds))
        var found: (address: String, session: GuestSSH)?
        while Date() < end {
            if let f = reachableSession(r) { found = f; break }
            sleep(1)
        }
        guard let (address, session) = found else { throw UTMError(.guest, "\(name) did not accept its key on SSH within \(waitSeconds) s; it is not ready") }
        r.address = address; try save(r)
        let firstBoot = r.firstBoot == nil
        if firstBoot { try confirmFirstBoot(&r, session: session) }
        // A macOS guest's desktop gets the agent that keeps Screen Sharing's picture current; a guest that does not
        // take it is still started.
        if r.kind == .macos, let agent = ScreenRefresh.ensure(session, login: r.account), agent.hasPrefix("installed") { log("\(name): screen refresh agent \(agent)") }
        if !alreadyRunning && !show { afterStart(name) }
        var application: String?
        if r.plan?.application != nil {
            if !wanted { application = "not handed to the guest (asked not to); start again to do it" }
            else {
                do { application = try applyApplication(&r, session: session) }
                catch let e as UTMError { throw UTMError("\(name) runs and answers on SSH, but its application did not start: \(e.message). Give the guest what the application needs, then start \(name) again", code: e.code, kind: e.kind) }
            }
        }
        var connections: [Connection]?
        if r.plan?.application != nil, r.applied != nil, !(try r.plan?.interfaces() ?? []).isEmpty {
            // The user's choice of client ports is kept only once the forwards are open with it.
            let earlier = r.fixedPorts
            if let ports { r.fixedPorts = ports.isEmpty ? nil : Dictionary(uniqueKeysWithValues: ports.map { (String($0.key), $0.value) }) }
            // Giving the fixed ports up means choosing afresh: the forwards are opened anew and no earlier number is preferred.
            if ports?.isEmpty == true { try closeForwards(&r); r.lastPorts = nil }
            do { try openForwards(&r, session: session) }
            catch { r.fixedPorts = earlier; try? save(r); throw error }
            if let checks { r.checks = checks.isEmpty ? nil : checks; try save(r) }
            connections = try connectionsLocked(r, session: session)
            // Waited for: every interface reached without a failure. Whether one that was only reached works is
            // not known here and is not waited for: more time would not show it.
            let end = Date().addingTimeInterval(TimeInterval(readySeconds))
            while r.plan?.startsAtBoot == true, connections?.allSatisfy(\.reached) == false, Date() < end { sleep(3); connections = try connectionsLocked(r, session: session) }
        }
        // An instance in the Web mode gets its workspace forward back; the guest kept the mode over the restart.
        if r.workspace?.web == true {
            do { if let why = try restoreWorkspaceForward(&r, session: session) { log("\(name): the workspace forward was not opened: \(why). The instance runs; utm-cli workspace \(name) status shows the service") } }
            catch let e as UTMError { log("\(name): the workspace forward was not opened: \(e.message). The instance runs; utm-cli workspace \(name) web opens it") }
        }
        return StartResult(address: address, port: session.port, seconds: Int(Date().timeIntervalSince(began)), hostKey: session.hostKeyFingerprint() ?? "",
                           alreadyRunning: alreadyRunning, firstBoot: firstBoot, application: application, connections: connections)
    }

    // MARK: Interfaces

    /// The distinct guest ports of the application's interfaces, in the order of their declaration.
    func orderedPorts(_ r: CopyRecord) -> [Int] {
        var out: [Int] = []
        for i in (try? r.plan?.interfaces()) ?? [] where !out.contains(i.guestPort) { out.append(i.guestPort) }
        return out
    }
    func heldForward(_ r: CopyRecord, client port: Int) -> Bool { (r.forwards ?? []).contains { $0.clientPort == port && $0.process.isAlive(runner: runner) } }
    /// How an ssh forward is started; a test replaces it.
    public var spawnForward: (String, [String]) throws -> Int32 = CopyManager.spawnDetached

    /// One ssh forward for each distinct guest port, on this Mac's loopback only. A forward that is still up and
    /// still wanted is kept; a missing or ended one is opened again; one that is no longer wanted is closed.
    func openForwards(_ r: inout CopyRecord, session: GuestSSH) throws {
        let wanted = orderedPorts(r)
        let fixed = Dictionary(uniqueKeysWithValues: (r.fixedPorts ?? [:]).compactMap { k, v in Int(k).map { ($0, v) } })
        var kept: [PortForward] = []
        // A forward that ended keeps its number: the address the user was given stays the address, if the port can still be had.
        let before = Dictionary((r.forwards ?? []).map { ($0.guestPort, $0.clientPort) }, uniquingKeysWith: { first, _ in first }).merging(r.lastPorts ?? [:]) { now, _ in now }
        for f in r.forwards ?? [] {
            let stays = wanted.contains(f.guestPort) && (fixed[f.guestPort] ?? f.clientPort) == f.clientPort && !kept.contains { $0.guestPort == f.guestPort }
                && f.process.isAlive(runner: runner) && Network.portOpen("127.0.0.1", f.clientPort, timeout: 1, runner: runner)
            if stays { kept.append(f) } else if f.process.stop(runner: runner) {
                for _ in 0..<20 where f.process.isAlive(runner: runner) { sleep(0.25) }
                // One that does not end keeps its record: nothing else says whose process it is.
                guard !f.process.isAlive(runner: runner) else {
                    throw UTMError(.state, "the earlier forward of \(r.name) on 127.0.0.1:\(f.clientPort) (process \(f.process.pid)) did not end; it is still recorded and no new one is opened beside it")
                }
            }
        }
        r.forwards = kept.isEmpty ? nil : kept; r.lastPorts = before.isEmpty ? nil : before; try save(r)
        let missing = wanted.filter { g in !kept.contains { $0.guestPort == g } }
        guard !missing.isEmpty else { return }
        let taken = Set(kept.map(\.clientPort))
        let assigned = try Forwarding.assign(guestPorts: missing, fixed: fixed.filter { missing.contains($0.key) }, preferred: before, isFree: { !taken.contains($0) && Network.loopbackPortFree($0) },
                                             anyFree: { Network.freeLoopbackPort(in: 20000...29999, except: $0.union(taken)) })
        var options = session.options
        if let i = options.firstIndex(of: "StrictHostKeyChecking=accept-new") { options[i] = "StrictHostKeyChecking=yes" }
        for g in missing {
            let c = assigned[g]!
            let pid = try spawnForward("/usr/bin/ssh", ["-N", "-o", "ExitOnForwardFailure=yes"] + options + ["-L", "127.0.0.1:\(c):127.0.0.1:\(g)", session.destination])
            var open = false
            for _ in 0..<20 { if Network.portOpen("127.0.0.1", c, timeout: 1, runner: runner) { open = true; break }; sleep(0.5) }
            guard open, let process = OwnedProcess.record(pid: pid, runner: runner) else {
                _ = kill(pid, SIGTERM)
                throw UTMError(.guest, "the forward of 127.0.0.1:\(c) to the guest port \(g) of \(r.name) did not come up; the instance runs and answers on SSH")
            }
            // Recorded one by one: a forward this program started is never left without a record to close it by.
            r.forwards = (r.forwards ?? []) + [PortForward(guestPort: g, clientPort: c, process: process)]
            do { try save(r) } catch { process.stop(runner: runner); throw error }
        }
    }
    /// Ends every recorded forward of the application's interfaces. A forward whose process does not end stays
    /// recorded, so it can still be closed later, and is an error: its port is not free and its record is the
    /// only thing that says whose process it is.
    func closeForwards(_ r: inout CopyRecord) throws {
        if let open = r.forwards, !open.isEmpty { r.lastPorts = Dictionary(open.map { ($0.guestPort, $0.clientPort) }, uniquingKeysWith: { first, _ in first }) }
        let signalled = (r.forwards ?? []).filter { $0.process.stop(runner: runner) }
        // Their ports are free only once the processes have ended; a start that follows wants the same ports.
        for _ in 0..<20 where signalled.contains(where: { $0.process.isAlive(runner: runner) }) { sleep(0.25) }
        let alive = signalled.filter { $0.process.isAlive(runner: runner) }
        r.forwards = alive.isEmpty ? nil : alive
        guard alive.isEmpty else {
            try save(r)
            throw UTMError(.state, "the forward\(alive.count == 1 ? "" : "s") of \(r.name) on \(alive.map { "127.0.0.1:\($0.clientPort) (process \($0.process.pid))" }.joined(separator: ", ")) did not end; \(alive.count == 1 ? "it is" : "they are") still recorded")
        }
    }
    /// Each declared interface as it is right now: whether the guest listens, whether a forward is up, and what
    /// a request from this Mac showed. Each is asked on its own; one that fails does not hide another. Reaching
    /// an interface is kept apart from seeing it work: see `Connection.State`.
    func connectionsLocked(_ r: CopyRecord, session: GuestSSH) throws -> [Connection] {
        try (r.plan?.interfaces() ?? []).map { i in
            let listening = session.run("nc -z -w 2 127.0.0.1 \(i.guestPort)", timeout: 15).succeeded
            func made(_ address: String?, _ port: Int?, _ state: Connection.State, _ detail: String) -> Connection {
                Connection(name: i.name, address: address, guestPort: i.guestPort, clientPort: port, listening: listening, state: state, detail: detail)
            }
            guard let f = (r.forwards ?? []).first(where: { $0.guestPort == i.guestPort }), f.process.isAlive(runner: runner) else {
                return made(nil, nil, .unreachable, listening ? "the application listens on the guest port \(i.guestPort), but no forward to this Mac is open; start the instance again to open it" : "nothing listens on the guest port \(i.guestPort) yet, and no forward is open")
            }
            let address = i.address(clientPort: f.clientPort)
            guard listening else { return made(address, f.clientPort, .unreachable, "the forward is open, but nothing listens on the guest port \(i.guestPort) yet") }
            func status(_ url: String, _ extra: [String] = []) -> Int {
                Int(runner.run("/usr/bin/curl", ["-sS", "-k", "--compressed", "-m", "8", "-o", "/dev/null", "-w", "%{http_code}"] + extra + [url], timeout: 15).out) ?? 0
            }
            switch i.scheme {
            case "tcp":
                let open = Network.portOpen("127.0.0.1", f.clientPort, timeout: 3, runner: runner)
                return made(address, f.clientPort, open ? .reachable : .unreachable, open ? "not verified: it accepts a connection, and nothing more can be asked of a tcp interface" : "the forwarded port does not accept a connection")
            case "ws", "wss":
                // The handshake itself is asked for: a plain HTTP answer to it is not a WebSocket. A TLS certificate is the application's own.
                let probe = address.replacingOccurrences(of: "wss://", with: "https://").replacingOccurrences(of: "ws://", with: "http://")
                let got = InterfaceProbe.webSocket(status: status(probe, ["--http1.1", "-H", "Connection: Upgrade", "-H", "Upgrade: websocket", "-H", "Sec-WebSocket-Version: 13", "-H", "Sec-WebSocket-Key: \(Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString())"]))
                return made(address, f.clientPort, got.state, got.detail)
            default:
                let check = r.checks?[i.name]
                let got = InterfaceProbe.http(status: status(InterfaceProbe.checked(address, check)), path: i.path, check: check)
                return made(address, f.clientPort, got.state, got.detail)
            }
        }
    }
    /// The same, as an operation of its own on the instance: refused while another one runs.
    public func connectionsExclusively(_ name: String) throws -> [Connection] { try exclusively(name) { try connections(name) } }
    /// The interfaces of a running instance as they are now. Nothing is opened or repaired.
    public func connections(_ name: String) throws -> [Connection] {
        let r = try ready(name)
        guard r.plan?.application != nil, let info = try ownedMachine(r), info.status == "started", let found = reachableSession(r) else {
            return try (r.plan?.interfaces() ?? []).map { Connection(name: $0.name, address: nil, guestPort: $0.guestPort, clientPort: nil, listening: false, state: .unreachable, detail: "the instance is not running") }
        }
        return try connectionsLocked(r, session: found.session)
    }

    /// The guest must have finished its first boot as this instance and no other: the instance identifier and
    /// the host name it took from its first-boot image are the recorded ones. Recorded once; never repeated.
    func confirmFirstBoot(_ r: inout CopyRecord, session: GuestSSH) throws {
        let name = r.name
        let seen: (id: String, host: String)
        switch r.kind {
        case .ubuntu, .debian:
            // cloud-init reports when the first boot is over; its exit status also says whether it went well.
            let status = session.run("cloud-init status --wait", timeout: 900)
            guard status.stdout.contains("status: done") else { throw UTMError(.guest, "the first boot of \(name) did not finish: \(status.output)") }
            let facts = try session.require("reading the first-boot result of \(name)", "cloud-init query v1.instance_id && hostname && ls /var/lib/cloud/instances | wc -l").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            guard facts.count == 3 else { throw UTMError(.guest, "the first-boot result of \(name) is not understood: \(facts)") }
            guard facts[2] == "1" else { throw UTMError(.identityConflict, "\(name) holds \(facts[2]) first-boot instances; its first boot ran more than once") }
            seen = (facts[0], facts[1])
        case .macos:
            let text = try session.require("reading the first-boot result of \(name)", "cat /var/db/utm-base/instance")
            func value(_ k: String) -> String { text.split(separator: "\n").first { $0.hasPrefix("\(k)=") }.map { String($0.dropFirst(k.count + 1)) } ?? "" }
            seen = (value("instance_id"), value("hostname"))
        }
        guard seen.id == r.instanceID, seen.host == name else {
            throw UTMError(.identityConflict, "\(name) booted as instance \(seen.id) named \(seen.host), not as \(r.instanceID) named \(name)")
        }
        r.firstBoot = Stamp.iso(); try save(r)
    }

    /// Whether the guest can be asked to shut itself down, and the command that does it. The owner is an
    /// administrator: an Ubuntu owner's sudo asks for nothing, a macOS owner's sudo takes the copy's own password,
    /// which the guest keeps for its owner.
    func shutdownCommand(_ r: CopyRecord) -> String {
        switch r.kind {
        case .ubuntu, .debian: return "sudo -n systemctl poweroff"
        case .macos: return "if sudo -n true 2>/dev/null; then sudo -n /sbin/shutdown -h now; else sudo -S -p '' /sbin/shutdown -h now < /var/db/utm-base/credential; fi"
        }
    }

    /// Stops an instance and says how. The guest is asked to shut down, over SSH and then through the adapter,
    /// and the stop counts only once the adapter reports the machine stopped. Its power is cut only with
    /// `allowForce`: without that permission a guest that does not shut down is an error and keeps running.
    /// Stopping a stopped instance succeeds.
    @discardableResult
    public func stop(_ name: String, allowForce: Bool = false, graceSeconds: Int = 120) throws -> StopOutcome {
        // The hook runs while the name is still held: nothing can have started the instance again before it.
        try exclusively(name) {
            let how = try stopLocked(name, allowForce: allowForce, graceSeconds: graceSeconds)
            afterStop(name)
            return how
        }
    }
    func stopLocked(_ name: String, allowForce: Bool, graceSeconds: Int = 120) throws -> StopOutcome {
        var r = try ready(name)
        try closeTunnel(&r); try closeForwards(&r); try closeWorkspaceForward(&r); try save(r)
        guard let info = try ownedMachine(r) else { throw UTMError(.adapter, "UTM no longer lists \(name)") }
        guard info.status != "stopped" else { return .alreadyStopped }
        let began = Date()
        func elapsed() -> Int { Int(Date().timeIntervalSince(began)) }
        if let session = try? ssh(r) {
            _ = session.run("sync", timeout: 15)
            _ = session.run(shutdownCommand(r), timeout: 30)      // the guest may close the connection first
            if vm.wait(r.id, status: "stopped", seconds: graceSeconds, sleep: sleep) { return .shutDownOverSSH(seconds: elapsed()) }
        }
        try? vm.stop(r.id, by: .request)
        if vm.wait(r.id, status: "stopped", seconds: 30, sleep: sleep) { return .stoppedOnRequest(seconds: elapsed()) }
        guard allowForce else {
            throw UTMError(.notPermitted, "\(name) did not shut down when asked and is still \((try? vm.status(r.id)) ?? "running"). Cutting its power needs explicit permission (--force)")
        }
        try vm.stop(r.id, by: .force)
        guard vm.wait(r.id, status: "stopped", seconds: 30, sleep: sleep) else { throw UTMError(.adapter, "\(name) did not stop") }
        return .forced(seconds: elapsed())
    }

    /// Stops an instance, waits until the adapter confirms it is stopped, and only then starts it again.
    @discardableResult
    public func restart(_ name: String, allowForce: Bool = false, show: Bool = false, waitSeconds: Int = 420, checks: [String: String]? = nil, readySeconds: Int = 0) throws -> (stop: StopOutcome, start: StartResult) {
        // One operation from the request to shut down to the accepted key: nothing else gets at the instance in between.
        try exclusively(name) {
            let how = try stopLocked(name, allowForce: allowForce)
            guard try vm.status(try ready(name).id) == "stopped" else { throw UTMError(.state, "\(name) is not confirmed stopped; it is not started again") }
            return (how, try startLocked(name, show: show, waitSeconds: waitSeconds, application: true, checks: checks, readySeconds: readySeconds))
        }
    }

    /// Shuts an instance down, confirms it, and gives back what it held besides its storage: its forwards here
    /// and whatever the adapter holds for it. The instance, its disk and its identity stay.
    @discardableResult
    public func shutdownAndRelease(_ name: String, allowForce: Bool = false) throws -> (stop: StopOutcome, observation: Observation) {
        try exclusively(name) {
            let how = try stopLocked(name, allowForce: allowForce)
            let r = try ready(name)
            guard try vm.status(r.id) == "stopped" else { throw UTMError(.state, "\(name) is not confirmed stopped; nothing is released") }
            do { try vm.release(r.id) } catch { throw UTMError(.adapter, "\(name) is stopped, but the adapter did not release its resources: \(error)") }
            afterStop(name)
            return (how, try observe(name))
        }
    }

    // MARK: Observation

    /// One instance as it is now. Nothing is changed and nothing is repaired.
    public func observe(_ name: String) throws -> Observation {
        let r = try load(name)
        let listed = try vm.list().first { $0.id == r.id }
        var identity = "absent"
        if let listed {
            if listed.name != r.name { identity = "differs: the machine is named \(listed.name)" }
            else {
                do { try verifyRegistered(r); identity = "matches" }
                catch let e as UTMError { identity = e.kind == .identityConflict ? "differs: \(e.message)" : "unreadable: \(e.message)" }
                catch { identity = "unreadable: \(error)" }
            }
        }
        return Observation(name: r.name, id: r.id, guest: r.kind, recorded: r.state.rawValue, power: listed?.status ?? "absent", identity: identity,
                           base: r.plan?.base.id ?? URL(fileURLWithPath: r.base).deletingPathExtension().lastPathComponent,
                           application: r.plan?.application?.id, address: r.address, sshPort: r.sshPort)
    }
    /// One instance as its record alone shows it, for when the adapter cannot be asked: its power is "unknown".
    public func recorded(_ name: String) throws -> Observation {
        let r = try load(name)
        return Observation(name: r.name, id: r.id, guest: r.kind, recorded: r.state.rawValue, power: "unknown", identity: "unreadable: the adapter was not asked",
                           base: r.plan?.base.id ?? URL(fileURLWithPath: r.base).deletingPathExtension().lastPathComponent,
                           application: r.plan?.application?.id, address: r.address, sshPort: r.sshPort)
    }
    /// Every machine the adapter holds, with the instance that owns it where one does. A machine nobody here
    /// made is listed and left alone: finding it says nothing about what it is.
    public func discover() throws -> [(machine: VMInfo, instance: String?)] {
        let owners = Dictionary(all().map { ($0.id.lowercased(), $0.name) }, uniquingKeysWith: { a, _ in a })
        return try vm.list().map { ($0, owners[$0.id.lowercased()]) }
    }
    /// What became of the instances the caller expects, and which recorded ones it did not name. Nothing is
    /// deleted, adopted or repaired: the caller decides.
    public struct Reconciliation: Equatable {
        public let observed: [Observation]      // expected and recorded
        public let missing: [String]            // expected, but no record of that name
        public let unexpected: [String]         // recorded, but not expected
    }
    public func reconcile(expected: [String]) throws -> Reconciliation {
        let recorded = Set(try entries().filter { (try? load($0)) != nil })
        return Reconciliation(observed: try expected.filter(recorded.contains).map(observe), missing: expected.filter { !recorded.contains($0) },
                              unexpected: recorded.subtracting(expected).sorted())
    }

    // MARK: Application

    /// Hands the instance's application to its guest: the recipe's files as they are and the environment file
    /// made from its defaults and the instance's settings. What the files mean is the guest's business: Ubuntu
    /// runs them with Docker Compose, macOS with mise through the base's own selector. Compose is brought up on
    /// every start, apart from first boot; the macOS guest starts its selection itself at login.
    @discardableResult
    func applyApplication(_ r: inout CopyRecord, session: GuestSSH, force: Bool = false) throws -> String {
        guard let plan = r.plan, let app = plan.application, let env = try plan.environment() else { return "none" }
        let folder = directory(r.name).appendingPathComponent("application")
        let digest = CopyManager.applicationDigest(app, env) + (plan.startsAtBoot ? "" : CopyManager.manualMark)
        let changed = force || r.applied != digest
        let remote = ".local/share/utm-cli/application"
        if changed {
            for f in app.files {
                guard Files.exists(folder.appendingPathComponent(f.name)), try Digest.sha256(folder.appendingPathComponent(f.name)) == f.sha256 else {
                    throw UTMError(.digestMismatch, "the application file \(f.name) kept for \(r.name) is not the one its plan pins")
                }
            }
            try Files.write(env.text, to: directory(r.name).appendingPathComponent("application.env"))
            // What the guest holds is unknown from here until the new files are in place and taken: the mark of
            // the last hand-over goes first, so a failure in between is never mistaken for that state.
            if r.applied != nil { r.applied = nil; try save(r) }
            try session.require("making the application folder", "rm -rf \(remote) && mkdir -p \(remote) && chmod 700 \(remote)")
            for f in app.files where f.name != ".env.example" { try session.copy(folder.appendingPathComponent(f.name), to: "\(remote)/\(f.name)") }
            try session.copy(directory(r.name).appendingPathComponent("application.env"), to: "\(remote)/.env")
        }
        let auto = plan.startsAtBoot
        switch r.kind {
        case .ubuntu, .debian:
            // Without autostart the containers are made and left stopped, and every service is told not to
            // restart: Docker would otherwise start again at boot whatever ran when the guest went down, by the
            // recipe's own restart policy. The override stands next to the recipe's file, where Compose reads it
            // by itself, so the user's own `docker compose` commands see it too. The recipe's file is not touched.
            guard auto else {
                guard !app.files.contains(where: { $0.name.hasPrefix("compose.override.") || $0.name.hasPrefix("docker-compose.override.") }) else {
                    throw UTMError(.incompatible, "\(app.id) has a Compose override file of its own, so its restart policy cannot be switched off beside it: autostart cannot be disabled for this recipe")
                }
                if changed {
                    try session.require("switching the restart policy off for a manual start",
                                        "cd \(remote) && services=$(docker compose --profile '*' config --services) && [ -n \"$services\" ] && { echo 'services:'; for s in $services; do printf '  %s:\\n    restart: \"no\"\\n' \"$s\"; done; } > compose.override.yaml", timeout: 120)
                    try session.require("preparing the application with Docker Compose", "cd \(remote) && docker compose up --no-start --quiet-pull --remove-orphans", timeout: 3600)
                }
                r.applied = digest; try save(r)
                return "\(changed ? "prepared" : "unchanged"); autostart is off, start it in the guest: \(CopyManager.manualStart(.ubuntu)). It stays off after every boot, a reboot from inside the guest included, until you start it again"
            }
            try session.require("starting the application with Docker Compose", "cd \(remote) && docker compose up -d --quiet-pull --remove-orphans", timeout: 3600)
        case .macos:
            guard changed else { return auto ? "unchanged; the guest starts it at login" : "unchanged; autostart is off, start it in the guest: \(CopyManager.manualStart(.macos))" }
            // The selector takes the folder without hidden files and the environment file apart from it.
            try session.require("selecting the application with mise", "cp \(remote)/.env \(remote).env && rm \(remote)/.env && utm-app-select \(remote) --env-file \(remote).env\(auto ? "" : " --no-start")", timeout: 3600)
            if !auto { r.applied = digest; try save(r); return "prepared; autostart is off, start it in the guest: \(CopyManager.manualStart(.macos))" }
        }
        r.applied = digest; try save(r)
        return changed ? "applied" : "started again, unchanged"
    }
    /// The command that starts a prepared application in its guest when autostart is off. In a macOS guest the
    /// selection is marked as not to be started, which the base's own starter honours, so the recipe's start task
    /// is run directly, under the same lock the base's starter holds: a second start is refused while one runs.
    /// It stays in the foreground.
    public static func manualStart(_ guest: GuestKind) -> String {
        guest.isLinux ? "cd ~/.local/share/utm-cli/application && docker compose start"
            : "cd -P ~/.local/share/utm-base/current && lockf -k -t 0 ~/.local/share/utm-base/app.lock sh -c 'if [ -f start-command ]; then exec mise exec -- /bin/sh ./start-command; else exec mise run start; fi'"
    }
    /// What marks a hand-over made for a manual start. It names how that is done, so a guest prepared the earlier
    /// way is prepared again.
    static let manualMark = "-manual-no-restart"
    /// One digest for what is handed to a guest: the recipe's files and the environment file.
    static func applicationDigest(_ app: ApplicationRecipe, _ env: EnvFile) -> String {
        Digest.sha256(Data((app.files.map { "\($0.sha256)  \($0.name)\n" }.joined() + env.text).utf8))
    }
    /// Whether the instance's current settings are the ones its guest was last given.
    func applicationIsCurrent(_ r: CopyRecord) -> Bool {
        guard let plan = r.plan, let app = plan.application else { return true }
        guard let env = try? plan.environment() else { return false }
        return r.applied == CopyManager.applicationDigest(app, env) + (plan.startsAtBoot ? "" : CopyManager.manualMark)
    }
    /// Keeps the files of the plan's application with the instance, so later starts need no catalog.
    public func keepApplication(_ name: String, from folder: URL) throws {
        try exclusively(name) { try keepApplicationLocked(name, from: folder) }
    }
    func keepApplicationLocked(_ name: String, from folder: URL) throws {
        let r = try load(name)
        guard let app = r.plan?.application else { return }
        let kept = directory(name).appendingPathComponent("application")
        try Files.makeDirectory(kept)
        for f in app.files {
            let source = folder.appendingPathComponent(f.name)
            guard try Digest.sha256(source) == f.sha256 else { throw UTMError(.digestMismatch, "\(source.path) is not the file the plan of \(name) pins") }
            try Files.write(try Data(contentsOf: source), to: kept.appendingPathComponent(f.name), mode: 0o644)
        }
    }
    /// The settings of an instance that a replacement made from another recipe can keep: every override the new
    /// recipe accepts, with the changes on top. A key given as nil goes back to the new recipe's default. What
    /// the new recipe does not accept is named in `dropped`, never passed on silently.
    public static func carried(from earlier: LaunchPlan, to application: ApplicationRecipe, changes: [String: String?]) -> (settings: [String: String], secrets: [String], dropped: [String]) {
        var settings: [String: String] = [:], dropped: [String] = []
        // Only what may be shown is carried. A marked name goes over as a name; a value an earlier version kept
        // for one is left behind.
        for (k, v) in earlier.publicSettings.sorted(by: { $0.key < $1.key }) {
            if (try? application.environment(overrides: [k: v])) != nil { settings[k] = v } else { dropped.append(k) }
        }
        var unmarked: Set<String> = []
        for (k, v) in changes { if let v { settings[k] = v } else { settings.removeValue(forKey: k); unmarked.insert(k) } }
        return (settings, (earlier.secrets ?? []).filter { !unmarked.contains($0) }, dropped)
    }

    /// What replacing an instance came to.
    public struct Replacement: Equatable {
        public let start: StartResult
        public let removed: String          // the name of the instance that was replaced and removed
    }
    /// The drives of an instance's machine that are neither its base's nor its first-boot seed: data that was
    /// attached to it afterwards, by whatever means.
    func attachedDrives(_ r: CopyRecord) throws -> [BundleConfig.Drive] {
        let own: Set<String>
        do { own = Set(try BundleConfig(bundle: URL(fileURLWithPath: r.base)).drives.map { $0.identifier.lowercased() }) }
        catch { throw UTMError(.missingData, "the base of \(r.name) cannot be read (\(error)), so its own drives cannot be told from attached ones") }
        return try BundleConfig(bundle: try vm.registeredBundle(r.id)).drives.filter {
            !own.contains($0.identifier.lowercased()) && $0.identifier.caseInsensitiveCompare(r.seedDrive ?? "") != .orderedSame
        }
    }

    /// Replaces an instance by a new one made from another plan: other settings, another recipe revision or
    /// both. The new instance is a machine of its own, with its own identity, disk and name.
    ///
    /// The replacement is created first and left stopped. Then the old instance is stopped, the new one is
    /// started and its deployment is checked: its application was handed over and every interface it declares
    /// is verified, not merely reached. Only after that is the old instance removed. The two never run
    /// together. If anything fails, the new instance is stopped and removed and the old one is started again if
    /// it ran, but only once the new one is confirmed stopped: the original is never lost to a failed
    /// replacement and never runs beside it. Before the old instance is stopped and before it is removed, the
    /// machine the adapter holds is verified to be the one its record names, and before it is removed the
    /// replacement is verified, under its own lock, to be the very machine that was checked.
    ///
    /// Refused before anything is made: an instance with data attached from outside (this program cannot hand
    /// such data over or verify its mount), and a plan with an interface this program has no means to verify.
    /// `checks` names, by interface, a path under its address that answers only when it works; nil keeps the
    /// checks the old instance was started with, for the interfaces the new one still has.
    public func replace(_ old: String, plan: LaunchPlan, base: VerifiedBase, applicationFolder: URL?, options: CreateOptions = CreateOptions(),
                        show: Bool = false, checks: [String: String]? = nil, readySeconds: Int = 900) throws -> Replacement {
        guard plan.name != old else { throw UTMError(.invalidInput, "the replacement needs a name of its own: a new instance is a new machine, and \(old) exists until the new one is verified", code: 2) }
        return try exclusively(old) {
            let earlier = try ready(old)
            guard !Files.exists(directory(plan.name)) else { throw UTMError(.state, "a copy named \(plan.name) exists already; choose another name for the replacement") }
            func verifyOld() throws {
                guard try ownedMachine(earlier) != nil else { throw UTMError(.adapter, "UTM no longer lists \(old); nothing is replaced") }
                do { try verifyRegistered(earlier) } catch let e as UTMError { throw UTMError("\(old) is not replaced: \(e.message)", code: e.code, kind: e.kind) }
            }
            try verifyOld()
            // Data attached from outside is not the instance's own disk: it would have to be released by the old
            // machine, attached to the new one and seen mounted there before use. None of that is done here, so
            // such an instance is not replaced at all.
            let attached = try attachedDrives(earlier)
            guard attached.isEmpty else {
                throw UTMError(.notPermitted, "\(old) has \(attached.count == 1 ? "a drive" : "\(attached.count) drives") attached that \(attached.count == 1 ? "is" : "are") not part of its base (\(attached.map { $0.image.isEmpty ? $0.identifier : $0.image }.joined(separator: ", "))). Handing attached data over to a replacement, and verifying its mount there, is not supported: \(old) is not replaced and nothing was changed. Detach the data yourself first if the new VM does not need it")
            }
            let interfaces = try plan.interfaces()
            let wanted = try checks ?? (earlier.checks ?? [:]).filter { c in interfaces.contains { $0.name == c.key && ($0.scheme == "http" || $0.scheme == "https") } }
            try InterfaceProbe.validate(checks: wanted, interfaces: interfaces)
            if let blind = interfaces.first(where: { $0.scheme == "tcp" }) {
                throw UTMError(.notPermitted, "the interface \(blind.name) is a tcp port, which this program can reach but not verify, so it could not verify the replacement: \(old) is not replaced and nothing was changed")
            }
            // Without autostart nothing runs in the new instance that could be verified, and an original must
            // not go for a replacement nobody has seen work.
            guard plan.application == nil || plan.startsAtBoot else {
                throw UTMError(.notPermitted, "with autostart off the application of \(plan.name) would not be running, so the replacement could not be verified: \(old) is not replaced and nothing was changed. Make the new VM with utm-cli create --no-autostart, start and check its application yourself, then remove \(old) with utm-cli remove")
            }
            let wasRunning = try ownedMachine(earlier)?.status == "started"
            var o = options; o.existingIsError = true
            // The replacement's name is held from before it exists until this operation ends, whichever way: no
            // other operation can start it while the original still runs, or between its stop and its removal
            // in a rollback, or before the original is gone.
            guard Names.valid(plan.name) else { throw UTMError(.invalidInput, "use a host name of 1 to 63 lower-case letters, digits or hyphens: \(plan.name)", code: 2) }
            let held = try lockName(plan.name)
            defer { unlockName(held) }
            // Prepared while the old instance still serves: nothing of it is touched yet.
            let created = try createLocked(plan: plan, base: base, options: o)
            /// Whether the replacement's machine is seen stopped or gone. Anything else, a failed listing included, is "not confirmed".
            func replacementIsDown() -> Bool {
                guard let machines = try? vm.list() else { return false }
                return machines.first(where: { $0.id == created.id }).map { $0.status == "stopped" } ?? true
            }
            func undo(_ why: Error) -> Error {
                var notes: [String] = []
                do { _ = try stopLocked(plan.name, allowForce: true); afterStop(plan.name) } catch { if !replacementIsDown() { notes.append("stopping the replacement \(plan.name) failed (\(error))") } }
                let down = replacementIsDown()
                if down {
                    do { try removeLocked(plan.name); notes.append("the replacement \(plan.name) was removed") }
                    catch { notes.append("the replacement \(plan.name) is stopped but could not be removed (\(error)); remove it with: utm-cli remove \(plan.name)") }
                }
                if !wasRunning { notes.append("\(old) is kept, stopped as it was") }
                else if !down {
                    // Two machines of one deployment must not run together: the original stays down until the user has dealt with the other.
                    notes.append("the replacement \(plan.name) is not confirmed stopped, so \(old) is kept and NOT started beside it. Stop \(plan.name) (utm-cli stop \(plan.name) --force, or in UTM), remove it, then: utm-cli start \(old)")
                } else {
                    do { _ = try startLocked(old, show: show, waitSeconds: 420, application: true); notes.append("\(old) runs again as before") }
                    catch { notes.append("\(old) is kept but did not start again (\(error)); start it with: utm-cli start \(old)") }
                }
                let e = why as? UTMError
                return UTMError("\(old) was not replaced: \(e?.message ?? "\(why)"). \(notes.joined(separator: "; "))", code: e?.code ?? 1, kind: e?.kind ?? .other)
            }
            var verified: StartResult?
            do {
                if let applicationFolder { try keepApplicationLocked(plan.name, from: applicationFolder) }
                try verifyOld()
                _ = try stopLocked(old, allowForce: false)
                afterStop(old)
                let started = try startLocked(plan.name, show: show, waitSeconds: 420, application: true, checks: wanted, readySeconds: readySeconds)
                if plan.application != nil {
                    guard try ready(plan.name).applied != nil else { throw UTMError(.guest, "the application of \(plan.name) was not handed to its guest") }
                    // Every interface, each on its own: one that works does not stand for another that does not.
                    if let failed = started.connections?.first(where: { !$0.ready }) {
                        let rest = (started.connections ?? []).filter { $0.name != failed.name }.map { "\($0.name) \($0.state.rawValue)" }
                        throw UTMError(.guest, "the replacement \(plan.name) started, but its interface \(failed.name) is not verified after \(readySeconds) s: \(failed.detail)\(rest.isEmpty ? "" : " (\(rest.joined(separator: ", ")))")\(failed.state == .reachable ? ". A replacement is kept only when every interface is seen to work: name a check for \(failed.name), as the application guide gives it" : "")")
                    }
                }
                verified = started
            } catch { throw undo(error) }
            guard let started = verified else { throw UTMError("\(old) was not replaced") }
            // The replacement is verified. From here nothing is rolled back: the new instance is the deployment, and
            // a failure to remove the old one leaves the old one stopped, never the new one removed. The new
            // instance's name is held, so no other operation can stop or remove it before the old one is gone,
            // and what is under that name now must be the machine that was created and checked above: the same
            // identifier, hardware identity and first boot, still running, still registered with that identity.
            var oldMachineGone = false
            do {
                do {
                    let now = try ready(plan.name)
                    guard now.id == created.id, now.identity.same(as: created.identity), now.instanceID == created.instanceID, now.created == created.created, now.firstBoot != nil else {
                        throw UTMError(.identityConflict, "what is named \(plan.name) now is not the machine that was verified as the replacement")
                    }
                    guard try ownedMachine(now)?.status == "started" else { throw UTMError(.state, "the replacement \(plan.name) is no longer running") }
                    try verifyRegistered(now)
                    var r = try ready(old)
                    try verifyOld()
                    try closeTunnel(&r); try closeForwards(&r); try closeWorkspaceForward(&r); try save(r)
                    do { try discard(r) } catch { oldMachineGone = (try? vm.list())?.contains(where: { $0.id == r.id }) == false; throw error }
                }
            } catch {
                let e = error as? UTMError
                // What is left of the old instance is said as it is: its machine may be gone while its folder or its kept identity is not.
                let left = oldMachineGone ? "the machine of \(old) is deleted, but its removal did not finish; finish it with utm-cli remove \(old)"
                                          : "\(old) is stopped and kept; check both with utm-cli list, then remove the one you do not want with utm-cli remove"
                throw UTMError("\(plan.name) was verified, but \(old) was not removed: \(e?.message ?? "\(error)"). \(left)", code: e?.code ?? 1, kind: e?.kind ?? .other)
            }
            return Replacement(start: started, removed: old)
        }
    }

    /// Detaches the first-boot seed drive of a stopped copy, and only that drive: the one whose identifier the
    /// copy's record names, found in the configuration UTM holds. Any other drive stays attached. It is refused
    /// until the copy has finished its first start, because the seed is what sets the copy up, and whenever the
    /// seed cannot be told apart for certain.
    public func dropSeed(_ name: String) throws { try exclusively(name) { try dropSeedLocked(name) } }
    func dropSeedLocked(_ name: String) throws {
        var r = try ready(name)
        guard r.seedAttached else { throw UTMError("the seed disk of \(name) is detached already") }
        guard r.address != nil, r.kind == .macos || r.firstBoot != nil else { throw UTMError(.state, "\(name) has not finished its first start, which needs the seed disk; start it once first") }
        guard let info = try ownedMachine(r), info.status == "stopped" else { throw UTMError(.state, "stop \(name) first") }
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
        guard Names.valid(name) else { throw UTMError("no copy named \(name)") }
        let lock = try lockName(name)
        defer { unlockName(lock) }
        try removeLocked(name)
    }
    func removeLocked(_ name: String) throws {
        guard Files.exists(recordFile(name)) else {
            // No record. An identity kept for the name by a creation that could neither write its record nor
            // release the identity is released here, provided no machine holds it; otherwise there is no such copy.
            guard let orphan = try registry.bindings().first(where: { $0.name == name }) else { throw UTMError("no copy named \(name)") }
            guard try !vm.list().contains(where: { $0.id.caseInsensitiveCompare(orphan.hardware.uuid) == .orderedSame }) else {
                throw UTMError(.identityConflict, "an identity is kept for \(name) and UTM holds a machine with it, but there is no record of the copy; nothing is removed")
            }
            try registry.release(name)
            log("\(name) had no record; the identity kept for it was released")
            return
        }
        var r = try load(name)
        try closeTunnel(&r); try closeForwards(&r); try closeWorkspaceForward(&r); try save(r)
        try discard(r)
    }

    public func credential(_ name: String) throws -> String {
        guard try ready(name).kind == .macos else { throw UTMError(.incompatible, "\(name) is an Ubuntu instance: it has a key and no password") }
        return try ssh(try ready(name)).require("reading the copy's password", "cat /var/db/utm-base/credential")
    }

    // MARK: Screen Sharing through SSH

    static let screenHelper = "\(BaseBuilder.guestLib)/utm-base-desktop"
    /// Switches Screen Sharing in a running copy, over SSH. The copy's account may run the guest's helper for this
    /// and nothing else as root. The setting stays across restarts until it is switched off. Returns the helper's
    /// status line. Switching on fails unless the service is then running: the helper starts it only behind the
    /// guest firewall.
    @discardableResult
    public func setScreenSharing(_ name: String, on: Bool) throws -> ScreenSharingStatus {
        try exclusively(name) { try setScreenSharingLocked(name, on: on) }
    }
    func setScreenSharingLocked(_ name: String, on: Bool) throws -> ScreenSharingStatus {
        var r = try ready(name)
        guard r.kind == .macos else { throw UTMError(.incompatible, "\(name) is an Ubuntu instance: it has no desktop to share") }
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
        try exclusively(name) { try openScreenTunnelLocked(name, spawn: spawn) }
    }
    func openScreenTunnelLocked(_ name: String, spawn: (String, [String]) throws -> Int32) throws -> Int {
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
