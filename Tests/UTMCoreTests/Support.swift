import Foundation
@testable import UTMCore

/// A runner whose answers a test scripts; anything it does not answer goes to the real system.
final class ScriptedRunner: CommandRunner {
    var handler: (String, [String]) -> ProcessResult?
    private(set) var calls: [(String, [String])] = []
    private let lock = NSRecursiveLock()        // a benchmark calls the runner from two threads
    init(_ handler: @escaping (String, [String]) -> ProcessResult? = { _, _ in nil }) { self.handler = handler }
    func run(_ executable: String, _ arguments: [String], input: Data?, timeout: TimeInterval?, environment: [String: String]?, directory: String?) -> ProcessResult {
        lock.lock()
        calls.append((executable, arguments))
        let scripted = handler(executable, arguments)
        lock.unlock()
        if let r = scripted { return r }
        return SystemRunner().run(executable, arguments, input: input, timeout: timeout, environment: environment, directory: directory)
    }
    func called(_ executable: String) -> Int { calls.filter { $0.0 == executable }.count }
}

/// UTM, as far as the host logic can tell: a list of machines, with the failures a test asks for.
final class FakeUTM: BuildAdapter {
    struct Machine { var name: String; var status: String; var readOnlyEntries: Int; var machineIdentifier: String; var bundle: URL? = nil }
    var machines: [String: Machine] = [:]
    var importError: UTMError?
    var importReturns: String?          // another identifier than the bundle's
    var addressesByID: [String: [String]] = [:]
    var stopsHonoured: Set<StopMethod> = [.force, .kill]
    var listError: UTMError?
    var statusSeconds: TimeInterval = 0     // how long one status request takes
    private(set) var deleted: [String] = []
    private(set) var stopRequests: [StopMethod] = []

    func version() throws -> String { "5.0.9" }
    private(set) var listCalls = 0
    var onList: () -> Void = {}
    func list() throws -> [VMInfo] {
        listCalls += 1
        onList()
        if statusSeconds > 0 { Thread.sleep(forTimeInterval: statusSeconds) }
        if let listError { throw listError }
        return machines.map { VMInfo(id: $0.key, name: $0.value.name, status: $0.value.status) }
    }
    func registeredBundle(_ id: String) throws -> URL {
        guard let b = machines[id]?.bundle else { throw UTMError("UTM: no bundle for machine \(id)") }
        return b
    }
    func start(_ id: String) throws { machines[id]?.status = "started" }
    func stop(_ id: String, by method: StopMethod) throws { stopRequests.append(method); if stopsHonoured.contains(method) { machines[id]?.status = "stopped" } }
    func delete(_ id: String) throws {
        if let deleteError { throw deleteError }
        if deleteDoesNothing { return }
        guard machines.removeValue(forKey: id) != nil else { throw UTMError("no such machine") }; deleted.append(id)
    }
    /// Like UTM, it keeps its own copy of what it imports: that copy is what the machine would boot with.
    let registry = FileManager.default.temporaryDirectory.appendingPathComponent("utm-cli-fake-utm-\(UUID().uuidString)")
    private(set) var imports = 0
    func importBundle(_ bundle: URL) throws -> String {
        imports += 1
        let config = try BundleConfig(bundle: bundle)
        let id = importReturns ?? config.uuid
        let kept = registry.appendingPathComponent("\(id).utm")
        try FileManager.default.createDirectory(at: registry, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: bundle, to: kept)
        machines[id] = Machine(name: config.name, status: "stopped", readOnlyEntries: try CopyManager.readOnlyEntries(bundle).count,
                                machineIdentifier: (try? HardwareIdentity(config: config).machineIdentifier) ?? "", bundle: kept)
        if let importError { throw importError }
        return id
    }
    func export(_ id: String, to bundle: URL) throws {}
    func createMacOS(name: String, restoreImage: URL, memoryMiB: Int, cpuCores: Int, diskMiB: Int) throws -> String { "new" }
    func installProgress(_ id: String) throws -> (installing: Bool, fraction: Double) { (false, 1) }
    func startProvisioning(_ id: String, account: ProvisioningAccount) throws {}
    func addresses(_ id: String) throws -> [String] { addressesByID[id] ?? [] }
    var deleteError: UTMError?
    var deleteDoesNothing = false
    private(set) var removedDrives: [String] = []
    /// Like UTM, it changes the configuration it keeps: the named drive goes, the others stay.
    func removeDrive(_ id: String, drive: String) throws -> [String] {
        guard let bundle = machines[id]?.bundle else { throw UTMError("no such machine") }
        var config = try BundleConfig(bundle: bundle)
        var drives = config.plist["Drive"] as? [[String: Any]] ?? []
        drives.removeAll { ($0["Identifier"] as? String) == drive }
        config.plist["Drive"] = drives
        try config.write(to: bundle)
        removedDrives.append(drive)
        return config.drives.map(\.identifier)
    }
    func minimizeWindow(named name: String) throws -> Bool { true }
}

