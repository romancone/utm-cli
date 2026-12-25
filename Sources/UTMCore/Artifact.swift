import Foundation

/// The exact base an instance is made from, as the caller pins it. Every value that is set is compared; a value
/// that is not set is not known to the caller and is reported as not compared, never assumed.
public struct BasePin: Codable, Equatable {
    public let os: GuestKind
    public let release: String        // 26.04, 27
    public let arch: String           // arm64
    public let revision: String       // r1
    // A downloadable Ubuntu archive.
    public var archiveSHA256: String?
    public var sourceSHA256: String?      // the Canonical image the base was built from
    public var cloudInitSHA256: String?   // the build-time cloud-init document
    // A macOS base prepared on this Mac.
    public var restoreBuild: String?
    public var restoreSHA256: String?
    public var builderCommit: String?
    public var buildConfigSHA256: String?

    public init(os: GuestKind, release: String, arch: String = "arm64", revision: String) {
        self.os = os; self.release = release; self.arch = arch; self.revision = revision
    }
    /// ubuntu-26.04-arm64-r1
    public var id: String { "\(os.rawValue)-\(release)-\(arch)-\(revision)" }
    /// The directory name of the base family: ubuntu-26.04-arm64
    public var family: String { "\(os.rawValue)-\(release)-\(arch)" }
    public init(id: String) throws {
        let f = id.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        guard f.count == 4, let os = GuestKind(rawValue: f[0]), f[1].range(of: "^[0-9]+(\\.[0-9]+)?\\z", options: .regularExpression) != nil, Names.revision(f[3]) else {
            throw UTMError(.invalidInput, "a base is named <os>-<release>-<arch>-<revision>, for example ubuntu-26.04-arm64-r1: \(id)", code: 2)
        }
        self.init(os: os, release: f[1], arch: f[2], revision: f[3])
    }
}

/// The public manifest of a released Ubuntu archive: exactly these ten values, all strings.
public struct ReleaseManifest: Codable, Equatable {
    public struct Recipe: Codable, Equatable {
        public let commit, source_sha256, cloud_init_sha256: String
        enum CodingKeys: String, CodingKey, CaseIterable { case commit, source_sha256, cloud_init_sha256 }
        public init(from decoder: Decoder) throws {
            let c = try Strict.container(decoder, CodingKeys.self, "recipe")
            commit = try c.decode(String.self, forKey: .commit); source_sha256 = try c.decode(String.self, forKey: .source_sha256)
            cloud_init_sha256 = try c.decode(String.self, forKey: .cloud_init_sha256)
        }
    }
    public struct Builder: Codable, Equatable {
        public let commit: String
        enum CodingKeys: String, CodingKey, CaseIterable { case commit }
        public init(from decoder: Decoder) throws { commit = try Strict.container(decoder, CodingKeys.self, "builder").decode(String.self, forKey: .commit) }
    }
    public let os, release, arch, revision, built_utc, sha256: String
    public let recipe: Recipe
    public let builder: Builder
    enum CodingKeys: String, CodingKey, CaseIterable { case os, release, arch, revision, built_utc, sha256, recipe, builder }
    public init(from decoder: Decoder) throws {
        let c = try Strict.container(decoder, CodingKeys.self, "the manifest")
        os = try c.decode(String.self, forKey: .os); release = try c.decode(String.self, forKey: .release); arch = try c.decode(String.self, forKey: .arch)
        revision = try c.decode(String.self, forKey: .revision); built_utc = try c.decode(String.self, forKey: .built_utc); sha256 = try c.decode(String.self, forKey: .sha256)
        recipe = try c.decode(Recipe.self, forKey: .recipe); builder = try c.decode(Builder.self, forKey: .builder)
    }
    public var tag: String { "\(os)-\(release)-\(arch)-\(revision)" }
    public static func load(_ url: URL) throws -> (manifest: ReleaseManifest, sha256: String) {
        guard let data = try? Data(contentsOf: url) else { throw UTMError(.missingData, "no manifest at \(url.path)") }
        do {
            let m = try JSONDecoder().decode(ReleaseManifest.self, from: data)
            guard Names.sha256(m.sha256), Names.sha256(m.recipe.source_sha256), Names.sha256(m.recipe.cloud_init_sha256), Names.commit(m.recipe.commit), Names.commit(m.builder.commit) else {
                throw UTMError("its digests and commits do not have the required form")
            }
            return (m, Digest.sha256(data))
        } catch let e as UTMError { throw UTMError(.invalidInput, "\(url.lastPathComponent) is not a release manifest: \(e.message)")
        } catch { throw UTMError(.invalidInput, "\(url.lastPathComponent) is not a release manifest: \(error)") }
    }
}

