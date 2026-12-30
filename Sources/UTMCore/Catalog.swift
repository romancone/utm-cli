import Foundation
import TOMLDecoder

/// An environment file: `KEY=value` lines, comments and blank lines. An application's `.env.example` holds its
/// editable defaults; an instance's own file is that text with the overridden values replaced and nothing else
/// touched.
public struct EnvFile: Equatable {
    public let text: String
    public init(text: String) { self.text = text }
    public static func validKey(_ k: String) -> Bool { k.range(of: "^[A-Za-z_][A-Za-z0-9_]*\\z", options: .regularExpression) != nil }
    static func assignment(_ line: Substring) -> (key: String, value: String)? {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard !t.hasPrefix("#"), let eq = t.firstIndex(of: "=") else { return nil }
        let key = String(t[..<eq]).trimmingCharacters(in: .whitespaces)
        guard validKey(key) else { return nil }
        return (key, unquoted(String(t[t.index(after: eq)...])))
    }
    /// The value an environment line stands for: without the quotes around it, and in double quotes without
    /// the backslash before a quote, a backslash or a dollar sign.
    static func unquoted(_ raw: String) -> String {
        let v = raw.trimmingCharacters(in: .whitespaces)
        guard v.count >= 2, let q = v.first, q == v.last, q == "\"" || q == "'" else { return v }
        let inner = String(v.dropFirst().dropLast())
        guard q == "\"" else { return inner }
        var out = "", escaped = false
        for c in inner {
            if escaped { if !"\"\\$".contains(c) { out.append("\\") }; out.append(c); escaped = false }
            else if c == "\\" { escaped = true }
            else { out.append(c) }
        }
        if escaped { out.append("\\") }
        return out
    }
    /// The declared keys with their values, in the order of the file.
    public var entries: [(key: String, value: String)] { text.split(separator: "\n", omittingEmptySubsequences: false).compactMap(EnvFile.assignment) }
    public var keys: [String] { entries.map(\.key) }
    public func value(_ key: String) -> String? { entries.last { $0.key == key }?.value }
    static func written(_ value: String) -> String {
        guard value.contains(where: { " \t#\"'$\\".contains($0) }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "$", with: "\\$") + "\""
    }
    /// The same file with these values: the line of a declared key is rewritten where it stands, a new key is
    /// added at the end, and every other line, comment and default stays byte for byte.
    public func applying(_ overrides: [String: String]) throws -> EnvFile {
        for (k, v) in overrides {
            guard EnvFile.validKey(k) else { throw UTMError(.invalidInput, "\(k) is not a variable name", code: 2) }
            guard !v.contains("\n"), !v.contains("\r") else { throw UTMError(.invalidInput, "the value of \(k) has a line break", code: 2) }
        }
        var left = overrides
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            guard let a = EnvFile.assignment(line), let v = overrides[a.key] else { return String(line) }
            left.removeValue(forKey: a.key)
            return "\(a.key)=\(EnvFile.written(v))"
        }
        if !left.isEmpty {
            if lines.last == "" { lines.removeLast() }
            lines += left.keys.sorted().map { "\($0)=\(EnvFile.written(left[$0]!))" }
            lines.append("")
        }
        return EnvFile(text: lines.joined(separator: "\n"))
    }
}

/// One application declaration: a folder with the guest's own kind of file (Compose for Ubuntu, mise for macOS),
/// an optional `.env.example` and at most one more file. It comes from a catalog checkout or from any local
/// folder; either way it is identified by the digests of its files.
public struct ApplicationRecipe: Codable, Equatable {
    public struct File: Codable, Equatable { public let name, sha256: String }
    public static let maximumFiles = 3
    public let os: Platform
    public let name: String             // llama.cpp
    public let revision: String?        // b13499-r1; nil for a folder outside a catalog
    public let catalogPath: String?     // apps/linux/llama.cpp/b13499-r1
    public let catalogCommit: String?
    public let files: [File]            // sorted by name
    public let defaults: String?        // the text of .env.example
    public let declared: [String]       // the settings that may be overridden; empty when the recipe declares none

    public var id: String { revision.map { "\(name)/\($0)" } ?? name }
    public var defaultsFile: EnvFile? { defaults.map(EnvFile.init(text:)) }

