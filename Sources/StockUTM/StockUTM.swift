import Foundation
import CLICore

public struct VMRef: Equatable {
    public let id, name, status, backend, path: String
    public init(id: String, name: String, status: String, backend: String, path: String) { self.id = id; self.name = name; self.status = status; self.backend = backend; self.path = path }
}

/// What utm-cli needs from UTM. The real implementation talks to stock UTM; tests use a stand-in.
public protocol VMHost {
    func list() throws -> [VMRef]
    func open(package: String) throws
    func start(id: String) throws
    func stop(id: String, by kind: String) throws
    func delete(id: String) throws
    func reloadConfiguration(id: String) throws
}

/// Stock UTM through its documented scripting interface (Apple Events, sent with osascript). No modified build,
/// no private API. macOS asks once whether the calling program may control UTM (Privacy & Security, Automation).
public struct UTMApp: VMHost {
    public static let bundleID = "com.utmapp.UTM"
    public init() {}

    func tell(_ body: [String], timeout: TimeInterval = 180) -> ProcessResult {
        var args = ["-s", "s", "-e", "tell application id \"\(UTMApp.bundleID)\""]
        for l in body { args += ["-e", l] }
        return Shell.run("/usr/bin/osascript", args + ["-e", "end tell"], timeout: timeout)
    }
    static func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
    func checked(_ r: ProcessResult, _ what: String) throws {
        guard r.ok else {
            let e = r.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if e.contains("-1743") || e.contains("Not authorized") { throw CLIError("UTM refused the request: this program is not allowed to control UTM. Allow it in System Settings, Privacy & Security, Automation, then retry", code: 77) }
            throw CLIError("UTM: \(what) failed: \(e)")
        }
    }
    public static var installedVersion: String? {
        guard let d = NSDictionary(contentsOfFile: "/Applications/UTM.app/Contents/Info.plist") else { return nil }
        return d["CFBundleShortVersionString"] as? String
    }

    public func list() throws -> [VMRef] {
        let r = tell(["set o to \"\"", "repeat with v in virtual machines", "set p to \"\"", "try", "set p to POSIX path of (file of v as alias)", "end try",
                      "set o to o & (id of v) & tab & (name of v) & tab & (status of v as text) & tab & (backend of v as text) & tab & p & linefeed", "end repeat", "return o"])
        try checked(r, "list")
        return UTMApp.parseList(r.stdout)
    }
    public static func parseList(_ raw: String) -> [VMRef] {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("\"") && s.hasSuffix("\"") && s.count >= 2 { s = String(s.dropFirst().dropLast()) }
        return s.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t").split(separator: "\n").compactMap { line in
            let f = line.components(separatedBy: "\t"); guard f.count == 5 else { return nil }
            var p = f[4]; while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
            return VMRef(id: f[0], name: f[1], status: f[2], backend: f[3], path: p)
        }
    }
    /// Registers a package where it is (UTM calls this a shortcut). Nothing is copied.
    public func open(package: String) throws { try checked(tell(["open POSIX file \(UTMApp.q(package))"], timeout: 60), "open") }
    public func start(id: String) throws { try checked(tell(["start virtual machine id \(UTMApp.q(id))"], timeout: 300), "start") }
    public func stop(id: String, by kind: String) throws {
        guard ["request", "force", "kill"].contains(kind) else { throw CLIError("unknown stop kind") }
        try checked(tell(["stop virtual machine id \(UTMApp.q(id)) by \(kind)"], timeout: 120), "stop")
    }
    public func delete(id: String) throws { try checked(tell(["delete virtual machine id \(UTMApp.q(id))"], timeout: 120), "delete") }
    /// Makes UTM read a stopped VM's config.plist again after it was changed on disk.
    public func reloadConfiguration(id: String) throws { try checked(tell(["reload configuration of virtual machine id \(UTMApp.q(id))"], timeout: 60), "reload configuration") }
    /// A picture of the guest's display as UTM shows it (the guest only, never the Mac's screen).
    public func captureScreen(id: String, to file: String) throws { try checked(tell(["capture screen virtual machine id \(UTMApp.q(id)) to POSIX file \(UTMApp.q(file))"], timeout: 60), "capture screen") }
}