/// A base that was compared with its manifest and its pins. Everything after this works from the record, and the
/// bundle it names is only ever read.
public struct VerifiedBase: Codable, Equatable {
    public enum Origin: String, Codable { case downloadedArchive = "downloaded-archive", localBuild = "local-build" }
    public let pin: BasePin
    public let origin: Origin
    public let bundle: String             // the read-only bundle instances are cloned from
    public let treeSHA256: String         // digest of that bundle's files
    public let archiveSHA256: String?     // the archive it was extracted from, for a downloaded base
    public let manifestSHA256: String
    public let builderCommit: String?
    public let recipeCommit: String?
    public let compared: [String]         // which pins were compared and found equal
    public let notCompared: [String]      // pins the caller did not supply
    public var guest: GuestKind { pin.os }
    public var bundleURL: URL { URL(fileURLWithPath: bundle) }
    /// The record a downloaded base keeps next to its bundle.
    public static func recordURL(forBundle bundle: URL) -> URL { bundle.deletingPathExtension().appendingPathExtension("verified.json") }
}

/// Compares local files with manifests and pins. It reads files that are already there: it downloads nothing,
/// asks no service and needs no credentials.
public struct ArtifactVerifier {
    let runner: CommandRunner
    /// The architecture of this Mac, as the bundle configuration spells it. Replaced in tests.
    public var hostArchitecture: String = {
        #if arch(arm64)
        return "aarch64"
        #else
        return "x86_64"
        #endif
    }()
    public init(runner: CommandRunner) { self.runner = runner }

    func equal(_ what: String, _ pinned: String?, _ found: String, _ compared: inout [String], _ missing: inout [String]) throws {
        guard let pinned else { missing.append(what); return }
        guard pinned.lowercased() == found.lowercased() else { throw UTMError(.digestMismatch, "\(what) is \(found), not the pinned \(pinned)") }
        compared.append(what)
    }
    func compatible(_ pin: BasePin, config: BundleConfig, bundle: URL) throws {
        guard pin.arch == "arm64" else { throw UTMError(.incompatible, "\(pin.id): only arm64 bases run on Apple Silicon") }
        guard config.architecture == "aarch64" else { throw UTMError(.incompatible, "\(bundle.lastPathComponent) is built for \(config.architecture), not aarch64") }
        guard config.architecture == hostArchitecture else { throw UTMError(.incompatible, "\(bundle.lastPathComponent) is built for \(config.architecture); this Mac is \(hostArchitecture)") }
        guard config.backend == pin.os.bundleBackend else { throw UTMError(.incompatible, "\(bundle.lastPathComponent) is not a \(pin.os.rawValue) base (its backend is \(config.backend))") }
    }

    // MARK: A downloadable Ubuntu archive

    public struct ArchiveCheck: Equatable {
        public let manifest: ReleaseManifest
        public let manifestSHA256: String
        public let archiveSHA256: String
        public let compared: [String], notCompared: [String]
    }
    /// Everything that can be said about an archive before one byte of it is extracted: its manifest, its
    /// digest, its pins and its entries.
    public func verifyArchive(_ zip: URL, manifest manifestFile: URL, pin: BasePin) throws -> ArchiveCheck {
        guard pin.os == .ubuntu else { throw UTMError(.incompatible, "\(pin.id) is not offered as a download; a macOS base is built on this Mac") }
        let (m, manifestDigest) = try ReleaseManifest.load(manifestFile)
        guard m.tag == pin.id else { throw UTMError(.incompatible, "the manifest is of \(m.tag), not \(pin.id)") }
        guard zip.lastPathComponent == "\(pin.id)-utm.zip" else { throw UTMError(.invalidInput, "the archive of \(pin.id) is named \(pin.id)-utm.zip, not \(zip.lastPathComponent)") }
        guard Files.exists(zip) else { throw UTMError(.missingData, "no archive at \(zip.path)") }
        let digest = try Digest.sha256(zip)
        guard digest == m.sha256 else { throw UTMError(.digestMismatch, "the archive's SHA-256 is \(digest), not the manifest's \(m.sha256); nothing was extracted") }
        var compared = ["archive SHA-256 with the manifest"], missing: [String] = []
        try equal("archive SHA-256", pin.archiveSHA256, digest, &compared, &missing)
        try equal("source image SHA-256", pin.sourceSHA256, m.recipe.source_sha256, &compared, &missing)
        try equal("build cloud-init SHA-256", pin.cloudInitSHA256, m.recipe.cloud_init_sha256, &compared, &missing)
        try checkEntries(zip, bundle: "\(pin.id).utm")
        compared.append("archive entries")
        return ArchiveCheck(manifest: m, manifestSHA256: manifestDigest, archiveSHA256: digest, compared: compared, notCompared: missing)
    }