    public static func load(folder: URL, os: Platform, name: String? = nil, revision: String? = nil, catalogPath: String? = nil, catalogCommit: String? = nil) throws -> ApplicationRecipe {
        let folder = folder.standardizedFileURL
        guard Files.isDirectory(folder) else { throw UTMError(.missingData, "no application folder at \(folder.path)") }
        let entries = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        guard entries.contains(os.applicationFile) else { throw UTMError(.incompatible, "\(folder.path) has no \(os.applicationFile): it is not an application for \(os.rawValue)") }
        guard entries.count <= maximumFiles else { throw UTMError(.invalidInput, "\(folder.path) holds \(entries.count) files; an application has at most \(maximumFiles), hidden ones included") }
        var files: [File] = []
        for e in entries {
            let u = folder.appendingPathComponent(e)
            let values = try u.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw UTMError(.invalidInput, "\(u.path) is not a regular file; an application is a flat folder of files") }
            files.append(File(name: e, sha256: try Digest.sha256(u)))
        }
        let defaults = Files.text(folder.appendingPathComponent(".env.example"))
        // The interface metadata is not a setting: it is declared for clients and never overridden.
        var declared = defaults.map { EnvFile(text: $0).keys.filter { !InterfaceDeclaration.isMetadata($0) } } ?? []
        if os == .linux, let compose = Files.text(folder.appendingPathComponent("compose.yaml")) {
            for v in ApplicationRecipe.interpolated(compose) where !declared.contains(v) { declared.append(v) }
        }
        return ApplicationRecipe(os: os, name: name ?? folder.lastPathComponent, revision: revision, catalogPath: catalogPath, catalogCommit: catalogCommit,
                                 files: files, defaults: defaults, declared: declared)
    }
    /// The variables a Compose file reads: `${NAME}`, `${NAME:-default}`, `${NAME:?message}` and `$NAME`. `$$` is a literal dollar.
    public static func interpolated(_ compose: String) -> [String] {
        var out: [String] = []
        // An escaped dollar becomes a separator, so what stood on its two sides is not read as one name.
        let text = compose.replacingOccurrences(of: "$$", with: "\u{0}")
        guard let re = try? NSRegularExpression(pattern: "\\$\\{([A-Za-z_][A-Za-z0-9_]*)|\\$([A-Za-z_][A-Za-z0-9_]*)") else { return out }
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            for g in 1...2 { if let r = Range(m.range(at: g), in: text), !out.contains(String(text[r])) { out.append(String(text[r])) } }
        }
        return out
    }
    /// Whether the guest's runtime hands a variable the recipe does not name to the workload. mise loads the whole
    /// environment file into the application's environment. Compose hands a container only what its file
    /// interpolates, so any other variable would be accepted and then do nothing.
    public var deliversExtraVariables: Bool { os == .macos }
    /// The defaults with the overrides, interface metadata included. An override names a setting the recipe
    /// declares, or a variable of the user's own where the runtime delivers it. Metadata is never overridden.
    public func environment(overrides: [String: String]) throws -> EnvFile {
        if let reserved = overrides.keys.sorted().first(where: InterfaceDeclaration.isMetadata) {
            throw UTMError(.invalidInput, "\(reserved) is reserved: \(InterfaceDeclaration.prefix)* describes the recipe's interfaces and cannot be overridden", code: 2)
        }
        if !deliversExtraVariables, let unknown = overrides.keys.sorted().first(where: { !declared.contains($0) }) {
            throw UTMError(.invalidInput, "\(unknown) is not a setting of \(id), and \(os.runtime) would not hand it to the application: its file reads only \(declared.isEmpty ? "no variables" : declared.joined(separator: ", "))", code: 2)
        }
        return try EnvFile(text: defaults ?? "").applying(overrides)
    }
}

