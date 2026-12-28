import Foundation
import UTMCore

/// What this program reads from the network: the recipe catalog at one exact commit and the files of a published
/// Ubuntu release. Both are public and need no account. Everything is kept in the cache and compared again on use.
struct Published {
    static let repository = "romancone/utm-recipes"
    /// The catalog this version was tested with. `--catalog-commit` names another, `--catalog` a local folder.
    static let catalogCommit = "76d5e9ec121260059a44671c142d76eeff386337"
    /// The pairs of base and application that were run end to end, with where the result is published. A pair
    /// that is not here is untested as far as this program knows: it is announced as such, never refused for it.
    static let tested: [Compatibility.Tested] = [
        .init(base: "ubuntu-26.04-arm64-r1", application: "llama.cpp/b13499-r1", evidence: "https://github.com/romancone/utm-recipes/blob/main/docs/results/ubuntu-26.04-arm64-r1.md"),
        .init(base: "ubuntu-26.04-arm64-r1", application: "llama.cpp/b13499-r2", evidence: "https://github.com/romancone/utm-recipes/blob/main/docs/results/ubuntu-26.04-arm64-r1.md"),
        .init(base: "macos-27-arm64-r1", application: "llama.cpp/b13526-r1", evidence: "https://github.com/romancone/utm-recipes/blob/main/docs/results/macos-27-arm64-r1.md"),
        .init(base: "macos-27-arm64-r1", application: "llama.cpp/b13526-r2", evidence: "https://github.com/romancone/utm-recipes/blob/main/docs/results/macos-27-arm64-r1.md"),
        .init(base: "macos-27-arm64-r1", application: "mlx-lm/0.32.2-r1", evidence: "https://github.com/romancone/utm-recipes/blob/main/docs/results/macos-27-arm64-r1.md"),
        .init(base: "macos-27-arm64-r1", application: "mlx-lm/0.32.2-r2", evidence: "https://github.com/romancone/utm-recipes/blob/main/docs/results/macos-27-arm64-r1.md"),
    ]
    let runner: CommandRunner
    let data: DataRoot
    let progress: (String) -> Void

    func download(_ url: String, to file: URL, what: String, timeout: TimeInterval) throws {
        guard !Files.exists(file) else { return }
        progress("downloading \(url)")
        let part = file.appendingPathExtension("part")
        try runner.require("downloading \(what) (run again to resume)", "/usr/bin/curl", ["-fL", "--proto", "=https", "--retry", "3", "-C", "-", "-sS", "-o", part.path, url], timeout: timeout)
        try FileManager.default.moveItem(at: part, to: file)
    }

    /// The catalog at a commit: GitHub's archive of exactly that commit, unpacked once into the cache.
    func catalog(commit: String) throws -> CatalogSnapshot {
        guard Names.commit(commit) else { throw UTMError(.invalidInput, "a catalog is named by its full commit, 40 hexadecimal digits: \(commit)", code: 2) }
        let home = data.cache.appendingPathComponent("catalog")
        let folder = home.appendingPathComponent(commit)
        if !Files.isDirectory(folder) {
            try Files.makeDirectory(home, mode: 0o755)
            let archive = home.appendingPathComponent("\(commit).tar.gz")
            try download("https://codeload.github.com/\(Published.repository)/tar.gz/\(commit)", to: archive, what: "the recipe catalog", timeout: 600)
            let staging = try OwnedDirectory.create(home.appendingPathComponent(".unpack-\(UUID().uuidString)"))
            defer { staging.remove() }
            try runner.require("unpacking the recipe catalog", "/usr/bin/tar", ["-xzf", archive.path, "-C", staging.url.path, "--strip-components", "1"], timeout: 120)
            guard rename(staging.url.path, folder.path) == 0 || Files.isDirectory(folder) else { throw UTMError("cannot keep the catalog in \(folder.path)") }
            try? FileManager.default.removeItem(at: archive)
        }
        return try CatalogSnapshot(root: folder, commit: commit)
    }

    /// Where a base's files are kept: `<data>/images/<family>/<revision>-<first eight digits of the archive digest>/`.
    func releaseFolder(_ pin: BasePin, archiveSHA256: String) -> URL {
        data.root.appendingPathComponent("images/\(pin.family)/\(pin.revision)-\(archiveSHA256.prefix(8))")
    }
    func releaseURL(_ pin: BasePin, _ file: String) -> String { "https://github.com/\(Published.repository)/releases/download/\(pin.id)/\(file)" }

