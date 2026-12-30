import Foundation
import Testing
@testable import UTMCore

/// The Linux builder and what both builders share, without UTM, a virtual machine or the network.
@Suite struct LinuxSources {
    static let sha256 = String(repeating: "a", count: 64), sha512 = String(repeating: "b", count: 128)
    static let ubuntuURL = "https://cloud-images.example.invalid/releases/resolute/release-20261212/ubuntu-26.04-server-cloudimg-arm64.img"
    static let debianURL = "https://cloud.example.invalid/images/cloud/trixie/20261217-2695/debian-13-generic-arm64-20261217-2695.qcow2"

    @Test func eachDistributionIsPinnedByItsOwnBuildAndDigest() throws {
        let u = try LinuxSource(os: .ubuntu, release: "26.04", url: Self.ubuntuURL, build: "20261212", digest: Self.sha256.uppercased())
        #expect(u.digest == Self.sha256 && u.cacheName == "ubuntu-26.04-server-cloudimg-arm64-20261212.img" && u.publisherList.hasSuffix("/release-20261212/SHA256SUMS") && u.entryTime == "202612120000")
        let d = try LinuxSource(os: .debian, release: "13", url: Self.debianURL, build: "20261217-2695", digest: Self.sha512)
        #expect(d.cacheName == "debian-13-generic-arm64-20261217-2695.qcow2" && d.publisherList.hasSuffix("/20261217-2695/SHA512SUMS") && d.entryTime == "202612170000")
    }
    @Test func whatThisVersionCannotBuildIsRefusedWithTheReason() {
        func refused(_ body: () throws -> LinuxSource) -> String { do { _ = try body(); return "" } catch { return "\(error)" } }
        #expect(refused { try LinuxSource(os: .ubuntu, release: "24.04", url: Self.ubuntuURL, build: "20261212", digest: Self.sha256) }.contains("it has no ubuntu 24.04"))
        #expect(refused { try LinuxSource(os: .debian, release: "12", url: Self.debianURL, build: "20261217-2695", digest: Self.sha512) }.contains("it has no debian 12"))
        #expect(refused { try LinuxSource(os: .macos, release: "27", url: Self.ubuntuURL, build: "1", digest: Self.sha256) }.contains("ubuntu or debian"))
        #expect(refused { try LinuxSource(os: .ubuntu, release: "26.04", url: "http://example.invalid/x.img", build: "20261212", digest: Self.sha256) }.contains("https://"))
        #expect(refused { try LinuxSource(os: .ubuntu, release: "26.04", url: Self.ubuntuURL, build: "20261212", digest: "abc") }.contains("--sha256"))
        #expect(refused { try LinuxSource(os: .ubuntu, release: "26.04", url: Self.ubuntuURL, build: "resolute", digest: Self.sha256) }.contains("serial"))
        // Debian: the digest is SHA-512, the build carries its suffix and the address names the generic image of that build.
        #expect(refused { try LinuxSource(os: .debian, release: "13", url: Self.debianURL, build: "20261217-2695", digest: Self.sha256) }.contains("--sha512"))
        #expect(refused { try LinuxSource(os: .debian, release: "13", url: Self.debianURL, build: "20261217", digest: Self.sha512) }.contains("suffix"))
        #expect(refused { try LinuxSource(os: .debian, release: "13", url: Self.debianURL.replacingOccurrences(of: "generic", with: "genericcloud"), build: "20261217-2695", digest: Self.sha512) }.contains("generic ARM64"))
        #expect(refused { try LinuxSource(os: .debian, release: "13", url: Self.debianURL, build: "20261218-2696", digest: Self.sha512) }.contains("of that build"))
    }
    @Test func theBootedGuestMustBeThePinnedImageOnItsNewestKernel() throws {
        let u = try LinuxSource(os: .ubuntu, release: "26.04", url: Self.ubuntuURL, build: "20261212", digest: Self.sha256)
        let ok = ["os_id": "ubuntu", "os_version": "26.04", "cloud_image_serial": "20261212", "kernel": "7.0.0-1", "kernel_newest_installed": "7.0.0-1"]
        #expect(try u.checkGuest(ok).isEmpty)
        #expect(throws: UTMError.self) { try u.checkGuest(ok.merging(["cloud_image_serial": "20261101"]) { $1 }) }
        #expect(throws: UTMError.self) { try u.checkGuest(ok.merging(["os_id": "debian"]) { $1 }) }
        #expect(throws: UTMError.self) { try u.checkGuest(ok.merging(["kernel_newest_installed": "7.0.0-2"]) { $1 }) }
        // A Debian base runs the kernel of trixie-backports after its restart, and the build says which.
        let d = try LinuxSource(os: .debian, release: "13", url: Self.debianURL, build: "20261217-2695", digest: Self.sha512)
        let deb = ["os_id": "debian", "os_version": "13", "cloud_image_serial": "", "kernel": "6.18.5+deb13-arm64", "kernel_newest_installed": "6.18.5+deb13-arm64",
                   "kernel_archive": "trixie-backports/main", "kernel_package": "linux-image-6.18.5+deb13-arm64", "kernel_package_version": "6.18.5-1~bpo13+1"]
        let notes = try d.checkGuest(deb)
        #expect(notes.contains { $0.contains("trixie-backports") && $0.contains("6.18.5-1~bpo13+1") } && notes.contains { $0.contains("names no build") })
        #expect(throws: UTMError.self) { try d.checkGuest(deb.merging(["kernel_archive": "trixie/main"]) { $1 }) }
        #expect(throws: UTMError.self) { try d.checkGuest(deb.merging(["kernel_archive": "bookworm-backports/main"]) { $1 }) }
        #expect(throws: UTMError.self) { try d.checkGuest(deb.merging(["kernel": "6.12.1+deb13-arm64"]) { $1 }) }
    }
}

