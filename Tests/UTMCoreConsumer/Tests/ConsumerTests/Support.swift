import Foundation
import UTMCore

/// The consumer's own execution adapter: machines are entries in memory and folders on disk. It records every call.
final class RecordingAdapter: VMAdapter {
    struct Machine { var name: String; var status: String; var bundle: URL }
    var machines: [String: Machine] = [:]
    private(set) var calls: [String] = []
    var honoursRequest = false          // whether a stop request alone stops a machine
    let store: URL
    init(store: URL) { self.store = store }

    func count(_ call: String) -> Int { calls.filter { $0.hasPrefix(call) }.count }
    func version() throws -> String { calls.append("version"); return "consumer-adapter 1" }
    func list() throws -> [VMInfo] { machines.map { VMInfo(id: $0.key, name: $0.value.name, status: $0.value.status) } }
    func start(_ id: String) throws { calls.append("start \(id)"); machines[id]?.status = "started" }
    func stop(_ id: String, by method: StopMethod) throws {
        calls.append("stop \(id) \(method.rawValue)")
        if method != .request || honoursRequest { machines[id]?.status = "stopped" }
    }
    func delete(_ id: String) throws {
        calls.append("delete \(id)")
        guard let m = machines.removeValue(forKey: id) else { throw UTMError(.adapter, "no machine \(id)") }
        try? FileManager.default.removeItem(at: m.bundle)
    }
    func importBundle(_ bundle: URL) throws -> String {
        let config = try BundleConfig(bundle: bundle)
        calls.append("import \(config.uuid)")
        let kept = store.appendingPathComponent("\(config.uuid).utm")
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: bundle, to: kept)
        machines[config.uuid] = Machine(name: config.name, status: "stopped", bundle: kept)
        return config.uuid
    }
    func addresses(_ id: String) throws -> [String] { [] }
    func removeDrive(_ id: String, drive: String) throws -> [String] { throw UTMError(.adapter, "not supported by this adapter") }
    func registeredBundle(_ id: String) throws -> URL {
        guard let m = machines[id] else { throw UTMError(.adapter, "no machine \(id)") }
        return m.bundle
    }
    func release(_ id: String) throws { calls.append("release \(id) while \(machines[id]?.status ?? "absent")") }
}

/// The consumer's own identity registry: a dictionary. It can be told to answer with a prepared binding.
final class MemoryRegistry: IdentityRegistry {
    var kept: [String: IdentityBinding] = [:]
    var answer: ((IdentityBinding) -> IdentityBinding)?
    private(set) var reservations = 0
    func reserveOrLoad(_ name: String, candidate: IdentityBinding) throws -> IdentityBinding {
        reservations += 1
        if let k = kept[name] { return k }
        let b = answer?(candidate) ?? candidate
        kept[name] = b
        return b
    }
    func bindings() throws -> [IdentityBinding] { Array(kept.values) }
    var releaseFails = false
    func release(_ name: String) throws {
        if releaseFails { throw UTMError(.other, "the registry is not reachable") }
        kept.removeValue(forKey: name)
    }
}

/// The consumer's command runner. Host tools run for real and are recorded. The guest is a stand-in: `nc` and
/// `ssh` are answered here from the adapter's state, as an Ubuntu guest that finished its first boot would.
final class GuestRunner: CommandRunner {
    let adapter: RecordingAdapter
    let registry: MemoryRegistry
    var guestShutsDown = true
    private(set) var executables: [String] = []
    private(set) var guestCommands: [String] = []
    var onGuestCommand: (String) -> Void = { _ in }
    init(adapter: RecordingAdapter, registry: MemoryRegistry) { self.adapter = adapter; self.registry = registry }

    /// The instance a connection to this loopback port reaches, if its machine runs.
    func running(port: String?) -> (binding: IdentityBinding, id: String)? {
        guard let b = registry.kept.values.first(where: { $0.sshPort.map(String.init) == port }), adapter.machines[b.hardware.uuid]?.status == "started" else { return nil }
        return (b, b.hardware.uuid)
    }
    func run(_ executable: String, _ arguments: [String], input: Data?, timeout: TimeInterval?, environment: [String: String]?, directory: String?) -> ProcessResult {
        executables.append(executable)
        if executable == "/usr/bin/nc" { return ProcessResult(status: running(port: arguments.last) == nil ? 1 : 0) }
        if executable == "/usr/bin/ssh" {
            let port = arguments.firstIndex(of: "-p").map { arguments[$0 + 1] }
            guard let guest = running(port: port), let command = arguments.last else { return ProcessResult(status: 255, stderr: "Connection refused") }
            guestCommands.append(command)
            onGuestCommand(command)
            if command.contains("cloud-init status") { return ProcessResult(status: 0, stdout: "status: done\n") }
            if command.contains("cloud-init query v1.instance_id") { return ProcessResult(status: 0, stdout: "\(guest.binding.instanceID)\n\(guest.binding.name)\n1\n") }
            if command.contains("poweroff") { if guestShutsDown { adapter.machines[guest.id]?.status = "stopped" }; return ProcessResult(status: 0) }
            if command.contains("df -Pk") { return ProcessResult(status: 0, stdout: "/dev/vda1 23284224 2818404 20465820 13% /\n") }
            if command.contains("vulkaninfo") { return ProcessResult(status: 0, stdout: "deviceName = llvmpipe (LLVM 21, 128 bits)\ndeviceType = PHYSICAL_DEVICE_TYPE_CPU\n") }
            return ProcessResult(status: 0)
        }
        return SystemRunner().run(executable, arguments, input: input, timeout: timeout, environment: environment, directory: directory)
    }
}

