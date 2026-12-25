import Foundation
import Virtualization

/// The native configuration of a UTM bundle (config.plist). Only a working copy is ever edited, never a sealed base.
public struct BundleConfig {
    public var plist: [String: Any]
    public init(bundle: URL) throws {
        var format = PropertyListSerialization.PropertyListFormat.xml
        guard let data = try? Data(contentsOf: bundle.appendingPathComponent("config.plist")),
              let p = try? PropertyListSerialization.propertyList(from: data, options: [.mutableContainersAndLeaves], format: &format) as? [String: Any] else {
            throw UTMError("cannot read config.plist in \(bundle.lastPathComponent)")
        }
        plist = p
    }
    public func write(to bundle: URL) throws {
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: bundle.appendingPathComponent("config.plist"), options: .atomic)
    }
    private func dict(_ k: String) -> [String: Any] { plist[k] as? [String: Any] ?? [:] }
    public var backend: String { plist["Backend"] as? String ?? "" }
    public var name: String { dict("Information")["Name"] as? String ?? "" }
    public var uuid: String { dict("Information")["UUID"] as? String ?? "" }
    public var macAddresses: [String] { (plist["Network"] as? [[String: Any]] ?? []).compactMap { $0["MacAddress"] as? String } }
    /// One entry for every network adapter, in order: its hardware address, or nil where the adapter has none.
    public var adapterAddresses: [String?] { (plist["Network"] as? [[String: Any]] ?? []).map { $0["MacAddress"] as? String } }
    public var driveCount: Int { (plist["Drive"] as? [[String: Any]] ?? []).count }
    public struct Drive: Equatable { public let identifier: String, image: String, readOnly: Bool }
    /// The drives in the order the machine has them.
    public var drives: [Drive] {
        (plist["Drive"] as? [[String: Any]] ?? []).map { Drive(identifier: $0["Identifier"] as? String ?? "", image: $0["ImageName"] as? String ?? "", readOnly: $0["ReadOnly"] as? Bool ?? false) }
    }
    public var machineIdentifier: Data? { (dict("System")["MacPlatform"] as? [String: Any])?["MachineIdentifier"] as? Data }

    public mutating func setName(_ name: String) { var i = dict("Information"); i["Name"] = name; plist["Information"] = i }

    /// A locally administered unicast hardware address.
    public static func randomMAC() -> String {
        var b = (0..<6).map { _ in UInt8.random(in: 0...255) }
        b[0] = (b[0] & 0xFC) | 0x02
        return b.map { String(format: "%02x", $0) }.joined(separator: ":")
    }
    public var adapterCount: Int { (plist["Network"] as? [[String: Any]] ?? []).count }
    /// A new Apple Virtualization machine identifier: with it a copy boots as a different Mac, with its own serial
    /// number and platform UUID.
    public static func newMachineIdentifier() -> Data { VZMacMachineIdentifier().dataRepresentation }
    /// Gives the bundle the identity planned for a copy: its name, UTM identifier, one hardware address for each
    /// adapter and its Apple machine identifier. The same plan applied again gives the same machine.
    /// A macOS guest takes its Apple machine identifier here; an Ubuntu guest has none (its firmware UUID is the
    /// UTM identifier) and must be given none.
    public mutating func apply(name: String, uuid: String, mac: [String], machineIdentifier: Data?) throws {
        var i = dict("Information"); i["UUID"] = uuid; i["Name"] = name; plist["Information"] = i
        var nets = plist["Network"] as? [[String: Any]] ?? []
        guard nets.count == mac.count, !mac.isEmpty else { throw UTMError(.identityConflict, "the bundle has \(nets.count) network adapters, the copy's plan \(mac.count) hardware addresses") }
        for k in nets.indices { nets[k]["MacAddress"] = mac[k] }
        plist["Network"] = nets
        guard backend == GuestKind.macos.bundleBackend else {
            guard machineIdentifier == nil else { throw UTMError(.identityConflict, "an Apple machine identifier was planned for a bundle that is not a macOS guest") }
            return
        }
        var sys = dict("System")
        guard var platform = sys["MacPlatform"] as? [String: Any] else { throw UTMError(.incompatible, "the bundle is not a macOS guest") }
        guard let machineIdentifier, !machineIdentifier.isEmpty else { throw UTMError(.identityConflict, "the copy's plan has no Apple machine identifier") }
        platform["MachineIdentifier"] = machineIdentifier
        sys["MacPlatform"] = platform; plist["System"] = sys
    }
    /// Adds one read-only drive for the first-boot image. Returns the file name to give the image in Data/.
    public mutating func attachSeed(identifier id: String = UUID().uuidString) -> String {
        let file = "\(id).iso"
        var drives = plist["Drive"] as? [[String: Any]] ?? []
        if backend == GuestKind.ubuntu.bundleBackend {
            drives.append(["Identifier": id, "ImageName": file, "ImageType": "Disk", "Interface": "VirtIO", "InterfaceVersion": 1, "ReadOnly": true])
        } else {
            drives.append(["Identifier": id, "ImageName": file, "ReadOnly": true, "Nvme": false])
        }
        plist["Drive"] = drives
        return file
    }

    // MARK: Resources and access, chosen for an instance apart from what the base was built with

    public var cpuCores: Int { dict("System")["CPUCount"] as? Int ?? 0 }
    public var memoryMiB: Int { dict("System")["MemorySize"] as? Int ?? 0 }
    public var architecture: String { dict("System")["Architecture"] as? String ?? "" }
    public mutating func setResources(cpuCores: Int, memoryMiB: Int) {
        var sys = dict("System"); sys["CPUCount"] = cpuCores; sys["MemorySize"] = memoryMiB; plist["System"] = sys
    }
    /// One entry for every forwarded port of every adapter: the address and port on the Mac, the port in the guest.
    public struct Forward: Equatable {
        public let hostAddress: String, hostPort: Int, guestPort: Int
        public init(hostAddress: String, hostPort: Int, guestPort: Int) { self.hostAddress = hostAddress; self.hostPort = hostPort; self.guestPort = guestPort }
    }
    public var forwards: [Forward] {
        (plist["Network"] as? [[String: Any]] ?? []).flatMap { adapter in
            (adapter["PortForward"] as? [[String: Any]] ?? []).map {
                Forward(hostAddress: $0["HostAddress"] as? String ?? "", hostPort: $0["HostPort"] as? Int ?? 0, guestPort: $0["GuestPort"] as? Int ?? 0)
            }
        }
    }
    /// The one way into an emulated-network guest: its SSH port on a loopback port of the Mac. An empty host
    /// address would open the port to the network, so the address is always written. Every other forward, on
    /// any adapter, is removed: nothing a bundle brought along stays open.
    public mutating func setLoopbackSSHForward(hostPort: Int) throws {
        var nets = plist["Network"] as? [[String: Any]] ?? []
        guard !nets.isEmpty, (nets[0]["Mode"] as? String) == "Emulated" else { throw UTMError(.incompatible, "the bundle's first network adapter is not an emulated one; a port cannot be forwarded to it") }
        for k in nets.indices where nets[k]["PortForward"] != nil || k == 0 { nets[k]["PortForward"] = [[String: Any]]() }
        nets[0]["PortForward"] = [["Protocol": "TCP", "HostAddress": "127.0.0.1", "HostPort": hostPort, "GuestPort": 22]]
        plist["Network"] = nets
    }
}

