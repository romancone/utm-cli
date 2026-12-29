import Foundation

/// The official cloud image a Linux base is built from, as the caller names it: its address, the publisher's
/// build identifier and the one digest its distribution is pinned by. What differs between the two distributions
/// in verifying the source and the booted guest is here.
public struct LinuxSource: Equatable {
    public let os: GuestKind
    public let release: String
    public let url: String
    public let build: String        // Ubuntu: the serial, 20261212. Debian: the build with its suffix, 20261217-2695
    public let digest: String       // Ubuntu: SHA-256. Debian: SHA-512
    public static let releases: [GuestKind: [String]] = [.ubuntu: ["26.04"], .debian: ["13"]]
    /// The suite a Debian release takes its kernel from.
    static let backports = ["13": "trixie-backports"]

    public init(os: GuestKind, release: String, url: String, build: String, digest: String) throws {
        guard os.isLinux else { throw UTMError("a Linux base is ubuntu or debian", code: 2) }
        guard let supported = LinuxSource.releases[os], supported.contains(release) else {
            throw UTMError(.incompatible, "this version builds \(LinuxSource.releases.sorted { $0.key.rawValue < $1.key.rawValue }.map { "\($0.key.rawValue) \($0.value.joined(separator: ", "))" }.joined(separator: " and ")); it has no \(os.rawValue) \(release)", code: 2)
        }
        guard url.hasPrefix("https://") || url.hasPrefix("file:///") else { throw UTMError("--source-url must be an https:// address (or file:/// for a local mirror)", code: 2) }
        let d = digest.lowercased()
        switch os {
        case .ubuntu:
            guard url.hasSuffix(".img") else { throw UTMError("--source-url must name an Ubuntu cloud image ending in .img", code: 2) }
            guard build.range(of: "^[0-9]{8}(\\.[0-9]+)?\\z", options: .regularExpression) != nil else { throw UTMError("--build must be Canonical's serial, like 20261212 or 20261212.1", code: 2) }
            guard Names.sha256(d) else { throw UTMError("an Ubuntu image is pinned by --sha256, 64 hexadecimal digits", code: 2) }
        default:
            guard url.hasSuffix(".qcow2") else { throw UTMError("--source-url must name a Debian cloud image ending in .qcow2", code: 2) }
            guard build.range(of: "^[0-9]{8}-[0-9]+\\z", options: .regularExpression) != nil else { throw UTMError("--build must be Debian's full build identifier with its suffix, like 20261217-2695", code: 2) }
            guard Names.sha512(d) else { throw UTMError("a Debian image is pinned by --sha512, 128 hexadecimal digits", code: 2) }
            // Debian's generic image names its build nowhere inside; its address does.
            guard fileNameOf(url) == "debian-\(release)-generic-arm64-\(build).qcow2" else { throw UTMError("--source-url must name the official generic ARM64 image of that build: debian-\(release)-generic-arm64-\(build).qcow2", code: 2) }
        }
        self.os = os; self.release = release; self.url = url; self.build = build; self.digest = d
    }
    public var fileName: String { fileNameOf(url) }
    /// Where the image is kept in the cache. Canonical publishes every serial under the same file name.
    public var cacheName: String { os != .debian ? "\(String(fileName.dropLast(4)))-\(build).img" : fileName }
    /// The publisher's own list of digests, next to the image.
    public var publisherList: String { "\(url[..<(url.lastIndex(of: "/") ?? url.endIndex)])/\(os == .debian ? "SHA512SUMS" : "SHA256SUMS")" }
    public func digest(of file: URL) throws -> String { os == .debian ? try Digest.sha512(file) : try Digest.sha256(file) }
    /// The digest the publisher's list holds for this image, or nil.
    public func listed(in sums: String) -> String? {
        for line in sums.split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            if f.count == 2, f[1] == fileName || f[1] == "*\(fileName)" { return f[0].lowercased() }
        }
        return nil
    }
    /// The date the archive's entries carry: the day of the publisher's build, so that the archive depends on
    /// the bundle's bytes and its source alone.
    public var entryTime: String { "\(build.prefix(8))0000" }

    /// What the provisioned guest must say about itself, beyond what both distributions share. Returns notes
    /// for the build log; throws when the guest is not the pinned image or lacks what its distribution requires.
    public func checkGuest(_ facts: [String: String]) throws -> [String] {
        var notes: [String] = []
        guard facts["os_id"] == os.rawValue, facts["os_version"] == release else {
            throw UTMError("the booted image is \(facts["os"] ?? "unknown"), not \(os.rawValue) \(release)")
        }
        let serial = facts["cloud_image_serial"] ?? ""
        switch os {
        case .ubuntu:
            guard serial == build else { throw UTMError("the booted image reports serial '\(serial)', not --build \(build)") }
        default:
            if serial.isEmpty { notes.append("the booted image names no build of its own; its identity rests on the verified SHA-512 and the address") }
            else { guard serial == build else { throw UTMError("the booted image reports build '\(serial)', not --build \(build)") } }
            // The kernel of a Debian base comes from trixie-backports, and the guest must be running it.
            guard let archive = facts["kernel_archive"], archive.split(separator: "/").first.map(String.init) == LinuxSource.backports[release] else {
                throw UTMError("the Debian guest runs kernel \(facts["kernel"] ?? "?") from \(facts["kernel_archive"] ?? "an unknown archive"), not one from trixie-backports; the build document must install it")
            }
            notes.append("kernel from \(facts["kernel_archive"] ?? ""): package \(facts["kernel_package"] ?? "") \(facts["kernel_package_version"] ?? "")")
        }
        guard let running = facts["kernel"], !running.isEmpty, running == facts["kernel_newest_installed"] else {
            throw UTMError("after its restart the guest runs kernel \(facts["kernel"] ?? "?"), not the newest installed one, \(facts["kernel_newest_installed"] ?? "?")")
        }
        return notes
    }
}
private func fileNameOf(_ url: String) -> String { URL(string: url)?.lastPathComponent ?? "" }
