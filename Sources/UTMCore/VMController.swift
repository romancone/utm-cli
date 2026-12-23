import Foundation

public struct VMInfo: Equatable {
    public let id: String, name: String, status: String
    public init(id: String, name: String, status: String) { self.id = id; self.name = name; self.status = status }
}
public enum StopMethod: String { case request, force, kill }
public struct ProvisioningAccount {
    public let username: String, fullName: String, passwordFile: URL
    public init(username: String, fullName: String, passwordFile: URL) { self.username = username; self.fullName = fullName; self.passwordFile = passwordFile }
}

/// What the host logic needs from a hypervisor front end. The real implementation is stock UTM (UTMStock);
/// tests use a stand-in. Every call is one operation; sequencing, waiting and decisions stay with the caller.
public protocol VMController {
    func version() throws -> String
    func list() throws -> [VMInfo]
    func start(_ id: String) throws
    func stop(_ id: String, by method: StopMethod) throws
    func delete(_ id: String) throws
    /// Registers a bundle; UTM copies it into its own storage and keeps the permissions it finds.
    func importBundle(_ bundle: URL) throws -> String
    func export(_ id: String, to bundle: URL) throws
    /// A new macOS guest; installation from the restore image starts at once.
    func createMacOS(name: String, restoreImage: URL, memoryMiB: Int, cpuCores: Int, diskMiB: Int) throws -> String
    func installProgress(_ id: String) throws -> (installing: Bool, fraction: Double)
    /// First start after installation, with Apple's Guest Provisioning.
    func startProvisioning(_ id: String, account: ProvisioningAccount) throws
    func addresses(_ id: String) throws -> [String]
    /// Keeps the first drive only. Returns the number of drives left.
    func keepFirstDriveOnly(_ id: String) throws -> Int
    func minimizeWindow(named name: String) throws -> Bool
}

public extension VMController {
    func status(_ id: String) throws -> String {
        guard let vm = try list().first(where: { $0.id == id }) else { throw UTMError("UTM lists no machine \(id)") }
        return vm.status
    }
    func exists(_ id: String) -> Bool { ((try? list()) ?? []).contains { $0.id == id } }
    /// Polls until the machine has the status, or the time is up.
    func wait(_ id: String, status wanted: String, seconds: Int, sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> Bool {
        for _ in 0..<max(1, seconds) {
            if (try? status(id)) == wanted { return true }
            sleep(1)
        }
        return false
    }
    func ipv4(_ id: String) -> String? {
        ((try? addresses(id)) ?? []).first { $0.range(of: "^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$", options: .regularExpression) != nil }
    }
}