    /// One explicit top-level `<tag>.utm/` with `config.plist`, `Data/`, one disk and at most the firmware
    /// variables; regular writable files only; a configuration with one drive, no forward and no host path.
    func checkEntries(_ zip: URL, bundle: String) throws {
        func reject(_ why: String) -> UTMError { UTMError(.invalidInput, "the archive is rejected: \(why); nothing was extracted") }
        let listing = runner.run("/usr/bin/zipinfo", ["-l", zip.path], timeout: 120)
        guard listing.ok else { throw reject("it is not a readable ZIP archive") }
        var entries: [(mode: String, name: String)] = []
        for line in listing.stdout.split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let mode = f.first, mode.range(of: "^[-dlbcps?][-rwxsStTl?]{9}\\z", options: .regularExpression) != nil else { continue }
            guard f.count == 10 else { throw reject("an entry name has spaces or the listing is not understood") }
            guard f[2] == "unx" else { throw reject("\(f[9]) carries no Unix mode") }
            entries.append((mode, f[9]))
        }
        let names = entries.map(\.name)
        guard !names.isEmpty else { throw reject("it has no entries") }
        guard Set(names).count == names.count else { throw reject("it has duplicate entries") }
        for (mode, name) in entries {
            guard !mode.hasPrefix("l") else { throw reject("\(name) is a symbolic link") }
            guard !name.hasPrefix("/"), !name.contains("\\"), !name.split(separator: "/").contains(".."), !name.contains("__MACOSX"),
                  !name.hasSuffix(".DS_Store"), !name.split(separator: "/").contains(where: { $0.hasPrefix("._") }) else { throw reject("\(name) is an unsafe or extra path") }
            guard name == "\(bundle)/" || name.hasPrefix("\(bundle)/") else { throw reject("\(name) is outside \(bundle)/") }
            if name.hasSuffix("/") { guard mode.hasPrefix("d") else { throw reject("\(name) is not a directory") } }
            else {
                guard mode.hasPrefix("-") else { throw reject("\(name) is not a regular file") }
                guard Array(mode)[2] == "w" else { throw reject("\(name) is read-only; UTM keeps that mode and the machine could not write it") }
            }
        }
        guard names.first(where: { $0.hasSuffix(".utm/") }) == "\(bundle)/", names.filter({ $0.hasSuffix(".utm/") }).count == 1 else { throw reject("it does not hold exactly one explicit \(bundle)/") }
        let disks = names.filter { $0.hasPrefix("\(bundle)/Data/") && $0.hasSuffix(".qcow2") && $0.split(separator: "/").count == 3 }
        guard disks.count == 1 else { throw reject("it holds \(disks.count) disks in Data/, not one") }
        for needed in ["\(bundle)/config.plist", "\(bundle)/Data/"] where !names.contains(needed) { throw reject("it has no \(needed)") }
        let allowed: Set<String> = ["\(bundle)/", "\(bundle)/config.plist", "\(bundle)/Data/", "\(bundle)/Data/efi_vars.fd", disks[0]]
        if let extra = names.first(where: { !allowed.contains($0) }) { throw reject("\(extra) is not part of a base (a screenshot, seed medium or saved state)") }
        // The configuration, read out of the archive without extracting anything else.
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("utm-cli-archive-\(UUID().uuidString).utm")
        defer { try? FileManager.default.removeItem(at: scratch) }
        guard (try? Files.makeDirectory(scratch)) != nil else { throw reject("its config.plist cannot be read") }
        let extracted = runner.run("/usr/bin/unzip", ["-q", "-j", zip.path, "\(bundle)/config.plist", "-d", scratch.path], timeout: 60)
        guard extracted.ok, let config = try? BundleConfig(bundle: scratch) else { throw reject("its config.plist cannot be read") }
        guard config.backend == "QEMU", config.architecture == "aarch64" else { throw reject("its configuration is \(config.backend) for \(config.architecture), not QEMU for aarch64") }
        guard config.drives.count == 1, "\(bundle)/Data/\(config.drives[0].image)" == disks[0] else { throw reject("its configuration does not name exactly the archived disk") }
        guard config.forwards.isEmpty else { throw reject("its configuration forwards a port") }
        let xml = (try? PropertyListSerialization.data(fromPropertyList: config.plist, format: .xml, options: 0)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        for host in ["/Users/", "/private/", "/Volumes/", "/var/folders/", "file://"] where xml.contains(host) { throw reject("its configuration names a path of another Mac") }
    }

