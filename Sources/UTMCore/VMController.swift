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

/// What the host logic needs from a hypervisor front end. The real implementation is stock UTM (StockUTM);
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
    /// Where the front end keeps the bundle of a registered machine. Its configuration there is what the machine
    /// boots with, so that is where a machine's effective hardware identity is read. Read only.
    func registeredBundle(_ id: String) throws -> URL
}

public extension VMController {
    func status(_ id: String) throws -> String {
        guard let vm = try list().first(where: { $0.id == id }) else { throw UTMError("UTM lists no machine \(id)") }
        return vm.status
    }
    /// Whether UTM lists the machine. A listing that fails is an error, never "absent".
    func exists(_ id: String) throws -> Bool { try list().contains { $0.id == id } }
    /// Polls until the machine has the status, or the time is up. The budget is time, not polls: what each
    /// request to UTM took counts against it, as does each pause. (Pauses count at their nominal length, so a
    /// test that replaces `sleep` does not wait.)
    func wait(_ id: String, status wanted: String, seconds: Int, sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }) -> Bool {
        var spent: TimeInterval = 0
        while true {
            let asked = Date()
            if (try? status(id)) == wanted { return true }
            spent += Date().timeIntervalSince(asked)
            guard spent + 1 <= TimeInterval(seconds) else { return false }
            sleep(1); spent += 1
        }
    }
    func ipv4(_ id: String) -> String? {
        ((try? addresses(id)) ?? []).first { $0.range(of: "^[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+$", options: .regularExpression) != nil }
    }
}