/// The hardware identity of one machine: what must never be shared between a base and its copies.
public struct HardwareIdentity: Codable, Equatable {
    public let uuid: String              // UTM's identifier
    public let mac: [String]
    public let machineIdentifier: String // SHA-256 of the Apple Virtualization machine identifier; empty for an Ubuntu guest
    public init(uuid: String, mac: [String], machineIdentifier: String) { self.uuid = uuid; self.mac = mac; self.machineIdentifier = machineIdentifier }
    /// A macOS bundle must hold an Apple machine identifier. An Ubuntu bundle has none: its identity is the UTM
    /// identifier, which is its firmware UUID, and its hardware addresses.
    public init(config: BundleConfig) throws {
        let id: Data
        if config.backend == GuestKind.ubuntu.bundleBackend { id = Data() }
        else {
            guard let found = config.machineIdentifier, !found.isEmpty else { throw UTMError(.identityConflict, "the bundle has no Apple machine identifier") }
            id = found
        }
        // Every adapter counts. One without an address would be left out of the comparison and get an address
        // from the system at boot that nothing here ever saw.
        var mac: [String] = []
        for (n, address) in config.adapterAddresses.enumerated() {
            guard let address, address.range(of: "^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\\z", options: .regularExpression) != nil else {
                throw UTMError(.identityConflict, "network adapter \(n + 1) of the bundle has no valid hardware address")
            }
            mac.append(address)
        }
        self.init(uuid: config.uuid, mac: mac, machineIdentifier: id.isEmpty ? "" : Digest.sha256(id))
    }
    /// The same machine: every part equal, whatever the case of its letters.
    public func same(as other: HardwareIdentity) -> Bool {
        uuid.lowercased() == other.uuid.lowercased() && mac.map { $0.lowercased() } == other.mac.map { $0.lowercased() }
            && machineIdentifier.lowercased() == other.machineIdentifier.lowercased()
    }
    /// The reason a new machine must not start with this identity, or nil when it shares nothing with the others.
    /// Comparison ignores case. Applied before a copy is imported and again before every start.
    /// A macOS guest also needs an Apple machine identifier of its own.
    public func refusal(against others: [HardwareIdentity], guest: GuestKind = .macos) -> String? {
        func n(_ s: String) -> String { s.lowercased() }
        guard !uuid.isEmpty else { return "no UTM identifier" }
        guard !mac.isEmpty else { return "no hardware address" }
        guard guest != .macos || !machineIdentifier.isEmpty else { return "no Apple machine identifier" }
        guard Set(mac.map(n)).count == mac.count else { return "the same hardware address on two adapters" }
        for o in others {
            if n(o.uuid) == n(uuid) { return "reused UTM identifier" }
            if !Set(o.mac.map(n)).isDisjoint(with: mac.map(n)) { return "reused hardware address" }
            if !machineIdentifier.isEmpty, n(o.machineIdentifier) == n(machineIdentifier) { return "reused Apple machine identifier" }
        }
        return nil
    }
}