enum Scratch {
    static func folder() throws -> URL {
        let u = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("utmcore-consumer-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    /// The repository's language-neutral fixtures, which this package reads as plain files.
    static var fixtures: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("fixtures") }
    static var package: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }

    static let tag = "ubuntu-26.04-arm64-r1"
    static let sourceDigest = String(repeating: "1", count: 64), cloudInitDigest = String(repeating: "7", count: 64)

    /// A small archive laid out like a published Ubuntu base, and its public manifest. Made with the system's zip.
    static func release(in folder: URL) throws -> (zip: URL, manifest: URL) {
        let bundle = folder.appendingPathComponent("\(tag).utm")
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Data"), withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "Backend": "QEMU", "ConfigurationVersion": 4,
            "Information": ["Name": tag, "UUID": "00000000-0000-4000-8000-000000000000"],
            "System": ["Architecture": "aarch64", "CPUCount": 4, "MemorySize": 6144, "Target": "virt"],
            "Drive": [["Identifier": "11111111-2222-4333-8444-555555555555", "ImageName": "disk.qcow2", "ImageType": "Disk", "Interface": "VirtIO", "InterfaceVersion": 1, "ReadOnly": false]],
            "Network": [["Hardware": "virtio-net-pci", "MacAddress": "52:0E:4B:62:01:A0", "Mode": "Emulated", "PortForward": [[String: Any]]()]],
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: bundle.appendingPathComponent("config.plist"))
        try Data((0..<8192).map { _ in UInt8.random(in: 0...255) }).write(to: bundle.appendingPathComponent("Data/disk.qcow2"))
        try Data(count: 1024).write(to: bundle.appendingPathComponent("Data/efi_vars.fd"))
        let zip = folder.appendingPathComponent("\(tag)-utm.zip")
        // -r writes the explicit directory entries a base archive has; nothing is fed through a pipe.
        let made = SystemRunner().run("/usr/bin/zip", ["-X", "-0", "-q", "-r", zip.path, "\(tag).utm"], input: nil, timeout: 60, environment: nil, directory: folder.path)
        guard made.ok else { throw UTMError("zip: \(made.err)") }
        try FileManager.default.removeItem(at: bundle)
        let manifest = folder.appendingPathComponent("\(tag).manifest.json")
        let document: [String: Any] = ["os": "ubuntu", "release": "26.04", "arch": "arm64", "revision": "r1", "built_utc": "2026-12-22T22:25:27Z", "sha256": try Digest.sha256(zip),
                                       "recipe": ["commit": String(repeating: "6", count: 40), "source_sha256": sourceDigest, "cloud_init_sha256": cloudInitDigest],
                                       "builder": ["commit": String(repeating: "8", count: 40)]]
        try JSONSerialization.data(withJSONObject: document, options: [.sortedKeys]).write(to: manifest)
        return (zip, manifest)
    }
    static var pin: BasePin {
        var p = BasePin(os: .ubuntu, release: "26.04", revision: "r1")
        p.sourceSHA256 = sourceDigest; p.cloudInitSHA256 = cloudInitDigest
        return p
    }
}

/// A consumer's whole setup: its storage, adapter, registry, runner and one verified base.
struct Host {
    let root: URL
    let adapter: RecordingAdapter
    let registry = MemoryRegistry()
    let runner: GuestRunner
    let manager: CopyManager
    let verifier: ArtifactVerifier
    let base: VerifiedBase
    let baseResources: Resources

    init() throws {
        root = try Scratch.folder()
        adapter = RecordingAdapter(store: root.appendingPathComponent("adapter"))
        runner = GuestRunner(adapter: adapter, registry: registry)
        manager = CopyManager(runner: runner, vm: adapter, data: DataRoot(root.appendingPathComponent("data")), registry: registry)
        manager.sleep = { _ in }
        verifier = ArtifactVerifier(runner: runner)
        let release = try Scratch.release(in: root.appendingPathComponent("download"))
        let checked = try verifier.verifyArchive(release.zip, manifest: release.manifest, pin: Scratch.pin)
        base = try verifier.extract(release.zip, checked: checked, pin: Scratch.pin, into: root.appendingPathComponent("bases"))
        let config = try BundleConfig(bundle: base.bundleURL)
        baseResources = Resources(cpuCores: config.cpuCores, memoryMiB: config.memoryMiB)
    }
    func plan(_ name: String, cores: Int = 2, memory: Int = 2048, application: ApplicationRecipe? = nil, settings: [String: String] = [:]) throws -> LaunchPlan {
        try Planner.plan(name: name, base: base, baseResources: baseResources, application: application, settings: settings, resources: Resources(cpuCores: cores, memoryMiB: memory),
                         hostCores: 8, hostMemoryMiB: 16384)
    }
    @discardableResult func create(_ name: String) throws -> CopyRecord { try manager.create(plan: try plan(name), base: base) }
}

func kind(_ body: () throws -> Void) -> FailureKind? {
    do { try body(); return nil } catch let e as UTMError { return e.kind } catch { return .other }
}
