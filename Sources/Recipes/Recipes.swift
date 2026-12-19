import Foundation
import CryptoKit
import CLICore

/// One version of a recipe as the catalog lists it.
public struct RecipeVersion: Equatable {
    public let id: String, guest: String, compute: String, version: String, status: String, path: String, artifact: String
    public let withdrawnReason: String?
    public var ref: String { "\(id)/\(guest)/\(version)" }
}

/// A recipe source tree (the standalone utm-recipes catalog). Only catalog.json is read here; nothing is executed.
public struct Catalog {
    public let root: URL
    public let versions: [RecipeVersion]
    public let recommended: [String: String]      // "id/guest" -> version
    public let latest: [String: String]

    public init(root: URL) throws {
        self.root = root
        let url = root.appendingPathComponent("catalog.json")
        guard let d = try? Data(contentsOf: url), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], (j["schema_version"] as? Int) == 1 else {
            throw CLIError("no usable catalog.json in \(root.path). Give the recipe source tree with --catalog or UTM_RECIPES")
        }
        var vs: [RecipeVersion] = [], rec: [String: String] = [:], lat: [String: String] = [:]
        for r in j["recipes"] as? [[String: Any]] ?? [] {
            guard let id = r["id"] as? String else { continue }
            for g in r["guests"] as? [[String: Any]] ?? [] {
                guard let guest = g["guest"] as? String else { continue }
                if let x = g["recommended"] as? String { rec["\(id)/\(guest)"] = x }
                if let x = g["latest"] as? String { lat["\(id)/\(guest)"] = x }
                for v in g["versions"] as? [[String: Any]] ?? [] {
                    guard let version = v["version"] as? String, let status = v["status"] as? String, let path = v["path"] as? String, let artifact = v["artifact"] as? String else { continue }
                    vs.append(RecipeVersion(id: id, guest: guest, compute: g["compute"] as? String ?? "", version: version, status: status, path: path, artifact: artifact, withdrawnReason: v["withdrawn_reason"] as? String))
                }
            }
        }
        versions = vs; recommended = rec; latest = lat
    }

    public enum Resolution: Equatable { case ok(RecipeVersion), needGuest([String]), unknown(String), withdrawn(RecipeVersion), unverified(RecipeVersion) }

    /// A withdrawn version is never returned as usable. An unverified one only when the caller asks for it by name
    /// and passes `allowUnverified` (an owner building a candidate to test it).
    public func resolve(id: String, guest: String?, version: String?, channel: String = "recommended", allowUnverified: Bool = false) -> Resolution {
        let mine = versions.filter { $0.id == id }
        guard !mine.isEmpty else { return .unknown("no recipe named \(id)") }
        let guests = Array(Set(mine.map(\.guest))).sorted()
        guard let guest else { return guests.count == 1 ? resolve(id: id, guest: guests[0], version: version, channel: channel, allowUnverified: allowUnverified) : .needGuest(guests) }
        guard guests.contains(guest) else { return .unknown("recipe \(id) has no guest \(guest); it has: \(guests.joined(separator: ", "))") }
        let wanted = version ?? (channel == "latest" ? latest["\(id)/\(guest)"] : recommended["\(id)/\(guest)"])
        guard let wanted, let v = mine.first(where: { $0.guest == guest && $0.version == wanted }) else { return .unknown("recipe \(id) for \(guest) has no version \(version ?? channel)") }
        switch v.status {
        case "withdrawn": return .withdrawn(v)
        case "unverified": return (allowUnverified && version != nil) ? .ok(v) : .unverified(v)
        default: return .ok(v)
        }
    }
}