    /// Extracts a checked archive into a new folder and seals what came out: one read-only bundle and, next to
    /// it, the record of this verification. The archive stays as it is.
    public func extract(_ zip: URL, checked: ArchiveCheck, pin: BasePin, into folder: URL) throws -> VerifiedBase {
        let bundle = folder.appendingPathComponent("\(pin.id).utm")
        guard !Files.exists(bundle) else { throw UTMError(.state, "\(bundle.path) exists already") }
        try Files.makeDirectory(folder, mode: 0o755)
        let staging = try OwnedDirectory.create(folder.appendingPathComponent(".extract-\(UUID().uuidString)"))
        defer { staging.remove() }
        try runner.require("extracting the archive", "/usr/bin/unzip", ["-q", zip.path, "-d", staging.url.path], timeout: 1800)
        guard (try? FileManager.default.contentsOfDirectory(atPath: staging.url.path)) == ["\(pin.id).utm"] else {
            throw UTMError(.invalidInput, "the archive did not extract to exactly \(pin.id).utm")
        }
        let extracted = staging.url.appendingPathComponent("\(pin.id).utm")
        try compatible(pin, config: try BundleConfig(bundle: extracted), bundle: extracted)
        // Moved into place while it is still writable (a read-only folder cannot be moved), then sealed and read.
        guard rename(extracted.path, bundle.path) == 0 else { throw UTMError("cannot move the extracted bundle to \(bundle.path): \(String(cString: strerror(errno)))") }
        // From here the bundle is in its place without its record. A failure takes it away again, so the next
        // try finds nothing half made.
        var sealed = false
        defer { if !sealed { OwnedDirectory(url: bundle).remove() } }
        Files.setWritable(bundle, false)
        let tree = try Digest.tree(bundle)
        // The record holds what the base is, whatever the caller pinned: the digests of its archive and its inputs.
        var actual = pin
        actual.archiveSHA256 = checked.archiveSHA256; actual.sourceSHA256 = checked.manifest.recipe.source_sha256; actual.cloudInitSHA256 = checked.manifest.recipe.cloud_init_sha256
        let verified = VerifiedBase(pin: actual, origin: .downloadedArchive, bundle: bundle.path, treeSHA256: tree.digest, archiveSHA256: checked.archiveSHA256,
                                    manifestSHA256: checked.manifestSHA256, builderCommit: checked.manifest.builder.commit, recipeCommit: checked.manifest.recipe.commit,
                                    compared: checked.compared, notCompared: checked.notCompared)
        try Files.writeJSON(verified, to: VerifiedBase.recordURL(forBundle: bundle), mode: 0o444)
        sealed = true
        return verified
    }

    // MARK: A base that is already on this Mac

