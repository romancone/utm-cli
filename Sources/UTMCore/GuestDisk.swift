import Foundation

/// Reads files of a stopped macOS guest from the disk in its bundle. The disk is attached read-only and its data
/// volume mounted read-only at a private folder; nothing is written to it.
public struct GuestDisk {
    public let runner: CommandRunner
    public init(runner: CommandRunner) { self.runner = runner }

    public func read(bundle: URL, path: String) throws -> String {
        let data = bundle.appendingPathComponent("Data")
        guard let image = ((try? FileManager.default.contentsOfDirectory(atPath: data.path)) ?? []).sorted().first(where: { $0.hasSuffix(".img") }) else {
            throw UTMError("no disk image in \(bundle.lastPathComponent)")
        }
        let attach = try runner.require("attaching the guest disk", "/usr/sbin/diskutil", ["image", "attach", "--readOnly", "--noMount", data.appendingPathComponent(image).path], timeout: 120)
        guard let disk = attach.out.split(separator: "\n").first?.split(separator: " ").first.map(String.init), disk.hasPrefix("/dev/") else {
            throw UTMError("could not attach the guest disk: \(attach.out)")
        }
        defer { runner.run("/usr/bin/hdiutil", ["detach", disk, "-quiet"], timeout: 60) }
        let list = try runner.require("listing the guest's volumes", "/usr/sbin/diskutil", ["apfs", "list", "-plist"], timeout: 60)
        guard let volume = GuestDisk.dataVolume(apfsList: Data(list.stdout.utf8), disk: String(disk.dropFirst("/dev/".count))) else {
            throw UTMError("no data volume on the guest disk")
        }
        let mount = FileManager.default.temporaryDirectory.appendingPathComponent("utm-cli-guest-\(UUID().uuidString)")
        try Files.makeDirectory(mount)
        defer { try? FileManager.default.removeItem(at: mount) }
        try runner.require("mounting the guest's data volume read-only", "/usr/sbin/diskutil", ["mount", "readOnly", "-mountPoint", mount.path, volume], timeout: 120)
        defer { runner.run("/usr/sbin/diskutil", ["unmount", mount.path], timeout: 60) }
        let rel = path.hasPrefix("/") ? String(path.dropFirst()) : path
        guard let text = Files.text(mount.appendingPathComponent("private").appendingPathComponent(rel)) else {
            throw UTMError("the guest disk has no /\(rel)")
        }
        return text
    }
    /// The device of the volume with the Data role in the APFS container whose physical store is on this disk.
    public static func dataVolume(apfsList: Data, disk: String) -> String? {
        guard let root = try? PropertyListSerialization.propertyList(from: apfsList, format: nil) as? [String: Any],
              let containers = root["Containers"] as? [[String: Any]] else { return nil }
        for c in containers {
            let stores = (c["PhysicalStores"] as? [[String: Any]] ?? []).compactMap { $0["DeviceIdentifier"] as? String }
            guard stores.contains(where: { $0.hasPrefix(disk + "s") }) else { continue }
            for v in c["Volumes"] as? [[String: Any]] ?? [] where (v["Roles"] as? [String] ?? []).contains("Data") {
                if let d = v["DeviceIdentifier"] as? String { return d }
            }
        }
        return nil
    }
}