/// The native configuration of a package (config.plist). utm-cli edits only an instance's copy, never a source package.
public enum NativeConfig {
    public static func read(_ package: URL) throws -> [String: Any] {
        var fmt = PropertyListSerialization.PropertyListFormat.xml
        guard let p = try PropertyListSerialization.propertyList(from: Data(contentsOf: package.appendingPathComponent("config.plist")), options: [.mutableContainersAndLeaves], format: &fmt) as? [String: Any] else {
            throw CLIError("cannot read config.plist in \(package.lastPathComponent)")
        }
        guard (p["ConfigurationVersion"] as? Int) == 4 else { throw CLIError("unsupported UTM configuration version in \(package.lastPathComponent)") }
        return p
    }
    public static func write(_ config: [String: Any], _ package: URL) throws {
        try PropertyListSerialization.data(fromPropertyList: config, format: .xml, options: 0).write(to: package.appendingPathComponent("config.plist"), options: .atomic)
    }
    public static func backend(_ c: [String: Any]) -> String { (c["Backend"] as? String) ?? "" }
    public static func randomMAC() -> String {
        var b = (0..<6).map { _ in UInt8.random(in: 0...255) }; b[0] = (b[0] & 0xFC) | 0x02      // locally administered, unicast
        return b.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    public static let seedDriveName = "access-seed.iso"
    /// The identifier of the one drive a guest accepts as its access seed. UTM derives the VirtIO serial number from it.
    public static let seedIdentifier = "55544D53-4545-4401-8000-000000000001"

    public struct Identity { public let id: String; public let mac: String }
    /// New identity for a copy: its own UUID, name and hardware address on every interface.
    public static func personalize(_ c: inout [String: Any], name: String) -> Identity {
        let id = UUID().uuidString, mac = randomMAC()
        var info = c["Information"] as? [String: Any] ?? [:]; info["UUID"] = id; info["Name"] = name; c["Information"] = info
        if var nets = c["Network"] as? [[String: Any]] { for i in nets.indices { nets[i]["MacAddress"] = i == 0 ? mac : randomMAC() }; c["Network"] = nets }
        return Identity(id: id, mac: mac)
    }
    /// Adds the designated read-only seed drive. Any earlier seed entry is replaced, so there is never more than one.
    public static func attachSeed(_ c: inout [String: Any]) {
        var drives = c["Drive"] as? [[String: Any]] ?? []
        drives.removeAll { ($0["ImageName"] as? String) == seedDriveName || ($0["Identifier"] as? String) == seedIdentifier }
        if backend(c) == "QEMU" { drives.append(["Identifier": seedIdentifier, "ImageName": seedDriveName, "ImageType": "Disk", "Interface": "VirtIO", "InterfaceVersion": 1, "ReadOnly": true]) }
        else { drives.append(["Identifier": seedIdentifier, "ImageName": seedDriveName, "Nvme": false, "ReadOnly": true]) }
        c["Drive"] = drives
    }
    public static func memoryMiB(_ c: [String: Any]) -> Int? { (c["System"] as? [String: Any])?["MemorySize"] as? Int }
    public static func setMemory(_ c: inout [String: Any], miB: Int) {
        var sys = c["System"] as? [String: Any] ?? [:]; sys["MemorySize"] = miB; c["System"] = sys
    }
    /// Memory that stays with the Mac itself, whatever the VMs get: 10 GiB, or half of the Mac's memory on a smaller
    /// Mac. UTM_CLI_HOST_RESERVE_MIB changes it.
    public static func hostReserveMiB(hostBytes: UInt64 = ProcessInfo.processInfo.physicalMemory, environment: [String: String] = ProcessInfo.processInfo.environment) -> Int {
        if let e = environment["UTM_CLI_HOST_RESERVE_MIB"], let v = Int(e), v >= 0 { return v }
        let host = Int(hostBytes / 1_048_576)
        return host >= 16384 ? 10240 : host / 2
    }
    /// The memory an instance gets when the owner names none: what the image asks for, but never more than the Mac
    /// can give while keeping its reserve (6 GiB on a 16 GiB Mac).
    public static func defaultMemoryMiB(image: Int?, hostBytes: UInt64 = ProcessInfo.processInfo.physicalMemory, environment: [String: String] = [:]) -> Int {
        let room = max(2048, (Int(hostBytes / 1_048_576) - hostReserveMiB(hostBytes: hostBytes, environment: environment)) / 1024 * 1024)
        return min(image ?? room, room)
    }
    /// Whether one more VM of `wanted` MiB fits beside the running ones without touching the reserve.
    public static func fits(wanted: Int, running: Int, hostBytes: UInt64 = ProcessInfo.processInfo.physicalMemory, environment: [String: String] = ProcessInfo.processInfo.environment) -> (ok: Bool, detail: String) {
        let host = Int(hostBytes / 1_048_576), reserve = hostReserveMiB(hostBytes: hostBytes, environment: environment), left = host - running - wanted
        return (left >= reserve, "this Mac has \(host) MiB; running instances use \(running) MiB; this one asks for \(wanted) MiB; \(max(left, 0)) MiB would stay for the Mac, the rule is at least \(reserve) MiB")
    }
    /// Adds one more drive, a data disk the owner attaches. It never gets the seed's identifier.
    public static func attachDisk(_ c: inout [String: Any], imageName: String, readOnly: Bool) {
        var drives = c["Drive"] as? [[String: Any]] ?? []
        let id = UUID().uuidString
        if backend(c) == "QEMU" { drives.append(["Identifier": id, "ImageName": imageName, "ImageType": "Disk", "Interface": "VirtIO", "InterfaceVersion": 1, "ReadOnly": readOnly]) }
        else { drives.append(["Identifier": id, "ImageName": imageName, "Nvme": false, "ReadOnly": readOnly]) }
        c["Drive"] = drives
    }
    /// QEMU user networking: guest SSH on one loopback port of the Mac and nowhere else. With `isolated`, QEMU also
    /// refuses every connection the guest opens (to the Mac, the local network and the internet).
    public static func forwardSSH(_ c: inout [String: Any], hostPort: Int, isolated: Bool) {
        guard var nets = c["Network"] as? [[String: Any]], !nets.isEmpty else { return }
        nets[0]["PortForward"] = [["Protocol": "TCP", "HostAddress": "127.0.0.1", "HostPort": hostPort, "GuestAddress": "", "GuestPort": 22] as [String: Any]]
        nets[0]["IsolateFromHost"] = isolated
        c["Network"] = nets
    }
}