    /// A local base: an extracted Ubuntu bundle with the record of its verification, or a macOS bundle with the
    /// manifest of its build. With `deep` every file of the bundle is read and compared; without it the records
    /// and pins are compared and the bundle is taken to be what they describe. The pin of the result holds the
    /// base's own recorded values; `compared` and `notCompared` say what the caller's pin covered.
    public func verifyLocal(bundle: URL, pin: BasePin? = nil, deep: Bool = true) throws -> VerifiedBase {
        let bundle = bundle.standardizedFileURL
        guard Files.exists(bundle.appendingPathComponent("config.plist")) else { throw UTMError(.missingData, "not a UTM bundle: \(bundle.path)") }
        let config = try BundleConfig(bundle: bundle)
        guard let guest = GuestKind.of(bundleBackend: config.backend) else { throw UTMError(.incompatible, "\(bundle.lastPathComponent) has the backend \(config.backend), which is neither an Ubuntu nor a macOS base") }
        if let pin, pin.os != guest { throw UTMError(.incompatible, "\(bundle.lastPathComponent) is a \(guest.rawValue) base, not \(pin.id)") }
        let verified: VerifiedBase
        switch guest {
        case .ubuntu:
            let record = VerifiedBase.recordURL(forBundle: bundle)
            guard let found = try? Files.readJSON(VerifiedBase.self, from: record) else {
                throw UTMError(.missingData, "no record of a verified archive next to the bundle: \(record.path). An Ubuntu base is extracted from its verified archive")
            }
            guard found.origin == .downloadedArchive, found.pin.os == .ubuntu, URL(fileURLWithPath: found.bundle).lastPathComponent == bundle.lastPathComponent else {
                throw UTMError(.invalidInput, "\(record.lastPathComponent) is not the record of this bundle")
            }
            var compared = found.compared, missing: [String] = []
            if let pin {
                guard pin.id == found.pin.id else { throw UTMError(.incompatible, "the base is \(found.pin.id), not \(pin.id)") }
                compared = ["archive SHA-256 with the manifest", "archive entries"]
                try equal("archive SHA-256", pin.archiveSHA256, found.archiveSHA256 ?? "", &compared, &missing)
                try equal("source image SHA-256", pin.sourceSHA256, found.pin.sourceSHA256 ?? "", &compared, &missing)
                try equal("build cloud-init SHA-256", pin.cloudInitSHA256, found.pin.cloudInitSHA256 ?? "", &compared, &missing)
            } else { missing = found.notCompared }
            // The pin of the result is what the base is, as recorded, whatever the caller pinned: the same
            // base gives the same plan however it was named.
            verified = VerifiedBase(pin: found.pin, origin: .downloadedArchive, bundle: bundle.path, treeSHA256: found.treeSHA256, archiveSHA256: found.archiveSHA256,
                                    manifestSHA256: found.manifestSHA256, builderCommit: found.builderCommit, recipeCommit: found.recipeCommit, compared: compared, notCompared: missing)
        case .macos:
            let manifest = try BaseManifest.load(forBundle: bundle)
            var own = BasePin(os: .macos, release: manifest.release, arch: manifest.arch, revision: manifest.revision)
            own.restoreBuild = manifest.source.build; own.restoreSHA256 = manifest.source.sha256
            own.builderCommit = manifest.builder.commit; own.buildConfigSHA256 = manifest.config.sha256
            guard manifest.os == "macos", manifest.bundle.name == bundle.lastPathComponent else { throw UTMError(.invalidInput, "the manifest next to \(bundle.lastPathComponent) is not of this bundle") }
            var compared: [String] = [], missing: [String] = []
            if let pin {
                guard pin.id == own.id else { throw UTMError(.incompatible, "the base is \(own.id), not \(pin.id)") }
                try equal("restore image build", pin.restoreBuild, manifest.source.build, &compared, &missing)
                try equal("restore image SHA-256", pin.restoreSHA256, manifest.source.sha256, &compared, &missing)
                try equal("builder commit", pin.builderCommit, manifest.builder.commit ?? "", &compared, &missing)
                try equal("build.toml SHA-256", pin.buildConfigSHA256, manifest.config.sha256, &compared, &missing)
            } else { missing = ["restore image build", "restore image SHA-256", "builder commit", "build.toml SHA-256"] }
            let manifestDigest = try Digest.sha256(BaseManifest.url(forBundle: bundle))
            verified = VerifiedBase(pin: own, origin: .localBuild, bundle: bundle.path, treeSHA256: manifest.bundle.tree_sha256, archiveSHA256: nil,
                                    manifestSHA256: manifestDigest, builderCommit: manifest.builder.commit, recipeCommit: manifest.config.source_repository_commit,
                                    compared: compared, notCompared: missing)
        }
        try compatible(verified.pin, config: config, bundle: bundle)
        if deep {
            let tree = try Digest.tree(bundle).digest
            guard tree == verified.treeSHA256 else { throw UTMError(.digestMismatch, "the base does not match its record: \(bundle.path) has the digest \(tree), not \(verified.treeSHA256)") }
        }
        return verified
    }
}