/// A checkout of the recipe catalog at one commit, read as files. Nothing is fetched, nothing is written, and
/// nothing here ranks or recommends: an entry is found by its exact name or not at all.
public struct CatalogSnapshot {
    public let root: URL
    public let commit: String?
    public init(root: URL, commit: String? = nil) throws {
        self.root = root.standardizedFileURL; self.commit = commit
        guard Files.isDirectory(self.root.appendingPathComponent("base-image")), Files.isDirectory(self.root.appendingPathComponent("apps")) else {
            throw UTMError(.missingData, "\(root.path) is not a recipe catalog: it has no base-image/ and apps/")
        }
    }
    /// The official source of one base, as `base-image/<os>/sources` pins it: one TOML table for each base, keyed
    /// `"<release>-<arch>-r<N>"`, with the publisher's build, the address and the one digest of its distribution.
    public struct Source: Equatable {
        public let os: GuestKind
        public let key, build, url, digest: String
        public var release: String { String(key.split(separator: "-")[0]) }
        public var revision: String { String(key.split(separator: "-")[2]) }
    }
    func text(_ path: String) throws -> String {
        guard let t = Files.text(root.appendingPathComponent(path)) else { throw UTMError(.missingData, "the catalog has no \(path)") }
        return t
    }
    /// The file each kind of base keeps in its revision folder, and nothing else.
    public static func inputName(_ os: GuestKind) -> String { os.isLinux ? "cloud-init.yaml" : "build.toml" }
    public func input(_ pin: BasePin) -> URL { root.appendingPathComponent("base-image/\(pin.os.rawValue)/\(pin.release)/\(pin.revision)/\(CatalogSnapshot.inputName(pin.os))") }

