import Foundation
import TOMLDecoder

/// The one declarative input of a macOS build, read from build.toml: what the builder adds to macOS, each pinned.
///   [tools.mise], [tools.uv]   version, url, sha256, archive_binary
///   [metal_shim]               repository, commit, path
///   [workspace]                jupyterlab, python: the versions of the shared workspace and its own Python
/// It holds exactly these values; anything else in the document is an error. Which macOS is installed is not in
/// it: Apple's restore image, its build and its SHA-256 are given to the build separately, by the caller.
public enum BuildConfig {
    public static let hint = "this version builds a macOS base from a build.toml that holds exactly [tools.mise], [tools.uv] (version, url, sha256, archive_binary), [metal_shim] (repository, commit, path) and [workspace] (jupyterlab, python); a document with other requirements needs the version of utm-cli it was written for"

    public static func load(_ url: URL) throws -> (pins: BuilderPins, sha256: String) {
        guard let data = try? Data(contentsOf: url) else { throw UTMError("cannot read the build configuration \(url.path)", code: 2) }
        do {
            let pins = try TOMLDecoder(isLenient: false).decode(BuilderPins.self, from: data)
            try pins.validate()
            return (pins, Digest.sha256(data))
        } catch let e as UTMError { throw UTMError("\(url.lastPathComponent): \(e.message); \(hint)", code: 2)
        } catch { throw UTMError("\(url.lastPathComponent) is not a valid build configuration: \(error); \(hint)", code: 2) }
    }
}

/// Decoding that refuses a table with a key it does not know, or without one it needs.
enum Strict {
    struct AnyKey: CodingKey { var stringValue: String; var intValue: Int? { nil }; init?(stringValue: String) { self.stringValue = stringValue }; init?(intValue: Int) { nil } }
    static func container<K: CodingKey & CaseIterable>(_ decoder: Decoder, _ keys: K.Type, _ what: String) throws -> KeyedDecodingContainer<K> {
        let expected = Set(K.allCases.map(\.stringValue))
        let found = Set(try decoder.container(keyedBy: AnyKey.self).allKeys.map(\.stringValue))
        guard found == expected else { throw UTMError("\(what) has other keys than \(expected.sorted().joined(separator: ", "))", code: 2) }
        return try decoder.container(keyedBy: K.self)
    }
}