enum Fixture {
    static func temporary() throws -> URL {
        let u = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("utm-cli-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static var repository: URL {
        var u = URL(fileURLWithPath: #filePath)
        while u.path != "/" { u.deleteLastPathComponent(); if FileManager.default.fileExists(atPath: u.appendingPathComponent("Package.swift").path) { return u } }
        return u
    }
    /// The macOS guest helpers as the library carries them, written out under their guest names for the tests
    /// that run them.
    static let guestAssets: URL = {
        let u = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("utm-cli-test-assets-\(UUID().uuidString)")
        try! GuestAssets.stage(GuestAssets.macos, into: u)
        return u
    }()
    static let linuxAssets: URL = {
        let u = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("utm-cli-test-assets-\(UUID().uuidString)")
        try! GuestAssets.stage(GuestAssets.linux, into: u)
        return u
    }()

    static let pins: [String: Any] = [
        "tools": ["mise": ["version": "1.0", "url": "https://example.invalid/mise.tar.gz", "sha256": String(repeating: "a", count: 64), "archive_binary": "mise/bin/mise"],
                  "uv": ["version": "1.0", "url": "https://example.invalid/uv.tar.gz", "sha256": String(repeating: "b", count: 64), "archive_binary": "uv/uv"]],
        "metal_shim": ["repository": "https://example.invalid/shim", "commit": String(repeating: "c", count: 40), "path": "libs/shim"],
        "workspace": ["jupyterlab": "4.7.0", "python": "3.12.16"],
    ]
    /// build.toml as a tree.
    static let config: [String: Any] = pins
    /// Writes a tree of tables and strings as TOML.
    static func writeConfig(_ object: [String: Any], in folder: URL) throws -> URL {
        var out = ""
        func emit(_ table: [String: Any], _ path: [String]) {
            let values = table.filter { !($0.value is [String: Any]) }.sorted { $0.key < $1.key }
            if !path.isEmpty && !values.isEmpty { out += "[\(path.joined(separator: "."))]\n" }
            for (k, v) in values { out += "\(k) = \"\(v)\"\n" }
            for (k, v) in table.sorted(by: { $0.key < $1.key }) { if let t = v as? [String: Any] { emit(t, path + [k]) } }
        }
        emit(object, [])
        let u = folder.appendingPathComponent("build-\(UUID().uuidString).toml")
        try out.write(to: u, atomically: true, encoding: .utf8)
        return u
    }
    static func changed(_ path: [String], to value: Any?) -> [String: Any] {
        func set(_ d: [String: Any], _ p: ArraySlice<String>) -> [String: Any] {
            var d = d
            if p.count == 1 { if let value { d[p.first!] = value } else { d.removeValue(forKey: p.first!) } }
            else { d[p.first!] = set(d[p.first!] as? [String: Any] ?? [:], p.dropFirst()) }
            return d
        }
        return set(config, path[...])
    }

    /// A small sealed macOS base: a read-only bundle with a configuration, a disk and its manifest.
    static func sealedBase(in folder: URL, name: String = "macos-27-arm64-r1") throws -> URL {
        let bundle = folder.appendingPathComponent("\(name).utm")
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Data"), withIntermediateDirectories: true)
        let plist: [String: Any] = ["Backend": "Apple", "ConfigurationVersion": 4,
                                    "Information": ["Name": name, "UUID": "00000000-0000-4000-8000-000000000000"],
                                    "Network": [["MacAddress": "5e:1b:20:b4:7c:95", "Mode": "Shared"]],
                                    "Drive": [["Identifier": "D", "ImageName": "D.img", "ReadOnly": false, "Nvme": false]],
                                    "System": ["Architecture": "aarch64", "CPUCount": 4, "MacPlatform": ["MachineIdentifier": Data([1, 2, 3])], "MemorySize": 6144]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: bundle.appendingPathComponent("config.plist"))
        try Data((0..<4096).map { _ in UInt8.random(in: 0...255) }).write(to: bundle.appendingPathComponent("Data/D.img"))
        Files.setWritable(bundle, false)
        let tree = try Digest.tree(bundle)
        let manifest: [String: Any] = [
            "name": name, "os": "macos", "release": "27", "arch": "arm64", "revision": "r1", "built_utc": "2026-12-23T00:00:00Z", "build_seconds": 1,
            "source": ["url": "https://example.invalid/x.ipsw", "build": "26C62", "version": "27.3", "sha256": String(repeating: "0", count: 64), "bytes": 1, "checksum_check": "test"],
            "config": ["file": "build.toml", "sha256": String(repeating: "0", count: 64), "tools": pins["tools"]!],
            "builder": ["guest_assets_sha256": "x", "guest_assets": [String: String]()],
            "host": ["macos": "27.3", "utm": "5.0.9", "model": "Mac", "memory_gib": 16, "compiler": "clang", "macos_sdk": "27.3"],
            "guest": ["version": "27.3", "build": "26C62", "model": "VirtualMac2,1", "login_user": "vmuser", "seal_record": [String](), "screen_sharing": "test"],
            "metal_shim": ["repository": "https://example.invalid/shim", "commit": String(repeating: "c", count: 40), "path": "libs/shim", "source_files": [String: String](),
                           "install_dir": ShimBuild.guestDirectory, "launcher": ShimBuild.launcher, "files": [ShimBuild.library: "f2"],
                           "verification": ["artifacts": "test", "probe_without_shim": [String](), "probe_with_shim": [String](), "probe": "passed", "host_ForceUnrestrictedDeviceFeatureLevel": "1"]],
            "firewall": ["ruleset_sha256": "r", "loaded_rules": 25, "verified": "test"],
            "copies": [String: String](), "manual_actions": [[String: Any]](),
            "hardware": ["architecture": "aarch64", "cpu_cores": 4, "memory_mib": 6144, "disk_gib": 64, "backend": "Apple", "network": "shared"],
            "bundle": ["name": "\(name).utm", "tree_sha256": tree.digest, "bytes": 1, "digest_method": "test", "files": tree.files.map { ["path": $0.path, "sha256": $0.sha256] }],
        ]
        try JSONSerialization.data(withJSONObject: manifest).write(to: BaseManifest.url(forBundle: bundle))
        return bundle
    }
}