    /// The published Ubuntu base of that name, ready to clone from: found in the data root, or downloaded,
    /// compared with its manifest and the catalog's pins before one byte is extracted, and extracted read-only.
    func ubuntuBase(_ pin: BasePin, verifier: ArtifactVerifier) throws -> VerifiedBase {
        let family = data.root.appendingPathComponent("images/\(pin.family)")
        for entry in ((try? FileManager.default.contentsOfDirectory(atPath: family.path)) ?? []).sorted() where entry.hasPrefix("\(pin.revision)-") {
            let bundle = family.appendingPathComponent(entry).appendingPathComponent("\(pin.id).utm")
            if Files.exists(VerifiedBase.recordURL(forBundle: bundle)), let found = try? verifier.verifyLocal(bundle: bundle, pin: pin, deep: false) { return found }
        }
        // The manifest first: it is small and names the archive's digest, which names the folder.
        let incoming = data.cache.appendingPathComponent("releases/\(pin.id)")
        try Files.makeDirectory(incoming, mode: 0o755)
        let manifest = incoming.appendingPathComponent("\(pin.id).manifest.json"), zip = incoming.appendingPathComponent("\(pin.id)-utm.zip")
        try download(releaseURL(pin, manifest.lastPathComponent), to: manifest, what: "the release manifest of \(pin.id)", timeout: 120)
        try download(releaseURL(pin, zip.lastPathComponent), to: zip, what: "the archive of \(pin.id)", timeout: 6 * 3600)
        progress("verifying the archive before extraction")
        let checked: ArtifactVerifier.ArchiveCheck
        do { checked = try verifier.verifyArchive(zip, manifest: manifest, pin: pin) }
        catch let e as UTMError where e.kind == .digestMismatch {
            // Bytes that are not the published ones are not kept, so the next run downloads again.
            try? FileManager.default.removeItem(at: zip); try? FileManager.default.removeItem(at: manifest)
            throw UTMError(.digestMismatch, "\(e.message). The downloaded files were removed")
        }
        progress("archive SHA-256 \(checked.archiveSHA256); extracting")
        let base = try verifier.extract(zip, checked: checked, pin: pin, into: releaseFolder(pin, archiveSHA256: checked.archiveSHA256))
        // The archive and its manifest stay next to the bundle, as downloaded.
        let folder = base.bundleURL.deletingLastPathComponent()
        try FileManager.default.moveItem(at: zip, to: folder.appendingPathComponent(zip.lastPathComponent))
        try FileManager.default.moveItem(at: manifest, to: folder.appendingPathComponent(manifest.lastPathComponent))
        return base
    }

    /// The one macOS base on this Mac that is what the catalog pins. It is never downloaded: it is built here.
    func macosBase(_ pin: BasePin, verifier: ArtifactVerifier) throws -> VerifiedBase {
        let family = data.root.appendingPathComponent("images/\(pin.family)")
        var found: [VerifiedBase] = [], refused: [String] = []
        for entry in ((try? FileManager.default.contentsOfDirectory(atPath: family.path)) ?? []).sorted() {
            let bundle = family.appendingPathComponent(entry).appendingPathComponent("\(pin.id).utm")
            guard Files.exists(bundle.appendingPathComponent("config.plist")) else { continue }
            do { found.append(try verifier.verifyLocal(bundle: bundle, pin: pin, deep: false)) } catch { refused.append("\(bundle.path): \(error)") }
        }
        guard found.count == 1 else {
            if found.isEmpty {
                throw UTMError(.missingData, "no \(pin.id) built with the catalog's pins is in \(family.path)\(refused.isEmpty ? "" : " (" + refused.joined(separator: "; ") + ")"). A macOS base is built on this Mac: utm-cli build macos --base \(pin.id) --output <folder>, or name one with --base <bundle.utm>")
            }
            throw UTMError(.conflictingInputs, "\(found.count) bases in \(family.path) match \(pin.id); name one with --base <bundle.utm>")
        }
        return found[0]
    }
}