    /// The pinned sources of one guest. A file that is not understood, a key of another form, a missing or
    /// conflicting digest and a second record of the same base are errors, never an empty list.
    public func sources(_ os: GuestKind) throws -> [Source] {
        let path = "base-image/\(os.rawValue)/sources"
        guard Files.exists(root.appendingPathComponent(path)) else { return [] }
        func bad(_ why: String) -> UTMError { UTMError(.invalidInput, "\(path): \(why)") }
        let table: [String: [String: String]]
        do { table = try TOMLDecoder(isLenient: false).decode([String: [String: String]].self, from: Data(try text(path).utf8)) }
        catch { throw bad("it is not a TOML file of [\"<release>-<arch>-r<N>\"] tables with string values: \(error)") }
        let wanted = os.sourceDigest, other = wanted == "sha256" ? "sha512" : "sha256"
        return try table.sorted { $0.key < $1.key }.map { key, values in
            let f = key.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 3, f[0].range(of: "^[0-9]+(\\.[0-9]+)?\\z", options: .regularExpression) != nil, f[1] == "arm64", Names.revision(f[2]) else { throw bad("[\"\(key)\"] is not named <release>-arm64-r<N>") }
            let allowed: Set<String> = ["build", "url", wanted]
            if values[other] != nil { throw bad("[\"\(key)\"] has \(other); a \(os.rawValue) source is pinned by \(wanted) alone") }
            if let extra = values.keys.sorted().first(where: { !allowed.contains($0) }) { throw bad("[\"\(key)\"] has the key \(extra); a source record holds build, url and \(wanted) and nothing else") }
            guard let build = values["build"], !build.isEmpty, let url = values["url"], url.hasPrefix("https://"), let digest = values[wanted] else { throw bad("[\"\(key)\"] needs build, an https url and \(wanted)") }
            guard wanted == "sha512" ? Names.sha512(digest) : Names.sha256(digest) else { throw bad("[\"\(key)\"] has a \(wanted) of the wrong form") }
            return Source(os: os, key: key, build: build, url: url, digest: digest)
        }
    }
    /// Every base the catalog pins, each with the digests the catalog holds for it.
    public func bases() throws -> [BasePin] {
        var out: [BasePin] = []
        for os in GuestKind.allCases {
            for s in try sources(os) {
                var pin = try BasePin(id: "\(os.rawValue)-\(s.key)")
                let file = input(pin)
                guard Files.exists(file) else { throw UTMError(.missingData, "the catalog pins \(pin.id) but has no \(pin.release)/\(pin.revision)/\(CatalogSnapshot.inputName(os)) for it") }
                if os.isLinux { pin.sourceDigest = s.digest; pin.cloudInitSHA256 = try Digest.sha256(file) }
                else { pin.restoreBuild = s.build; pin.restoreSHA256 = s.digest; pin.buildConfigSHA256 = try Digest.sha256(file) }
                out.append(pin)
            }
        }
        return out
    }
    public func base(_ id: String) throws -> BasePin {
        guard let pin = try bases().first(where: { $0.id == id }) else {
            throw UTMError(.missingData, "the catalog pins no base \(id); it has \(try bases().map(\.id).joined(separator: ", "))")
        }
        return pin
    }
    /// The build of one base as the catalog pins it: the official source and the one input file. The values are
    /// handed to the builder as they are; the builder itself reads no catalog.
    public struct PinnedBuild: Equatable {
        public let base: BasePin
        public let source: Source
        public let input: URL
    }
    public func pinnedBuild(_ id: String) throws -> PinnedBuild {
        let pin = try base(id)
        guard let s = try sources(pin.os).first(where: { $0.key == "\(pin.release)-\(pin.arch)-\(pin.revision)" }) else { throw UTMError(.missingData, "the catalog has no source for \(id)") }
        return PinnedBuild(base: pin, source: s, input: input(pin))
    }
    /// Every application revision of one guest, sorted by path.
    public func applications(os: Platform) throws -> [ApplicationRecipe] {
        let apps = root.appendingPathComponent("apps/\(os.rawValue)")
        guard Files.isDirectory(apps) else { return [] }
        var out: [ApplicationRecipe] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: apps.path).sorted() where Files.isDirectory(apps.appendingPathComponent(name)) {
            for revision in try FileManager.default.contentsOfDirectory(atPath: apps.appendingPathComponent(name).path).sorted() where Files.isDirectory(apps.appendingPathComponent("\(name)/\(revision)")) {
                out.append(try ApplicationRecipe.load(folder: apps.appendingPathComponent("\(name)/\(revision)"), os: os, name: name, revision: revision,
                                                      catalogPath: "apps/\(os.rawValue)/\(name)/\(revision)", catalogCommit: commit))
            }
        }
        return out
    }
    /// One exact application revision, named `<application>/<revision>`.
    public func application(os: Platform, id: String) throws -> ApplicationRecipe {
        let all = try applications(os: os)
        guard let found = all.first(where: { $0.id == id }) else {
            throw UTMError(.missingData, "the catalog has no application \(id) for \(os.rawValue); it has \(all.map(\.id).joined(separator: ", "))")
        }
        return found
    }
    public func folder(of application: ApplicationRecipe) -> URL? { application.catalogPath.map { root.appendingPathComponent($0) } }

    /// Where a catalog records the combinations that were run: exact inputs, one record for each run.
    public static let testedPath = "docs/results/tested.toml"
    /// The recorded combinations. A catalog without the file records none; a file that is not understood is an
    /// error, never "nothing tested".
    public func tested() throws -> [Compatibility.Tested] {
        guard Files.exists(root.appendingPathComponent(CatalogSnapshot.testedPath)) else { return [] }
        struct Record: Decodable {
            let base, application, runtime, backend, evidence: String
            let base_inputs, application_files: [String: String]
            enum CodingKeys: String, CodingKey, CaseIterable { case base, application, runtime, backend, evidence, base_inputs, application_files }
            init(from decoder: Decoder) throws {
                let c = try Strict.container(decoder, CodingKeys.self, "a tested combination")
                base = try c.decode(String.self, forKey: .base); application = try c.decode(String.self, forKey: .application)
                runtime = try c.decode(String.self, forKey: .runtime); backend = try c.decode(String.self, forKey: .backend); evidence = try c.decode(String.self, forKey: .evidence)
                base_inputs = try c.decode([String: String].self, forKey: .base_inputs); application_files = try c.decode([String: String].self, forKey: .application_files)
            }
        }
        struct File: Decodable { let tested: [Record] }
        do {
            return try TOMLDecoder(isLenient: false).decode(File.self, from: Data(try text(CatalogSnapshot.testedPath).utf8)).tested.map {
                Compatibility.Tested(base: $0.base, baseInputs: $0.base_inputs, application: $0.application, applicationFiles: $0.application_files, runtime: $0.runtime, backend: $0.backend, evidence: $0.evidence)
            }
        } catch { throw UTMError(.invalidInput, "\(CatalogSnapshot.testedPath) is not understood: \(error)") }
    }
}
