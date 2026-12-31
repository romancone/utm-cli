import Foundation

public struct VMInfo: Equatable, Codable {
    public let id: String, name: String, status: String
    public init(id: String, name: String, status: String) { self.id = id; self.name = name; self.status = status }
}
public enum StopMethod: String, Codable { case request, force, kill }
public struct ProvisioningAccount {
    public let username: String, fullName: String, passwordFile: URL
    public init(username: String, fullName: String, passwordFile: URL) { self.username = username; self.fullName = fullName; self.passwordFile = passwordFile }
}

/// What the host logic needs from whatever runs the machines. The caller supplies it: stock UTM (StockUTM), a
/// headless service of its own, or a stand-in in tests. Every call is one operation; sequencing, waiting, retries
/// and decisions stay with the core. Nothing here opens a window or asks a person anything.
public protocol VMAdapter {
    func version() throws -> String
    /// Every machine the adapter holds, whoever made it.
    func list() throws -> [VMInfo]
    func start(_ id: String) throws
    func stop(_ id: String, by method: StopMethod) throws
    func delete(_ id: String) throws
    /// Registers a prepared bundle: a writable folder with `config.plist` and `Data/`, already holding the
    /// instance's identity, resources and first-boot image. Returns the identifier the machine got, which must
    /// be the one in the bundle. The adapter keeps its own copy and keeps the permissions it finds.
    func importBundle(_ bundle: URL) throws -> String
    func addresses(_ id: String) throws -> [String]
    /// Detaches the one drive with that identifier and leaves every other drive. Returns the identifiers of the
    /// drives the machine has afterwards, in order.
    func removeDrive(_ id: String, drive: String) throws -> [String]
    /// Where the adapter keeps the bundle of a registered machine. Its configuration there is what the machine
    /// boots with, so that is where a machine's effective hardware identity is read. Read only.
    func registeredBundle(_ id: String) throws -> URL
    /// Gives back what the adapter holds for a stopped machine besides its storage: an address lease, a device,
    /// a reservation. Called after a shutdown was confirmed. An adapter with nothing of the kind does nothing.
    func release(_ id: String) throws
}

/// What only a build needs: installing macOS from a restore image, Apple's Guest Provisioning and the export
/// of the finished machine. Not part of running instances.
public protocol BuildAdapter: VMAdapter {
    func export(_ id: String, to bundle: URL) throws
    /// A new macOS guest; installation from the restore image starts at once.
    func createMacOS(name: String, restoreImage: URL, memoryMiB: Int, cpuCores: Int, diskMiB: Int) throws -> String
    func installProgress(_ id: String) throws -> (installing: Bool, fraction: Double)
    /// First start after installation, with Apple's Guest Provisioning.
    func startProvisioning(_ id: String, account: ProvisioningAccount) throws
}

public extension VMAdapter {
    func release(_ id: String) throws {}
    func status(_ id: String) throws -> String {
        guard let vm = try list().first(where: { $0.id == id }) else { throw UTMError(.adapter, "UTM lists no machine \(id)") }
        return vm.status
    }
    /// Whether the adapter lists the machine. A listing that fails is an error, never "absent".
    func exists(_ id: String) throws -> Bool { try list().contains { $0.id == id } }
    /// Polls until the machine has the status, or the time is up. The budget is time on a clock that only runs
    /// forward (time since boot), not a number of polls and not the wall clock: whatever a request to the adapter
    /// or a pause really took counts, and the deadline is looked at before every poll. A pause counts for at least
    /// its nominal second, so a test that replaces `sleep` does not wait.
    func wait(_ id: String, status wanted: String, seconds: Int, sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) },
              now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) -> Bool {
        let began = now()
        var unslept: TimeInterval = 0      // nominal pause time that did not really pass
        func spent() -> TimeInterval { now() - began + unslept }
        while spent() < TimeInterval(seconds) {
            if (try? status(id)) == wanted { return true }
            guard spent() + 1 <= TimeInterval(seconds) else { return false }
            let paused = now()
            sleep(1)
            unslept += max(0, 1 - (now() - paused))
        }
        return false
    }
    func ipv4(_ id: String) -> String? {
        ((try? addresses(id)) ?? []).first { $0.range(of: "^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$", options: .regularExpression) != nil }
    }
}

