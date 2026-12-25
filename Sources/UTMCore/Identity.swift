import Foundation

/// Everything that makes one instance a machine of its own, decided once, before anything is cloned.
public struct IdentityBinding: Codable, Equatable {
    public let name: String
    public let guest: GuestKind
    public let instanceID: String             // the first-boot binding, with the instance's SSH key
    public let hardware: HardwareIdentity     // UTM identifier, hardware addresses and, for macOS, the Apple machine identifier's digest
    public let machineIdentifier: Data?       // a macOS guest's Apple machine identifier itself
    public let seedDrive: String              // identifier of the first-boot drive
    public let sshPort: Int?                  // an Ubuntu guest's SSH port on the Mac's loopback address
    public init(name: String, guest: GuestKind, instanceID: String, hardware: HardwareIdentity, machineIdentifier: Data?, seedDrive: String, sshPort: Int?) {
        self.name = name; self.guest = guest; self.instanceID = instanceID; self.hardware = hardware
        self.machineIdentifier = machineIdentifier; self.seedDrive = seedDrive; self.sshPort = sshPort
    }
}

/// Where identities are kept. The caller supplies it; the core never keeps an identity anywhere else first.
/// An implementation must make `reserveOrLoad` atomic for one name.
public protocol IdentityRegistry {
    /// The binding of that name: the one already kept, whatever the candidate says, or the candidate, which is
    /// then kept. So a retry and a recovery get the identity of the first attempt.
    func reserveOrLoad(_ name: String, candidate: IdentityBinding) throws -> IdentityBinding
    /// Every binding the registry keeps, stopped instances included. A registry that cannot say is an error.
    func bindings() throws -> [IdentityBinding]
    /// Forgets a name, after its instance was removed. A replacement of that name then gets a new identity.
    func release(_ name: String) throws
}

/// Makes and checks identities. It touches no bundle and no adapter.
public enum Identities {
    public static let sshPorts = 2200...2299

    /// A fresh identity for an instance of this base. Every part is new: none comes from the base.
    public static func generate(name: String, guest: GuestKind, adapters: Int, takenPorts: Set<Int>, portFree: (Int) -> Bool = { Network.freeLoopbackPort(in: $0...$0) != nil }) throws -> IdentityBinding {
        let machine = guest == .macos ? BundleConfig.newMachineIdentifier() : nil
        var port: Int?
        if guest == .ubuntu {
            guard let free = sshPorts.first(where: { !takenPorts.contains($0) && portFree($0) }) else { throw UTMError(.state, "no free loopback port between \(sshPorts.lowerBound) and \(sshPorts.upperBound) for the instance's SSH") }
            port = free
        }
        return IdentityBinding(name: name, guest: guest, instanceID: UUID().uuidString.lowercased(),
                               hardware: HardwareIdentity(uuid: UUID().uuidString, mac: (0..<adapters).map { _ in BundleConfig.randomMAC() }, machineIdentifier: machine.map(Digest.sha256) ?? ""),
                               machineIdentifier: machine, seedDrive: UUID().uuidString, sshPort: port)
    }

    /// The reason an instance must not boot with this identity, or nil. Applied before the adapter sees the
    /// instance and again before every start: a missing part, a part inherited from the base, a part another
    /// instance holds.
    public static func refusal(_ binding: IdentityBinding, base: HardwareIdentity, others: [IdentityBinding]) -> String? {
        guard Names.uuid(binding.instanceID) else { return "no first-boot instance identifier" }
        if binding.guest == .macos {
            // The identifier itself is kept only until the machine is registered; its digest stays.
            guard !binding.hardware.machineIdentifier.isEmpty else { return "no Apple machine identifier" }
            if let m = binding.machineIdentifier, Digest.sha256(m) != binding.hardware.machineIdentifier { return "an Apple machine identifier that is not the recorded one" }
        } else {
            guard binding.machineIdentifier == nil, binding.hardware.machineIdentifier.isEmpty else { return "an Apple machine identifier on a guest that has none" }
            guard let port = binding.sshPort, sshPorts.contains(port) else { return "no loopback SSH port" }
        }
        if let why = binding.hardware.refusal(against: [base], guest: binding.guest) { return why }
        for o in others where o.name != binding.name {
            if let why = binding.hardware.refusal(against: [o.hardware], guest: binding.guest) { return "\(why), held by \(o.name)" }
            if o.instanceID == binding.instanceID { return "reused first-boot instance identifier, held by \(o.name)" }
            if let p = binding.sshPort, o.sshPort == p { return "reused loopback SSH port \(p), held by \(o.name)" }
            if o.seedDrive.caseInsensitiveCompare(binding.seedDrive) == .orderedSame { return "reused first-boot drive identifier, held by \(o.name)" }
        }
        return nil
    }
}

/// The registry the CLI uses: one file for each name in a folder.
public struct FileIdentityRegistry: IdentityRegistry {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }
    func file(_ name: String) -> URL { directory.appendingPathComponent("\(name).json") }

    public func reserveOrLoad(_ name: String, candidate: IdentityBinding) throws -> IdentityBinding {
        guard Names.valid(name), candidate.name == name else { throw UTMError(.invalidInput, "an identity is kept under its instance's name: \(name)") }
        try Files.makeDirectory(directory)
        // The binding is written to a file of this caller's own and only then given its name, with a link that
        // fails if the name is taken. So the named file is always complete, and of two callers only one
        // publishes; the other reads what the first one kept.
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try e.encode(candidate)
        let own = directory.appendingPathComponent(".\(name).\(getpid()).\(UInt32.random(in: 0...UInt32.max))")
        let fd = open(own.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else { throw UTMError("cannot keep the identity of \(name) in \(directory.path): \(String(cString: strerror(errno)))") }
        defer { unlink(own.path) }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let synced = fsync(fd) == 0
        close(fd)
        guard written == data.count, synced else { throw UTMError("cannot keep the identity of \(name) in \(directory.path)") }
        if link(own.path, file(name).path) == 0 { return candidate }
        guard errno == EEXIST else { throw UTMError("cannot keep the identity of \(name) in \(directory.path): \(String(cString: strerror(errno)))") }
        guard let kept = try? Files.readJSON(IdentityBinding.self, from: file(name)), kept.name == name else {
            throw UTMError(.identityConflict, "the identity kept for \(name) in \(directory.path) cannot be read; nothing is created or started with a guessed one")
        }
        return kept
    }
    public func bindings() throws -> [IdentityBinding] {
        var info = stat()
        if lstat(directory.path, &info) != 0 && errno == ENOENT { return [] }
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".json") }.sorted() }
        catch { throw UTMError(.identityConflict, "the identities in \(directory.path) cannot be listed (\(error.localizedDescription)), so a reused identity cannot be ruled out") }
        return try names.map { n in
            guard let b = try? Files.readJSON(IdentityBinding.self, from: directory.appendingPathComponent(n)), "\(b.name).json" == n else {
                throw UTMError(.identityConflict, "the identity in \(directory.appendingPathComponent(n).path) cannot be read, so a reused identity cannot be ruled out. Repair or remove that file; nothing is created or started until then")
            }
            return b
        }
    }
    public func release(_ name: String) throws {
        guard unlink(file(name).path) == 0 || errno == ENOENT else { throw UTMError("cannot forget the identity of \(name): \(String(cString: strerror(errno)))") }
    }
}