@Suite struct LinuxBuildInputs {
    final class NoMachines: LinuxBuildAdapter {
        func version() throws -> String { "5.0.9" }
        func list() throws -> [VMInfo] { [] }
        func start(_ id: String) throws {}; func stop(_ id: String, by method: StopMethod) throws {}; func delete(_ id: String) throws {}
        func importBundle(_ bundle: URL) throws -> String { "" }
        func addresses(_ id: String) throws -> [String] { [] }
        func removeDrive(_ id: String, drive: String) throws -> [String] { [] }
        func registeredBundle(_ id: String) throws -> URL { URL(fileURLWithPath: "/") }
        func export(_ id: String, to bundle: URL) throws {}
        func createLinux(name: String, memoryMiB: Int, cpuCores: Int, disk: URL, seed: URL, sshPort: Int) throws -> String { throw UTMError("no machine in a test") }
        func guestRun(_ id: String, _ executable: String, _ arguments: [String], timeout: Int) throws -> (status: Int32?, output: String) { (nil, "") }
        func finalize(_ id: String, name: String) throws {}
        func describe(_ id: String) throws -> [String: String] { [:] }
        func duplicate(_ id: String) throws {}
        func macs(_ id: String) throws -> [String] { [] }
        func setMAC(_ id: String, adapter: Int, to address: String) throws {}
        func personalize(_ id: String, name: String, mac: String, sshPort: Int, seed: URL) throws {}
    }
    let dir: URL, builder: LinuxBuilder, image: URL
    init() throws {
        dir = try Fixture.temporary()
        builder = LinuxBuilder(runner: SystemRunner(), vm: NoMachines(), data: DataRoot(dir.appendingPathComponent("data")), progress: StepLog())
        image = dir.appendingPathComponent("mirror/ubuntu-26.04-server-cloudimg-arm64.img")
        try FileManager.default.createDirectory(at: image.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not a real image\n".utf8).write(to: image)
    }
    func source(_ digest: String) throws -> LinuxSource { try LinuxSource(os: .ubuntu, release: "26.04", url: image.absoluteString, build: "20261212", digest: digest) }
    func request(_ document: String, revision: String = "r1") throws -> LinuxBuildRequest {
        let input = dir.appendingPathComponent("cloud-init-\(UUID().uuidString).yaml")
        try Data(document.utf8).write(to: input)
        return LinuxBuildRequest(source: try source(try Digest.sha256(image)), input: input, revision: revision, output: dir.appendingPathComponent("out"))
    }

    @Test func aSourceIsVerifiedAgainstTheGivenDigestBeforeAnythingBoots() throws {
        let good = try Digest.sha256(image)
        #expect(try builder.verifiedSource(try source(good), publisherCheck: false).check.contains("was not compared"))
        do { _ = try builder.verifiedSource(try source(String(repeating: "f", count: 64)), publisherCheck: false); Issue.record("a wrong digest was accepted") }
        catch let e as UTMError { #expect(e.kind == .digestMismatch && e.message.contains("does not match --sha256") && e.message.contains("nothing was booted")) }
    }
    @Test func thePublishersOwnListMustConfirmTheDigest() throws {
        let good = try Digest.sha256(image), sums = image.deletingLastPathComponent().appendingPathComponent("SHA256SUMS")
        #expect(throws: UTMError.self) { try builder.verifiedSource(try source(good), publisherCheck: true) }                   // no list next to the image
        try Data("\(String(repeating: "f", count: 64))  ubuntu-26.04-server-cloudimg-arm64.img\n".utf8).write(to: sums)
        #expect(Shared.kind { _ = try builder.verifiedSource(try source(good), publisherCheck: true) } == .digestMismatch)      // the list contradicts it
        try Data("\(good) *ubuntu-26.04-server-cloudimg-arm64.img\n".utf8).write(to: sums)
        #expect(try builder.verifiedSource(try source(good), publisherCheck: true).check.contains("publisher's list"))
        try Data("\(good)  another.img\n".utf8).write(to: sums)
        #expect(throws: UTMError.self) { try builder.verifiedSource(try source(good), publisherCheck: true) }                   // the list does not name it
    }
    @Test func aDebianSourceIsVerifiedBySHA512() throws {
        let file = dir.appendingPathComponent("mirror/debian-13-generic-arm64-20261217-2695.qcow2")
        try Data("not a real image either\n".utf8).write(to: file)
        let digest = try Digest.sha512(file)
        #expect(digest.count == 128)
        let s = try LinuxSource(os: .debian, release: "13", url: file.absoluteString, build: "20261217-2695", digest: digest)
        try Data("\(digest)  debian-13-generic-arm64-20261217-2695.qcow2\n".utf8).write(to: file.deletingLastPathComponent().appendingPathComponent("SHA512SUMS"))
        #expect(try builder.verifiedSource(s, publisherCheck: true).check.contains("SHA512SUMS"))
        let wrong = try LinuxSource(os: .debian, release: "13", url: file.absoluteString, build: "20261217-2695", digest: String(repeating: "0", count: 128))
        #expect(Shared.kind { _ = try builder.verifiedSource(wrong, publisherCheck: false) } == .digestMismatch)
    }
    @Test func theBuildDocumentAndTheRevisionAreCheckedBeforeAnythingStarts() throws {
        func why(_ r: LinuxBuildRequest) -> String { do { _ = try builder.validate(r); return "" } catch { return "\(error)" } }
        #expect(why(try request("#cloud-config\npackages: []\n")) == "")
        #expect(why(try request("packages: []\n")).contains("must start with the line #cloud-config"))
        #expect(why(try request("#cloud-config\n", revision: "1")).contains("--revision must look like r1"))
        #expect(why(try request("#cloud-config\n# \(LinuxBuilder.boundary)\n")).contains("must not contain"))
        var commit = try request("#cloud-config\n"); commit.recipeCommit = "main"
        #expect(why(commit).contains("--recipe-commit"))
        var missing = try request("#cloud-config\n"); missing.input = dir.appendingPathComponent("absent.yaml")
        #expect(why(missing).contains("--input"))
    }
    @Test func anOutputThatIsThereAlreadyIsLeftAsItIs() throws {
        let r = try request("#cloud-config\n")
        try FileManager.default.createDirectory(at: r.output, withIntermediateDirectories: true)
        let earlier = r.output.appendingPathComponent("\(r.name)-utm.zip")
        try Data("the last usable archive".utf8).write(to: earlier)
        do { _ = try builder.validate(r); Issue.record("an existing output was accepted") } catch { #expect("\(error)".contains("exists already") && "\(error)".contains("Nothing was changed")) }
        #expect(Files.text(earlier) == "the last usable archive")
    }
    @Test func theBuildSeedCarriesTheCallersDocumentUnchangedAndTheBuildersPart() {
        let document = "#cloud-config\npackages:\n  - docker.io\n"
        let seed = LinuxBuilder.userData(document: document, publicKey: "ssh-ed25519 AAAA build\n")
        #expect(seed.contains(document) && seed.contains("- \"ssh-ed25519 AAAA build\"") && !seed.contains("@BUILD_SSH_KEY@"))
        #expect(seed.components(separatedBy: "--\(LinuxBuilder.boundary)").count == 4 && seed.hasSuffix("--\(LinuxBuilder.boundary)--\n"))
        #expect(LinuxBuilder.accessPart.contains("qemu-guest-agent") && LinuxBuilder.accessPart.contains("no_replace"))
    }
    @Test func aSealCountsOnlyWhenTheGuestConfirmedEveryCheck() throws {
        let all = LinuxBuilder.sealChecks.map { "sealed \($0)" }.joined(separator: "\n") + "\nSEAL COMPLETE \(LinuxBuilder.sealChecks.count)\n"
        #expect(try LinuxBuilder.confirmedSeal(status: 0, output: "step  build account\n" + all).count == LinuxBuilder.sealChecks.count + 1)
        #expect(throws: UTMError.self) { try LinuxBuilder.confirmedSeal(status: 1, output: all) }
        #expect(throws: UTMError.self) { try LinuxBuilder.confirmedSeal(status: nil, output: all) }
        #expect(throws: UTMError.self) { try LinuxBuilder.confirmedSeal(status: 0, output: all.replacingOccurrences(of: "sealed workspace\n", with: "")) }
        #expect(throws: UTMError.self) { try LinuxBuilder.confirmedSeal(status: 0, output: all.replacingOccurrences(of: "SEAL COMPLETE", with: "SEAL")) }
        do { _ = try LinuxBuilder.confirmedSeal(status: 1, output: "sealed build-account\nSEAL FAILED: build key still present\n"); Issue.record("a failed seal was accepted") }
        catch { #expect("\(error)".contains("build key still present") && "\(error)".contains("nothing was packaged")) }
    }
}

@Suite struct EmbeddedHelpers {
    @Test func theHelpersInTheLibraryAreTheFilesOfTheRepositoryUnderTheirGuestNames() throws {
        for (folder, assets) in [("linux", GuestAssets.linux), ("macos", GuestAssets.macos)] {
            let resources = Fixture.repository.appendingPathComponent("Sources/UTMCore/Resources/\(folder)")
            let files = try FileManager.default.contentsOfDirectory(atPath: resources.path).sorted()
            #expect(files == assets.map { "\(folder)-\($0.name)" }.sorted(), "every file of Resources/\(folder) is a helper, and only those")
            for a in assets { #expect(try Data(contentsOf: resources.appendingPathComponent("\(folder)-\(a.name)")) == a.bytes) }
            #expect(Set(assets.map(\.name)).count == assets.count)
        }
    }
    @Test func stagingRestoresNamesAndModes() throws {
        let dir = try Fixture.temporary().appendingPathComponent("staged")
        try GuestAssets.stage(GuestAssets.linux, into: dir)
        func mode(_ n: String) -> Int { ((try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(n).path))?[.posixPermissions] as? Int) ?? 0 }
        #expect(mode("utm-workspace") == 0o755 && mode("seal.sh") == 0o644 && mode("utm-workspace@.service") == 0o644)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["facts.sh", "seal.sh", "utm-workspace", "utm-workspace@.service"])
        let d = GuestAssets.digest(GuestAssets.linux)
        #expect(d.digest == (try Digest.tree(dir).digest) && d.files["seal.sh"] == GuestAssets.named("seal.sh", in: GuestAssets.linux).sha256)
    }
    @Test func theShellHelpersParse() {
        for (folder, names, shell) in [(Fixture.linuxAssets, ["facts.sh", "seal.sh", "utm-workspace"], "/bin/sh"), (Fixture.guestAssets, ["utm-workspace"], "/bin/sh"),
                                       (Fixture.guestAssets, ["prepare.sh", "seal.sh", "selftest.sh", "firstboot", "boot", "session", "app-select", "app-start", "utm-base-desktop", "utm-metal-shim"], "/bin/bash")] {
            for n in names { #expect(SystemRunner().run(shell, ["-n", folder.appendingPathComponent(n).path]).ok, "\(n) does not parse") }
        }
        #expect(SystemRunner().run("/usr/bin/plutil", ["-lint", Fixture.guestAssets.appendingPathComponent("org.utm.base.workspace.plist").path]).ok)
    }
    @Test func theLinuxSealPrintsExactlyTheChecksTheBuilderWaitsFor() {
        let script = String(decoding: GuestAssets.named("seal.sh", in: GuestAssets.linux).bytes, as: UTF8.self)
        let printed = script.split(separator: "\n").compactMap { line -> String? in
            guard let r = line.range(of: "&& ok ") else { return nil }
            return line[r.upperBound...].split(separator: " ").first.map(String.init)
        }
        #expect(printed == LinuxBuilder.sealChecks)
    }
    @Test func bothSealsClearTheWorkspaceAndRequireItOff() {
        let linux = String(decoding: GuestAssets.named("seal.sh", in: GuestAssets.linux).bytes, as: UTF8.self)
        let mac = String(decoding: GuestAssets.named("seal.sh", in: GuestAssets.macos).bytes, as: UTF8.self)
        for gone in [".config/utm-workspace", ".jupyter", ".ipython", "workspace\"", ".ipynb_checkpoints", "jupyter_cookie_secret", "notebook_secret"] {
            #expect(linux.contains(gone), "the Linux seal does not look at \(gone)")
            #expect(mac.contains(gone), "the macOS seal does not look at \(gone)")
        }
        #expect(linux.contains("disable -q --now") && mac.contains("launchctl disable"))
        #expect(mac.contains("SEAL_ITEMS=") && (try? SealRecord.items(inSealScript: mac))?.contains("workspace") == true)
    }
    @Test func theWorkspaceListensOnTheGuestsLoopbackOnlyAndKeepsItsTokenOutOfArguments() {
        for assets in [GuestAssets.linux, GuestAssets.macos] {
            let helper = String(decoding: GuestAssets.named("utm-workspace", in: assets).bytes, as: UTF8.self)
            #expect(helper.contains("--ServerApp.ip=127.0.0.1") && helper.contains("--ServerApp.port_retries=0") && helper.contains("export JUPYTER_TOKEN"))
            #expect(!helper.contains("--ServerApp.token") && !helper.contains("--IdentityProvider.token") && helper.contains("umask 077"))
        }
    }
    @Test func theBuildersIdentityIsFixedAtBuildTime() {
        let id = BuilderIdentity.current
        #expect(id.version == BuilderIdentity.version && id.version.split(separator: ".").count == 3)
        if let c = id.commit { #expect(Names.commit(c)) }
        #expect(id.summary.contains(id.version))
    }
}

@Suite struct WorkspaceRules {
    @Test func theWorkspacePinsAreExactThreePartVersions() throws {
        let dir = try Fixture.temporary()
        #expect(try BuildConfig.load(try Fixture.writeConfig(Fixture.config, in: dir)).pins.workspace.python == "3.12.16")
        for (key, value) in [("python", "3.12"), ("jupyterlab", "4.7"), ("jupyterlab", "4.7.0.1"), ("python", "latest")] {
            #expect(throws: UTMError.self, "accepted workspace.\(key) = \(value)") { try BuildConfig.load(try Fixture.writeConfig(Fixture.changed(["workspace", key], to: value), in: dir)) }
        }
    }
    @Test func bothHelpersMakeOneTokenTakeFullInterpreterPathsAndTheKernelRunsPythonWhateverTheEntrypoint() {
        let linux = String(decoding: GuestAssets.named("utm-workspace", in: GuestAssets.linux).bytes, as: UTF8.self)
        let mac = String(decoding: GuestAssets.named("utm-workspace", in: GuestAssets.macos).bytes, as: UTF8.self)
        for helper in [linux, mac] {
            #expect(helper.contains("ln \"$t\" \"$conf/token\"") && helper.contains("name the interpreter by its full path"))
        }
        #expect(linux.contains("--entrypoint python kernel -c"))
        #expect(mac.contains("the workspace service is still loaded"))
    }
    /// Two callers at once get one token: run against the real helper's function in a scratch home.
    @Test func concurrentCallersGetTheSameToken() throws {
        let home = try Fixture.temporary()
        let helper = Fixture.linuxAssets.appendingPathComponent("utm-workspace").path
        let results = try Fixture.temporary()
        // Each caller writes to a file of its own: on one shared output their lines would mix.
        let script = "for i in 1 2 3 4 5 6 7 8; do (HOME=\(ShellQuote.quote(home.path)) sh \(ShellQuote.quote(helper)) token > \(ShellQuote.quote(results.path))/$i.out; echo $? > \(ShellQuote.quote(results.path))/$i.status) & done; wait"
        _ = SystemRunner().run("/bin/sh", ["-c", script])
        let out = (1...8).map { (Files.text(results.appendingPathComponent("\($0).out")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        let status = (1...8).map { (Files.text(results.appendingPathComponent("\($0).status")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        #expect(status == Array(repeating: "0", count: 8))
        #expect(Set(out).count == 1 && out[0].count == 48)
        #expect(Files.text(home.appendingPathComponent(".config/utm-workspace/token"))?.trimmingCharacters(in: .whitespacesAndNewlines) == out[0])
    }
    /// A kernel is a folder of its own name: the two names that are not one are refused before anything is made.
    @Test func aKernelNamedAsAFolderReferenceIsRefused() throws {
        let home = try Fixture.temporary()
        for assets in [Fixture.linuxAssets, Fixture.guestAssets] {
            for name in [".", ".."] {
                let r = SystemRunner().run("/bin/sh", ["-c", "HOME=\(ShellQuote.quote(home.path)) sh \(ShellQuote.quote(assets.appendingPathComponent("utm-workspace").path)) kernel \(name) --python /bin/sh"])
                #expect(r.status == 2)
            }
        }
        #expect((try? FileManager.default.contentsOfDirectory(atPath: home.path)) == [])
    }
}

@Suite struct ArchivePacking {
    static func bundle(_ dir: URL) throws -> URL {
        let b = dir.appendingPathComponent("debian-13-arm64-r1.utm")
        try FileManager.default.createDirectory(at: b.appendingPathComponent("Data"), withIntermediateDirectories: true)
        let plist: [String: Any] = ["Backend": "QEMU", "ConfigurationVersion": 4, "Information": ["Name": "debian-13-arm64-r1", "UUID": "00000000-0000-4000-8000-000000000000"],
                                    "System": ["Architecture": "aarch64", "CPUCount": 4, "MemorySize": 6144],
                                    "Drive": [["Identifier": "D", "ImageName": "disk.qcow2", "ImageType": "Disk", "Interface": "VirtIO"]],
                                    "Network": [["MacAddress": "52:0E:4B:62:01:A0", "Mode": "Emulated", "PortForward": [[String: Any]]()]]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: b.appendingPathComponent("config.plist"))
        try Data((0..<4096).map { _ in UInt8.random(in: 0...255) }).write(to: b.appendingPathComponent("Data/disk.qcow2"))
        try Data(count: 1024).write(to: b.appendingPathComponent("Data/efi_vars.fd"))
        Files.setWritable(b, false)
        return b
    }
    /// A base built on this Mac is known by the report of its build: its inputs, its archive and its builder,
    /// which are what a test record may name. The builder is not part of its pin.
    @Test func aBaseBuiltHereShowsItsInputsArchiveAndBuilder() throws {
        let dir = try Fixture.temporary(), b = try Self.bundle(dir)
        let commit = String(repeating: "5", count: 40), archive = String(repeating: "a", count: 64), source = String(repeating: "b", count: 128), document = String(repeating: "c", count: 64)
        let report: [String: Any] = [
            "name": "debian-13-arm64-r1", "os": "debian", "release": "13", "arch": "arm64", "revision": "r1", "built_utc": "2026-12-29T12:00:00Z", "build_seconds": 1, "timings": [String: Int](),
            "source": ["url": "https://example.invalid/debian-13-generic-arm64-20261217-2695.qcow2", "build": "20261217-2695", "digest_algorithm": "sha512", "digest": source, "bytes": 1, "checksum_check": "equal"],
            "inputs": ["file": "cloud-init.yaml", "sha256": document, "builder_access_part_sha256": document, "recipe_commit": commit],
            "builder": ["version": "0.5.0", "commit": commit, "clean": true, "guest_helpers_sha256": document, "guest_helpers": [String: String]()],
            "tools": [String: String](),
            "hardware": ["architecture": "aarch64", "cpu_cores": 4, "memory_mib": 6144, "disk_gib": 24, "display": "virtio-gpu-gl-pci", "network": "emulated", "backend": "QEMU", "uefi": true, "hypervisor": true],
            "bundle": ["name": b.lastPathComponent, "tree_sha256": try Digest.tree(b).digest, "bytes": 1, "digest_method": "tree", "files": [[String: String]]()],
            "archive": ["file": "debian-13-arm64-r1-utm.zip", "sha256": archive, "bytes": 1, "compression": "stored", "entries": [String]()],
            "public_manifest": "none: test", "utm_configuration": [String: String](), "guest": [String: String](), "seal": [String](),
            "workspace": ["jupyterlab": "4.7.0", "python": "3.13.5", "disk_kib": 1, "service": "off", "packages": [String: String]()],
            "resources": ["root_used_kib": 1, "memory_used_mib": 1], "packages": [String: String]()]
        try JSONSerialization.data(withJSONObject: report).write(to: LinuxBuildReport.url(forBundle: b))
        let base = try ArtifactVerifier(runner: SystemRunner()).verifyLocal(bundle: b, deep: false)
        #expect(base.origin == .localBuild && base.pin.id == "debian-13-arm64-r1")
        // The pin is what it was before a record could name the builder: instances made from the base keep their identity.
        #expect(base.pin.inputs == ["archive_sha256": archive, "source_sha512": source, "cloud_init_sha256": document] && base.builderCommit == commit)
        let folder = dir.appendingPathComponent("app"); try Files.makeDirectory(folder)
        try Files.write("services: {}\n", to: folder.appendingPathComponent("compose.yaml"), mode: 0o644)
        let app = try ApplicationRecipe.load(folder: folder, os: .linux)
        func tested(_ builder: String) -> Compatibility.Tested {
            Compatibility.Tested(base: "debian-13-arm64-r1", baseInputs: ["source_sha512": source, "cloud_init_sha256": document, "archive_sha256": archive, "builder_commit": builder],
                                 application: app.id, applicationFiles: Dictionary(uniqueKeysWithValues: app.files.map { ($0.name, $0.sha256) }), runtime: "Docker Compose", backend: "vulkan-venus", evidence: "results.md")
        }
        #expect(tested(commit).differences(base: base, application: app).isEmpty)
        // A base built here is made from the inputs: a run on the inputs alone is a run on such a base.
        let alone = Compatibility.Tested(base: "debian-13-arm64-r1", baseInputs: ["source_sha512": source, "cloud_init_sha256": document], application: app.id,
                                         applicationFiles: Dictionary(uniqueKeysWithValues: app.files.map { ($0.name, $0.sha256) }), runtime: "Docker Compose", backend: "vulkan-venus", evidence: "results.md")
        #expect(alone.differences(base: base, application: app).isEmpty)
        #expect(tested(String(repeating: "6", count: 40)).differences(base: base, application: app) == ["the builder_commit of the base differs"])
    }
    @Test func aSealedBundleIsPackedTheSameWhateverTheTimeZoneAndPassesTheArchiveCheck() throws {
        let dir = try Fixture.temporary(), b = try Self.bundle(dir), runner = SystemRunner()
        let one = dir.appendingPathComponent("one.zip"), two = dir.appendingPathComponent("two.zip")
        // The caller's time zone is given to the tools the way a process hands its own on: wherever a command
        // names no environment of its own. This process's zone is left alone: other tests run beside this one.
        struct In: CommandRunner {
            let zone: String
            func run(_ executable: String, _ arguments: [String], input: Data?, timeout: TimeInterval?, environment: [String: String]?, directory: String?) -> ProcessResult {
                var inherited = ProcessInfo.processInfo.environment; inherited["TZ"] = zone
                return SystemRunner().run(executable, arguments, input: input, timeout: timeout, environment: environment ?? inherited, directory: directory)
            }
        }
        let entries = try Archive(runner: In(zone: "America/Los_Angeles")).pack(bundle: b, to: one, entryTime: "202612170000", scratch: dir)
        try Archive(runner: In(zone: "Asia/Tokyo")).pack(bundle: b, to: two, entryTime: "202612170000", scratch: dir)
        #expect(try Digest.sha256(one) == Digest.sha256(two))
        #expect(entries == ["debian-13-arm64-r1.utm/", "debian-13-arm64-r1.utm/config.plist", "debian-13-arm64-r1.utm/Data/", "debian-13-arm64-r1.utm/Data/disk.qcow2", "debian-13-arm64-r1.utm/Data/efi_vars.fd"])
        let times = Set(runner.run("/usr/bin/zipinfo", ["-T", "-l", one.path]).stdout.split(separator: "\n").filter { $0.hasPrefix("-") || $0.hasPrefix("d") }.compactMap { $0.split(separator: " ", omittingEmptySubsequences: true).dropLast().last.map(String.init) })
        #expect(times == ["20261217.000000"])
        // The sealed bundle is read-only; the archive's entries are writable, as a machine needs them.
        let named = dir.appendingPathComponent("debian-13-arm64-r1-utm.zip")
        try FileManager.default.moveItem(at: one, to: named)
        try ArtifactVerifier(runner: runner).checkEntries(named, bundle: "debian-13-arm64-r1.utm")
        #expect(throws: UTMError.self) { try Archive(runner: runner).pack(bundle: b, to: named, entryTime: "202612170000", scratch: dir) }     // never overwrites
        #expect(throws: UTMError.self) { try Archive(runner: runner).pack(bundle: b, to: dir.appendingPathComponent("x.zip"), entryTime: "2026", scratch: dir) }
    }
}

@Suite struct PublicManifests {
    static func manifest(os: String, digestKey: String, digest: String) -> [String: Any] {
        ["os": os, "release": os == "debian" ? "13" : "26.04", "arch": "arm64", "revision": "r1", "built_utc": "2026-12-29T10:00:00Z", "sha256": String(repeating: "5", count: 64),
         "recipe": ["commit": String(repeating: "6", count: 40), digestKey: digest, "cloud_init_sha256": String(repeating: "7", count: 64)], "builder": ["commit": String(repeating: "8", count: 40)]]
    }
    func load(_ object: [String: Any]) throws -> ReleaseManifest {
        let file = try Fixture.temporary().appendingPathComponent("m.manifest.json")
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        return try ReleaseManifest.load(file).manifest
    }
    @Test func aManifestHoldsTenValuesWithTheDigestFieldOfItsDistribution() throws {
        for (os, algorithm, digest) in [("ubuntu", "sha256", String(repeating: "1", count: 64)), ("debian", "sha512", String(repeating: "4", count: 128))] {
            let m = ReleaseManifest(os: os, release: os == "debian" ? "13" : "26.04", arch: "arm64", revision: "r1", built_utc: "2026-12-29T10:00:00Z", sha256: String(repeating: "5", count: 64),
                                    recipe: .init(commit: String(repeating: "6", count: 40), sourceDigest: digest, algorithm: algorithm, cloud_init_sha256: String(repeating: "7", count: 64)), builder: .init(commit: String(repeating: "8", count: 40)))
            let file = try Fixture.temporary().appendingPathComponent("\(m.tag).manifest.json")
            try Files.writeJSON(m, to: file)
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
            let recipe = object["recipe"] as! [String: String], builder = object["builder"] as! [String: String]
            #expect(Set(object.keys) == ["os", "release", "arch", "revision", "built_utc", "sha256", "recipe", "builder"])
            #expect(Set(recipe.keys) == ["commit", "cloud_init_sha256", "source_\(algorithm)"] && Set(builder.keys) == ["commit"])
            #expect(object.count - 2 + recipe.count + builder.count == 10)
            #expect(try ReleaseManifest.load(file).manifest == m)
        }
    }
    @Test func theDigestFieldOfTheOtherDistributionIsRefused() {
        let s256 = String(repeating: "1", count: 64), s512 = String(repeating: "4", count: 128)
        #expect(Shared.kind { _ = try load(Self.manifest(os: "debian", digestKey: "source_sha256", digest: s256)) } == .invalidInput)
        #expect(Shared.kind { _ = try load(Self.manifest(os: "ubuntu", digestKey: "source_sha512", digest: s512)) } == .invalidInput)
        #expect(Shared.kind { _ = try load(Self.manifest(os: "debian", digestKey: "source_sha512", digest: s256)) } == .invalidInput)
        var both = Self.manifest(os: "debian", digestKey: "source_sha512", digest: s512)
        var recipe = both["recipe"] as! [String: String]; recipe["source_sha256"] = s256; both["recipe"] = recipe
        #expect(Shared.kind { _ = try load(both) } == .invalidInput)
        #expect(Shared.kind { _ = try load(Self.manifest(os: "macos", digestKey: "source_sha256", digest: s256)) } == .invalidInput)
        #expect((try? load(Self.manifest(os: "debian", digestKey: "source_sha512", digest: s512)))?.recipe.algorithm == "sha512")
    }
}

@Suite struct CloneIdentityGate {
    static let tu = "11111111-1111-4111-8111-111111111111", tm = "52:54:00:AA:00:01", cu = "22222222-2222-4222-8222-222222222222", cm = "52:54:00:BB:00:01"
    @Test func aCloneNeedsAnIdentifierAndAddressesNobodyElseHolds() {
        typealias G = LinuxVerifier
        #expect(G.identityGate(uuid: Self.cu, macs: [Self.cm], takenUUIDs: [Self.tu], takenMACs: [Self.tm]) == "ok")
        #expect(G.identityGate(uuid: Self.tu, macs: [Self.cm], takenUUIDs: [Self.tu], takenMACs: [Self.tm]) == "refused: reused VM UUID")
        #expect(G.identityGate(uuid: Self.cu, macs: ["52:54:00:CC:00:01"], takenUUIDs: [Self.tu, Self.cu.replacingOccurrences(of: "-", with: "").uppercased()], takenMACs: [Self.tm, Self.cm]) == "refused: reused VM UUID")
        #expect(G.identityGate(uuid: Self.cu, macs: ["52:54:00:cc:00:01", Self.tm.lowercased()], takenUUIDs: [Self.tu], takenMACs: [Self.tm]) == "refused: reused MAC address")
        #expect(G.identityGate(uuid: "33333333-3333-4333-8333-333333333333", macs: [Self.cm], takenUUIDs: [Self.tu, Self.cu], takenMACs: [Self.tm, Self.cm]) == "refused: reused MAC address")
        #expect(G.identityGate(uuid: Self.cu, macs: [Self.cm, Self.cm], takenUUIDs: [Self.tu], takenMACs: [Self.tm]) == "refused: the same MAC on two adapters")
        #expect(G.identityGate(uuid: Self.cu, macs: [], takenUUIDs: [Self.tu], takenMACs: [Self.tm]) == "refused: no MAC address")
        #expect(G.identityGate(uuid: "", macs: [Self.cm], takenUUIDs: [Self.tu], takenMACs: [Self.tm]) == "refused: no VM UUID")
    }
}

@Suite struct LinuxAccounts {
    @Test func aNewInstanceLogsInAsVmuserAndAnEarlierOneKeepsItsAccount() throws {
        let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAABAgMEBQYHCAkKCwwNDg8QERITFBUWFxgZGhscHR4f"
        var seed = try NoCloudSeed(hostname: "demo", publicKey: key, instanceID: UUID().uuidString.lowercased())
        #expect(seed.login == "vmuser" && seed.userData.contains("- name: vmuser") && seed.userData.contains("NOPASSWD:ALL") && seed.userData.contains("ssh_pwauth: false"))
        seed.login = "ubuntu"
        #expect(seed.userData.contains("- name: ubuntu"))
        #expect(GuestKind.ubuntu.earlierLogin == "ubuntu" && GuestKind.debian.earlierLogin == "ubuntu" && GuestKind.macos.earlierLogin == "vmuser" && GuestKind.login == "vmuser")
        // An application written for the earlier Ubuntu-only platform is a Linux application.
        #expect(try JSONDecoder().decode([Platform].self, from: Data("[\"ubuntu\",\"linux\",\"macos\"]".utf8)) == [.linux, .linux, .macos])
        #expect(GuestKind.debian.platform == .linux && GuestKind.debian.sourceDigest == "sha512" && GuestKind.ubuntu.sourceDigest == "sha256")
    }
}