/// What the builder adds to macOS, each pinned.
public struct BuilderPins: Codable, Equatable {
    public struct Tool: Codable, Equatable {
        public let version: String, url: String, sha256: String, archive_binary: String
        enum CodingKeys: String, CodingKey, CaseIterable { case version, url, sha256, archive_binary }
        public init(from decoder: Decoder) throws {
            let c = try Strict.container(decoder, CodingKeys.self, "a tool")
            version = try c.decode(String.self, forKey: .version); url = try c.decode(String.self, forKey: .url)
            sha256 = try c.decode(String.self, forKey: .sha256); archive_binary = try c.decode(String.self, forKey: .archive_binary)
        }
        public init(version: String, url: String, sha256: String, archive_binary: String) { self.version = version; self.url = url; self.sha256 = sha256; self.archive_binary = archive_binary }
    }
    public struct Tools: Codable, Equatable {
        public let mise: Tool, uv: Tool
        enum CodingKeys: String, CodingKey, CaseIterable { case mise, uv }
        public init(from decoder: Decoder) throws {
            let c = try Strict.container(decoder, CodingKeys.self, "tools")
            mise = try c.decode(Tool.self, forKey: .mise); uv = try c.decode(Tool.self, forKey: .uv)
        }
        public init(mise: Tool, uv: Tool) { self.mise = mise; self.uv = uv }
    }
    public struct Shim: Codable, Equatable {
        public let repository: String, commit: String, path: String
        enum CodingKeys: String, CodingKey, CaseIterable { case repository, commit, path }
        public init(from decoder: Decoder) throws {
            let c = try Strict.container(decoder, CodingKeys.self, "metal_shim")
            repository = try c.decode(String.self, forKey: .repository); commit = try c.decode(String.self, forKey: .commit); path = try c.decode(String.self, forKey: .path)
        }
        public init(repository: String, commit: String, path: String) { self.repository = repository; self.commit = commit; self.path = path }
    }
    /// The shared workspace: JupyterLab and the Python it runs on, in an environment of their own.
    public struct Workspace: Codable, Equatable {
        public let jupyterlab: String, python: String
        enum CodingKeys: String, CodingKey, CaseIterable { case jupyterlab, python }
        public init(from decoder: Decoder) throws {
            let c = try Strict.container(decoder, CodingKeys.self, "workspace")
            jupyterlab = try c.decode(String.self, forKey: .jupyterlab); python = try c.decode(String.self, forKey: .python)
        }
        public init(jupyterlab: String, python: String) { self.jupyterlab = jupyterlab; self.python = python }
    }
    public let tools: Tools
    public let metal_shim: Shim
    public let workspace: Workspace
    enum CodingKeys: String, CodingKey, CaseIterable { case tools, metal_shim, workspace }
    public init(from decoder: Decoder) throws {
        let c = try Strict.container(decoder, CodingKeys.self, "the document")
        tools = try c.decode(Tools.self, forKey: .tools); metal_shim = try c.decode(Shim.self, forKey: .metal_shim); workspace = try c.decode(Workspace.self, forKey: .workspace)
    }
    public init(tools: Tools, metal_shim: Shim, workspace: Workspace) { self.tools = tools; self.metal_shim = metal_shim; self.workspace = workspace }

    public func validate() throws {
        for (name, t) in [("mise", tools.mise), ("uv", tools.uv)] {
            guard t.url.hasPrefix("https://") else { throw UTMError("builder.tools.\(name).url must be an https:// address", code: 2) }
            guard Names.sha256(t.sha256) else { throw UTMError("builder.tools.\(name).sha256 must be 64 lower-case hexadecimal digits", code: 2) }
            guard t.version.range(of: "^[A-Za-z0-9._-]+\\z", options: .regularExpression) != nil else { throw UTMError("builder.tools.\(name).version has unexpected characters", code: 2) }
            guard Names.relativePath(t.archive_binary) else { throw UTMError("builder.tools.\(name).archive_binary must be a path inside the archive", code: 2) }
        }
        for (name, v) in [("jupyterlab", workspace.jupyterlab), ("python", workspace.python)] {
            guard v.range(of: "^[0-9]+\\.[0-9]+\\.[0-9]+\\z", options: .regularExpression) != nil else { throw UTMError("workspace.\(name) must be an exact version, like 4.7.0", code: 2) }
        }
        guard metal_shim.repository.hasPrefix("https://") else { throw UTMError("metal_shim.repository must be an https:// address", code: 2) }
        guard Names.commit(metal_shim.commit) else { throw UTMError("metal_shim.commit must be a full commit (40 hexadecimal digits), not a branch or tag", code: 2) }
        guard Names.relativePath(metal_shim.path) else { throw UTMError("metal_shim.path must be a path inside the repository", code: 2) }
    }
}

/// Apple's restore image, as named on the command line: its address, its build and its SHA-256.
public struct RestoreSource: Equatable {
    public let url: String, build: String, sha256: String
    public init(url: String, build: String, sha256: String) throws {
        guard url.hasPrefix("https://") || url.hasPrefix("file:///") else { throw UTMError("--source-url must be an https:// address (or file:/// for a local mirror)", code: 2) }
        guard url.hasSuffix(".ipsw") else { throw UTMError("--source-url must name a restore image ending in .ipsw", code: 2) }
        guard build.range(of: "^[0-9]{2}[A-Z][0-9]{1,4}[a-z]?\\z", options: .regularExpression) != nil else { throw UTMError("--build must look like 26C62", code: 2) }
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