/// The identity of a package: SHA-256 over one line "<sha256>  <relative path>" per file, sorted by path.
/// It is the same digest the recipe tree's tools/manifest.sh prints, so a package can be checked with either.
public enum PackageDigest {
    static let ignored: Set<String> = [".DS_Store", "screenshot.png"]
    public static func files(in package: URL) -> [String] {
        guard let e = FileManager.default.enumerator(at: package, includingPropertiesForKeys: [.isRegularFileKey]) else { return [] }
        let base = package.resolvingSymlinksInPath().path
        var out: [String] = []
        for case let u as URL in e {
            guard (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true, !ignored.contains(u.lastPathComponent) else { continue }
            out.append(String(u.resolvingSymlinksInPath().path.dropFirst(base.count + 1)))
        }
        return out.sorted()
    }
    public static func sha256(of file: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: file); defer { try? h.close() }
        var hasher = SHA256()
        // Each block is released before the next is read. Without the pool the blocks of a whole disk image pile up
        // until the function returns: tens of gigabytes for a macOS image.
        var more = true
        while more { autoreleasepool { let d = h.readData(ofLength: 8 << 20); if d.isEmpty { more = false } else { hasher.update(data: d) } } }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
    public static func sha256(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
    public static func manifest(of package: URL) throws -> String {
        try files(in: package).map { "\(try sha256(of: package.appendingPathComponent($0)))  \($0)" }.joined(separator: "\n") + "\n"
    }
    public static func digest(of package: URL) throws -> String { sha256(try manifest(of: package)) }
}

/// The build record a recipe writes beside its package: <name>.recipe.json.
public struct BuildRecord {
    public let recipe: String, built: String, digest: String, raw: [String: Any]
    public static func url(for package: URL) -> URL { package.deletingPathExtension().appendingPathExtension("recipe.json") }
    public init?(for package: URL) {
        guard let d = try? Data(contentsOf: BuildRecord.url(for: package)), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let recipe = j["recipe"] as? String, let digest = (j["package_digest"] as? [String: Any])?["sha256"] as? String else { return nil }
        self.recipe = recipe; self.built = j["built"] as? String ?? ""; self.digest = digest; self.raw = j
    }
}

/// A package the owner registered: where it is and what it must hash to. The package itself is never started,
/// changed or removed by utm-cli; instances are copies.
public struct Image: Codable, Equatable {
    public var name: String, package: String, recipe: String, guest: String, digest: String, registered: String
}

public struct ImageRegistry {
    public let home: Home
    public init(_ home: Home) { self.home = home }
    public func all() -> [Image] { Store.read([Image].self, home.images) ?? [] }
    public func find(_ name: String) -> Image? { all().first { $0.name == name || $0.digest.hasPrefix(name) && name.count >= 12 } }

    public struct Verification { public let ok: Bool; public let digest: String; public let detail: String }
    /// Recomputes the digest and compares it with the build record (and with what was registered, if given).
    public static func verify(package: URL, expectDigest: String? = nil) -> Verification {
        guard FileManager.default.fileExists(atPath: package.appendingPathComponent("config.plist").path) else { return .init(ok: false, digest: "", detail: "not a UTM package: \(package.path)") }
        guard let rec = BuildRecord(for: package) else { return .init(ok: false, digest: "", detail: "no build record beside the package (\(BuildRecord.url(for: package).lastPathComponent))") }
        guard let d = try? PackageDigest.digest(of: package) else { return .init(ok: false, digest: "", detail: "the package cannot be read") }
        if d != rec.digest { return .init(ok: false, digest: d, detail: "digest \(d) does not match the build record \(rec.digest)") }
        if let e = expectDigest, e != d { return .init(ok: false, digest: d, detail: "digest \(d) does not match the registered digest \(e)") }
        return .init(ok: true, digest: d, detail: "digest matches the build record")
    }

    public static func guest(ofRecipe recipe: String) -> String { let p = recipe.split(separator: "/"); return p.count == 3 ? String(p[1]) : "" }

    public func register(package: URL, catalog: Catalog?, allowUnverified: Bool) throws -> Image {
        let v = ImageRegistry.verify(package: package)
        guard v.ok, let rec = BuildRecord(for: package) else { throw CLIError("refused: \(v.detail)") }
        if let catalog {
            let p = rec.recipe.split(separator: "/").map(String.init)
            guard p.count == 3 else { throw CLIError("refused: the build record names no recipe version") }
            switch catalog.resolve(id: p[0], guest: p[1], version: p[2], allowUnverified: allowUnverified) {
            case .ok: break
            case .withdrawn(let w): throw CLIError("refused: \(w.ref) is withdrawn: \(w.withdrawnReason ?? "no reason given")")
            case .unverified(let u): throw CLIError("refused: \(u.ref) is an unverified candidate. Pass --allow-unverified to register it for testing")
            default: throw CLIError("refused: the catalog does not list \(rec.recipe)")
            }
        }
        let name = package.deletingPathExtension().lastPathComponent
        let image = Image(name: name, package: package.resolvingSymlinksInPath().path, recipe: rec.recipe, guest: ImageRegistry.guest(ofRecipe: rec.recipe), digest: v.digest, registered: Clock.iso())
        var list = all().filter { $0.name != name }; list.append(image)
        try Store.write(list.sorted { $0.name < $1.name }, home.images)
        return image
    }
    public func forget(_ name: String) throws { try Store.write(all().filter { $0.name != name }, home.images) }
}