/// What a Linux build and the check of a Linux archive need beyond running instances: a QEMU machine made from
/// a prepared disk, a program run through the guest agent, the machine's configuration as stock UTM holds it,
/// UTM's own Clone, and the export of the finished machine.
public protocol LinuxBuildAdapter: VMAdapter {
    func export(_ id: String, to bundle: URL) throws
    /// A new QEMU machine for aarch64 with hardware virtualization and UEFI: two VirtIO drives (the disk, then the
    /// seed), one emulated network adapter with the guest's SSH port forwarded to this Mac's loopback address,
    /// and a virtio-gpu-gl display.
    func createLinux(name: String, memoryMiB: Int, cpuCores: Int, disk: URL, seed: URL, sshPort: Int) throws -> String
    /// Runs one program in the guest through the QEMU guest agent and waits for it, at most `timeout` seconds.
    func guestRun(_ id: String, _ executable: String, _ arguments: [String], timeout: Int) throws -> (status: Int32?, output: String)
    /// What becomes the base: the first drive only, no port forward, the final name.
    func finalize(_ id: String, name: String) throws
    /// The machine's settings as key and value: name, architecture, memory_mib, cpu_cores, uefi, hypervisor,
    /// display, network_mode, mac_address, port_forwards, drives.
    func describe(_ id: String) throws -> [String: String]
    /// UTM's own Clone of a stopped machine. The caller finds the new machine by comparing listings.
    func duplicate(_ id: String) throws
    /// The hardware address of every network adapter, in adapter order.
    func macs(_ id: String) throws -> [String]
    func setMAC(_ id: String, adapter: Int, to address: String) throws
    /// What makes a clone an instance: its name, the address of its first adapter, its SSH forward and its
    /// first-boot seed as a second drive.
    func personalize(_ id: String, name: String, mac: String, sshPort: Int, seed: URL) throws
}

/// The platform an application is written for. Ubuntu and Debian share the Linux applications.
public enum Platform: String, Codable, CaseIterable, Sendable {
    case linux, macos
    /// A record written before the Linux applications were shared names the platform "ubuntu".
    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "linux", "ubuntu", "debian": self = .linux
        case "macos": self = .macos
        default: throw UTMError(.invalidInput, "an application platform is linux or macos: \(raw)")
        }
    }
    /// The `Backend` of a bundle's configuration.
    public var bundleBackend: String { self == .linux ? "QEMU" : "Apple" }
    /// The declaration an application of this platform starts from.
    public var applicationFile: String { self == .linux ? "compose.yaml" : "mise.toml" }
    /// What runs an application on this platform.
    public var runtime: String { self == .linux ? "Docker Compose" : "mise" }
    public static func of(bundleBackend: String) -> Platform? { allCases.first { $0.bundleBackend == bundleBackend } }
}

/// The three guests. What differs between them on the host is here and in the code that switches on it.
public enum GuestKind: String, Codable, CaseIterable, Sendable {
    case ubuntu, debian, macos
    public var isLinux: Bool { self != .macos }
    public var platform: Platform { isLinux ? .linux : .macos }
    /// The account of every new instance. Its owner is an administrator of the guest.
    public static let login = "vmuser"
    /// The account of an instance whose record names none: one made before every guest used the same name.
    public var earlierLogin: String { isLinux ? "ubuntu" : GuestKind.login }
    /// The `Backend` of the bundle's configuration.
    public var bundleBackend: String { platform.bundleBackend }
    /// The GPU path this kind of guest offers a workload. Whether a workload used it is observed apart from
    /// this, in a benchmark's `backend`.
    public var computeBackend: String { isLinux ? "vulkan-venus" : "metal-shim" }
    /// The GPU paths a recorded test of an application may name for this kind of guest. A macOS guest has two:
    /// Metal through the base's capability shim, and stock Metal without it, which PyTorch's MPS runs on. Which
    /// one a recipe ran on is the record's statement about that run, not what the base's own shim probe finds.
    public var testedBackends: [String] { isLinux ? [ObservedBackend.vulkanVenus] : [ObservedBackend.metalShim, ObservedBackend.metal] }
    public var applicationFile: String { platform.applicationFile }
    public var runtime: String { platform.runtime }
    /// The algorithm of the one digest a base's source is pinned by.
    public var sourceDigest: String { self == .debian ? "sha512" : "sha256" }
}
