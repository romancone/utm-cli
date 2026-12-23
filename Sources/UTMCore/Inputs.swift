import Foundation

/// The one declarative input of a macOS build: what the build adds to macOS, each pinned.
/// It holds exactly these values; anything else in the document is an error.
public struct BuildInputs: Codable, Equatable {
    public struct Tool: Codable, Equatable {
        public let version: String, url: String, sha256: String, archive_binary: String
    }
    public struct Tools: Codable, Equatable { public let mise: Tool, uv: Tool }
    public struct Shim: Codable, Equatable { public let repository: String, commit: String, path: String }
    public let tools: Tools
    public let metal_shim: Shim

    public static func load(_ url: URL) throws -> (inputs: BuildInputs, sha256: String) {
        let hint = "the inputs document must hold exactly tools.mise, tools.uv (version, url, sha256, archive_binary) and metal_shim (repository, commit, path)"
        guard let data = try? Data(contentsOf: url) else { throw UTMError("cannot read the inputs document \(url.path)", code: 2) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw UTMError("\(url.lastPathComponent) is not a JSON object; \(hint)", code: 2) }
        func keys(_ any: Any?, _ expected: [String], _ what: String) throws {
            guard let d = any as? [String: Any], Set(d.keys) == Set(expected) else { throw UTMError("\(what) has other keys than \(expected.joined(separator: ", ")); \(hint)", code: 2) }
        }
        try keys(object, ["tools", "metal_shim"], "the document")
        try keys(object["tools"], ["mise", "uv"], "tools")
        for t in ["mise", "uv"] { try keys((object["tools"] as? [String: Any])?[t], ["version", "url", "sha256", "archive_binary"], "tools.\(t)") }
        try keys(object["metal_shim"], ["repository", "commit", "path"], "metal_shim")
        guard let inputs = try? JSONDecoder().decode(BuildInputs.self, from: data) else { throw UTMError("a value in \(url.lastPathComponent) is not text; \(hint)", code: 2) }
        try inputs.validate()
        return (inputs, Digest.sha256(data))
    }
    public func validate() throws {
        for (name, t) in [("mise", tools.mise), ("uv", tools.uv)] {
            guard t.url.hasPrefix("https://") else { throw UTMError("tools.\(name).url must be an https:// address", code: 2) }
            guard Names.sha256(t.sha256) else { throw UTMError("tools.\(name).sha256 must be 64 lower-case hexadecimal digits", code: 2) }
            guard t.version.range(of: "^[A-Za-z0-9._-]+$", options: .regularExpression) != nil else { throw UTMError("tools.\(name).version has unexpected characters", code: 2) }
            guard Names.relativePath(t.archive_binary) else { throw UTMError("tools.\(name).archive_binary must be a path inside the archive", code: 2) }
        }
        guard metal_shim.repository.hasPrefix("https://") else { throw UTMError("metal_shim.repository must be an https:// address", code: 2) }
        guard Names.commit(metal_shim.commit) else { throw UTMError("metal_shim.commit must be a full commit (40 hexadecimal digits), not a branch or tag", code: 2) }
        guard Names.relativePath(metal_shim.path) else { throw UTMError("metal_shim.path must be a path inside the repository", code: 2) }
    }
}

/// Apple's restore image, as named on the command line.
public struct RestoreSource: Equatable {
    public let url: String, build: String, sha256: String
    public init(url: String, build: String, sha256: String) throws {
        guard url.hasPrefix("https://") || url.hasPrefix("file:///") else { throw UTMError("--restore-url must be an https:// address (or file:/// for a local mirror)", code: 2) }
        guard url.hasSuffix(".ipsw") else { throw UTMError("--restore-url must name a restore image ending in .ipsw", code: 2) }
        guard build.range(of: "^[0-9]{2}[A-Z][0-9]{1,4}[a-z]?$", options: .regularExpression) != nil else { throw UTMError("--build must look like 26C62", code: 2) }
        let sha = sha256.lowercased()
        guard Names.sha256(sha) else { throw UTMError("--sha256 must be 64 hexadecimal digits", code: 2) }
        self.url = url; self.build = build; self.sha256 = sha
    }
    public var fileName: String { URL(string: url)?.lastPathComponent ?? "restore.ipsw" }
}

/// Apple's own list of current restore images. It names, per Mac model, the build, the address and the SHA-1.
public enum AppleRestoreCatalog {
    public static let address = "https://mesu.apple.com/assets/macos/com_apple_macOSIPSW/com_apple_macOSIPSW.xml"
    public static let virtualMac = "VirtualMac2,1"   // the model of a macOS guest on Apple Silicon

    /// The SHA-1 Apple lists for this address, if the catalog lists the build at this address for virtual Macs.
    /// The virtual Mac entry carries no SHA-1 of its own; other models list the same address with one.
    public static func listedSHA1(catalog: Data, build: String, url: String) -> String? {
        guard let root = try? PropertyListSerialization.propertyList(from: catalog, format: nil) else { return nil }
        var listedForVirtualMac = false
        var sha1: Set<String> = []
        func walk(_ any: Any, underVirtualMac: Bool) {
            if let d = any as? [String: Any] {
                if (d["FirmwareURL"] as? String) == url {
                    if underVirtualMac, (d["BuildVersion"] as? String) == build { listedForVirtualMac = true }
                    if let s = d["FirmwareSHA1"] as? String { sha1.insert(s.lowercased()) }
                }
                for (k, v) in d { walk(v, underVirtualMac: underVirtualMac || k == virtualMac) }
            } else if let a = any as? [Any] { for v in a { walk(v, underVirtualMac: underVirtualMac) } }
        }
        walk(root, underVirtualMac: false)
        return listedForVirtualMac && sha1.count == 1 ? sha1.first : nil
    }
}
