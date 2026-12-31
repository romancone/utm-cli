import Foundation
import Testing
@testable import UTMCore

// Offline tests of the runtime side of the core: environment files, the catalog, archive rules, local macOS
// bases, instances with an application, settings, the benchmark and the written contracts.

enum Shared {
    static var fixtures: URL { Fixture.repository.appendingPathComponent("Tests/fixtures") }
    static func catalog() throws -> CatalogSnapshot { try CatalogSnapshot(root: fixtures.appendingPathComponent("catalog"), commit: String(repeating: "e", count: 40)) }
    static func kind(_ body: () throws -> Void) -> FailureKind? {
        do { try body(); return nil } catch let e as UTMError { return e.kind } catch { return .other }
    }
    /// A macOS guest that answers on SSH as a copy that finished its first boot, and records what it was asked.
    final class Guest {
        var commands: [String] = []
        var copied: [String] = []
        var instance: (id: String, name: String) = ("", "")
        var passwordlessSudo = false
        var onShutdown: () -> Void = {}
        var answers: [(String, ProcessResult)] = []     // a command containing the text gets the result
        lazy var runner = ScriptedRunner { [unowned self] exe, args in
            if exe == "/usr/bin/nc" { return ProcessResult(status: 0) }
            if exe == "/usr/bin/scp" { self.copied.append(URL(fileURLWithPath: args[args.count - 2]).lastPathComponent + " -> " + (args.last ?? "")); return ProcessResult(status: 0) }
            guard exe == "/usr/bin/ssh", let command = args.last else { return nil }
            self.commands.append(command)
            for (text, result) in self.answers where command.contains(text) { return result }
            if command.contains("/var/db/utm-base/instance") { return ProcessResult(status: 0, stdout: "instance_id=\(self.instance.id)\nhostname=\(self.instance.name)\n") }
            if command.contains("shutdown") { self.onShutdown(); return ProcessResult(status: 0) }
            return ProcessResult(status: 0)
        }
    }
}

@Suite struct EnvironmentFiles {
    static let example = "# Copy to .env and edit.\n\n# The model.\nMODEL_PATH=/models/model.gguf\n# Context size in tokens.\nCONTEXT_SIZE=4096\nPORT=8080\n"
    @Test func onlyTheOverriddenLineChanges() throws {
        let made = try EnvFile(text: Self.example).applying(["CONTEXT_SIZE": "8192"])
        #expect(made.text == Self.example.replacingOccurrences(of: "CONTEXT_SIZE=4096", with: "CONTEXT_SIZE=8192"))
        #expect(made.value("MODEL_PATH") == "/models/model.gguf" && made.value("PORT") == "8080")
        #expect(try EnvFile(text: Self.example).applying([:]).text == Self.example)
    }
    @Test func aNewKeyIsAddedAtTheEndAndAValueWithSpacesIsQuoted() throws {
        let made = try EnvFile(text: Self.example).applying(["EXTRA": "two words", "PORT": "9090"])
        #expect(made.text.hasSuffix("PORT=9090\nEXTRA=\"two words\"\n") && made.keys == ["MODEL_PATH", "CONTEXT_SIZE", "PORT", "EXTRA"])
    }
    @Test func aBadNameOrALineBreakIsRefused() {
        #expect(Shared.kind { _ = try EnvFile(text: "").applying(["1BAD": "x"]) } == .invalidInput)
        #expect(Shared.kind { _ = try EnvFile(text: "").applying(["GOOD": "a\nB=c"]) } == .invalidInput)
    }
    @Test func aQuotedValueIsReadAsWhatItStandsFor() throws {
        let file = EnvFile(text: "A=\"two words\"\nB='single $quoted'\nC=\"a \\\"quote\\\" and \\$5\"\nD=plain\n")
        #expect(file.value("A") == "two words" && file.value("B") == "single $quoted" && file.value("C") == "a \"quote\" and $5" && file.value("D") == "plain")
        // Read from one file and written to another, a value stays the same value.
        let moved = try EnvFile(text: "A=x\nC=y\n").applying(["A": file.value("A")!, "C": file.value("C")!])
        #expect(moved.value("A") == "two words" && moved.value("C") == "a \"quote\" and $5")
    }
    @Test func anEscapedDollarDoesNotJoinItsNeighbours() {
        #expect(ApplicationRecipe.interpolated("command: echo $PREFIX$$suffix $${LITERAL} ${REAL}") == ["PREFIX", "REAL"])
    }
    @Test func composeVariablesAreReadFromInterpolation() {
        let compose = "image: x@sha256:1\nenvironment:\n  A: ${ONE:-1}\n  B: ${TWO:?needed}\n  C: $THREE\n  D: $$NOT_A_VARIABLE ${ONE}\n"
        #expect(ApplicationRecipe.interpolated(compose) == ["ONE", "TWO", "THREE"])
    }
}

@Suite struct CatalogReading {
    @Test func basesCarryTheDigestsTheCatalogHolds() throws {
        let catalog = try Shared.catalog()
        let ubuntu = try catalog.base("ubuntu-26.04-arm64-r1"), mac = try catalog.base("macos-27-arm64-r1")
        #expect(ubuntu.sourceSHA256 == String(repeating: "1", count: 64) && ubuntu.archiveSHA256 == nil)
        #expect(ubuntu.cloudInitSHA256 == (try Digest.sha256(catalog.root.appendingPathComponent("base-image/ubuntu/26.04/r1/cloud-init.yaml"))))
        #expect(mac.restoreBuild == "26C62" && mac.restoreSHA256 == String(repeating: "2", count: 64) && mac.builderCommit == nil)
        let debian = try catalog.base("debian-13-arm64-r1")
        #expect(debian.sourceSHA512 == String(repeating: "4", count: 128) && debian.sourceSHA256 == nil && debian.sourceDigest == debian.sourceSHA512)
        #expect(debian.cloudInitSHA256 == (try Digest.sha256(catalog.root.appendingPathComponent("base-image/debian/13/r1/cloud-init.yaml"))))
        #expect(mac.buildConfigSHA256 == (try Digest.sha256(catalog.root.appendingPathComponent("base-image/macos/27/r1/build.toml"))))
        let inputs = try catalog.pinnedBuild("macos-27-arm64-r1")
        #expect(inputs.source.url.hasSuffix("_Restore.ipsw") && inputs.input.lastPathComponent == "build.toml" && inputs.source.build == "26C62")
        let linux = try catalog.pinnedBuild("debian-13-arm64-r1")
        #expect(linux.input.lastPathComponent == "cloud-init.yaml" && linux.source.build == "20261217-2695" && linux.source.digest.count == 128)
        #expect(Shared.kind { _ = try catalog.base("ubuntu-26.04-arm64-r9") } == .missingData)
    }
    @Test func anApplicationIsFoundByItsExactNameAndCarriesItsFilesDigests() throws {
        let catalog = try Shared.catalog()
        let echo = try catalog.application(os: .macos, id: "echo/1.0-r1")
        #expect(echo.files.map(\.name) == [".env.example", "mise.toml"] && echo.catalogPath == "apps/macos/echo/1.0-r1" && echo.catalogCommit == catalog.commit)
        #expect(echo.declared == ["ECHO_PORT", "ECHO_TEXT"])
        #expect(try catalog.applications(os: .linux).map(\.id) == ["echo/1.0-r1"])
        #expect(Shared.kind { _ = try catalog.application(os: .macos, id: "echo") } == .missingData)        // no "latest"
    }
    @Test func aFolderThatIsNotARecipeIsRefused() throws {
        let dir = try Fixture.temporary()
        func folder(_ files: [String: String], nested: Bool = false) throws -> URL {
            let u = dir.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
            for (n, t) in files { try t.write(to: u.appendingPathComponent(n), atomically: true, encoding: .utf8) }
            if nested { try FileManager.default.createDirectory(at: u.appendingPathComponent("scripts"), withIntermediateDirectories: true) }
            return u
        }
        #expect(Shared.kind { _ = try ApplicationRecipe.load(folder: try folder(["mise.toml": ""]), os: .linux) } == .incompatible)
        #expect(Shared.kind { _ = try ApplicationRecipe.load(folder: try folder(["compose.yaml": "", "a": "", "b": "", ".c": ""]), os: .linux) } == .invalidInput)
        #expect(Shared.kind { _ = try ApplicationRecipe.load(folder: try folder(["compose.yaml": ""], nested: true), os: .linux) } == .invalidInput)
        // A folder outside a catalog is an application too: named after its folder, with no revision.
        let own = try ApplicationRecipe.load(folder: try folder(["compose.yaml": "services: {}\n"]), os: .linux)
        #expect(own.revision == nil && own.catalogPath == nil && own.declared.isEmpty)
        // Compose hands a container only what its file reads, so a variable it never reads is refused, not dropped silently.
        #expect(Shared.kind { _ = try own.environment(overrides: ["ANYTHING": "1"]) } == .invalidInput)
        // mise loads the whole environment file, so a macOS application takes a variable of the user's own.
        let native = try ApplicationRecipe.load(folder: try folder(["mise.toml": "[tasks.start]\nrun = \"true\"\n"]), os: .macos)
        #expect(try native.environment(overrides: ["ANYTHING": "1"]).text == "ANYTHING=1\n")
    }
    @Test func aSourcesLineOfAnotherFormIsRefused() throws {
        let dir = try Fixture.temporary()
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("base-image/ubuntu"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("apps"), withIntermediateDirectories: true)
        try "26.04-arm64-r1=20261212 https://example.invalid/x.img md5:abc\n".write(to: dir.appendingPathComponent("base-image/ubuntu/sources"), atomically: true, encoding: .utf8)
        #expect(Shared.kind { _ = try CatalogSnapshot(root: dir).bases() } == .invalidInput)
        #expect(Shared.kind { _ = try CatalogSnapshot(root: dir.appendingPathComponent("apps")) } == .missingData)
    }
}

@Suite struct ArchiveRules {
    static let tag = "ubuntu-26.04-arm64-r1"
    /// An archive like a published base, with one defect made by `spoil` before it is packed.
    static func archive(_ dir: URL, forwards: Int = 0, zipOptions: [String] = [], spoil: (URL) throws -> Void = { _ in }) throws -> (zip: URL, manifest: URL) {
        let bundle = dir.appendingPathComponent("\(tag).utm")
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Data"), withIntermediateDirectories: true)
        let plist: [String: Any] = ["Backend": "QEMU", "ConfigurationVersion": 4, "Information": ["Name": tag, "UUID": "00000000-0000-4000-8000-000000000000"],
                                    "System": ["Architecture": "aarch64", "CPUCount": 4, "MemorySize": 6144],
                                    "Drive": [["Identifier": "D", "ImageName": "disk.qcow2", "ImageType": "Disk", "Interface": "VirtIO"]],
                                    "Network": [["MacAddress": "52:0E:4B:62:01:A0", "Mode": "Emulated", "PortForward": (0..<forwards).map { _ in ["GuestPort": 22, "HostPort": 2222] }]]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: bundle.appendingPathComponent("config.plist"))
        try Data((0..<2048).map { _ in UInt8.random(in: 0...255) }).write(to: bundle.appendingPathComponent("Data/disk.qcow2"))
        try spoil(dir)
        let zip = dir.appendingPathComponent("\(tag)-utm.zip")
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { !$0.hasSuffix(".zip") }.sorted()
        let made = SystemRunner().run("/usr/bin/zip", ["-X", "-0", "-q", "-r"] + zipOptions + [zip.path] + names, input: nil, timeout: 60, environment: nil, directory: dir.path)
        guard made.ok else { throw UTMError("zip: \(made.err)") }
        let manifest = dir.appendingPathComponent("\(tag).manifest.json")
        let document: [String: Any] = ["os": "ubuntu", "release": "26.04", "arch": "arm64", "revision": "r1", "built_utc": "2026-12-22T22:25:27Z", "sha256": try Digest.sha256(zip),
                                       "recipe": ["commit": String(repeating: "6", count: 40), "source_sha256": String(repeating: "1", count: 64), "cloud_init_sha256": String(repeating: "7", count: 64)],
                                       "builder": ["commit": String(repeating: "8", count: 40)]]
        try JSONSerialization.data(withJSONObject: document).write(to: manifest)
        return (zip, manifest)
    }
    static let pin = BasePin(os: .ubuntu, release: "26.04", revision: "r1")
    static func verdict(forwards: Int = 0, zipOptions: [String] = [], spoil: @escaping (URL) throws -> Void = { _ in }) throws -> FailureKind? {
        let a = try archive(try Fixture.temporary(), forwards: forwards, zipOptions: zipOptions, spoil: spoil)
        return Shared.kind { _ = try ArtifactVerifier(runner: SystemRunner()).verifyArchive(a.zip, manifest: a.manifest, pin: pin) }
    }
    @Test func aBaseArchiveIsAccepted() throws { #expect(try Self.verdict() == nil) }
    @Test func whatIsNotABaseIsRejectedBeforeExtraction() throws {
        let bundle = "\(Self.tag).utm"
        #expect(try Self.verdict { try Data().write(to: $0.appendingPathComponent("\(bundle)/screenshot.png")) } == .invalidInput)
        #expect(try Self.verdict { try Data().write(to: $0.appendingPathComponent("README.txt")) } == .invalidInput)                        // outside the bundle
        #expect(try Self.verdict { try FileManager.default.createDirectory(at: $0.appendingPathComponent("second.utm"), withIntermediateDirectories: true) } == .invalidInput)
        #expect(try Self.verdict { try Data().write(to: $0.appendingPathComponent("\(bundle)/Data/seed.iso")) } == .invalidInput)
        #expect(try Self.verdict { try Data().write(to: $0.appendingPathComponent("\(bundle)/Data/other.qcow2")) } == .invalidInput)       // two disks
        #expect(try Self.verdict(zipOptions: ["-y"]) { try FileManager.default.createSymbolicLink(atPath: $0.appendingPathComponent("\(bundle)/Data/efi_vars.fd").path, withDestinationPath: "/etc/hosts") } == .invalidInput)
        #expect(try Self.verdict { try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: $0.appendingPathComponent("\(bundle)/Data/disk.qcow2").path) } == .invalidInput)
        #expect(try Self.verdict(forwards: 1) == .invalidInput)
    }
    @Test func aManifestWithOtherKeysIsNotAReleaseManifest() throws {
        let dir = try Fixture.temporary(), a = try Self.archive(dir)
        var document = try JSONSerialization.jsonObject(with: Data(contentsOf: a.manifest)) as! [String: Any]
        document["extra"] = "value"
        try JSONSerialization.data(withJSONObject: document).write(to: a.manifest)
        #expect(Shared.kind { _ = try ArtifactVerifier(runner: SystemRunner()).verifyArchive(a.zip, manifest: a.manifest, pin: Self.pin) } == .invalidInput)
        try FileManager.default.removeItem(at: a.manifest)
        #expect(Shared.kind { _ = try ArtifactVerifier(runner: SystemRunner()).verifyArchive(a.zip, manifest: a.manifest, pin: Self.pin) } == .missingData)
    }
    @Test func aReleaseThatIsNotThePinnedOneIsRefusedByItsManifestAlone() throws {
        let dir = try Fixture.temporary(), a = try Self.archive(dir)
        try FileManager.default.removeItem(at: a.zip)       // the archive is not there yet: only the manifest is read
        let verifier = ArtifactVerifier(runner: SystemRunner())
        var pinned = Self.pin
        pinned.sourceSHA256 = String(repeating: "1", count: 64); pinned.cloudInitSHA256 = String(repeating: "7", count: 64)
        #expect(Shared.kind { try verifier.checkManifest(a.manifest, pin: pinned) } == nil)
        pinned.cloudInitSHA256 = String(repeating: "9", count: 64)
        #expect(Shared.kind { try verifier.checkManifest(a.manifest, pin: pinned) } == .digestMismatch)
        #expect(Shared.kind { try verifier.checkManifest(a.manifest, pin: BasePin(os: .ubuntu, release: "26.04", revision: "r2")) } == .incompatible)
    }
    /// A published archive is one build of its inputs. A run counts for it only when the record names that build.
    @Test func aRunOnTheInputsAloneDoesNotMakeADownloadedArchiveTested() throws {
        let dir = try Fixture.temporary(), a = try Self.archive(dir), verifier = ArtifactVerifier(runner: SystemRunner())
        let checked = try verifier.verifyArchive(a.zip, manifest: a.manifest, pin: Self.pin)
        let base = try verifier.extract(a.zip, checked: checked, pin: Self.pin, into: dir.appendingPathComponent("bases"))
        #expect(base.origin == .downloadedArchive)
        let folder = dir.appendingPathComponent("app"); try Files.makeDirectory(folder)
        try Files.write("services: {}\n", to: folder.appendingPathComponent("compose.yaml"), mode: 0o644)
        let app = try ApplicationRecipe.load(folder: folder, os: .linux)
        let inputs = ["source_sha256": String(repeating: "1", count: 64), "cloud_init_sha256": String(repeating: "7", count: 64)]
        let archive = checked.archiveSHA256, builder = String(repeating: "8", count: 40)
        func verdict(_ more: [String: String]) -> (Compatibility.Verdict, [String]) {
            let record = Compatibility.Tested(base: Self.tag, baseInputs: inputs.merging(more) { $1 }, application: app.id,
                                              applicationFiles: Dictionary(uniqueKeysWithValues: app.files.map { ($0.name, $0.sha256) }), runtime: "Docker Compose", backend: "vulkan-venus", evidence: "results.md")
            return (Compatibility.evaluate(base: base, application: app, hostArchitecture: "arm64", tested: [record]).verdict, record.differences(base: base, application: app))
        }
        #expect(verdict([:]) == (.untested, ["the record does not name the archive_sha256 of the published build", "the record does not name the builder_commit of the published build"]))
        #expect(verdict(["archive_sha256": archive]) == (.untested, ["the record does not name the builder_commit of the published build"]))
        #expect(verdict(["archive_sha256": String(repeating: "0", count: 64), "builder_commit": builder]) == (.untested, ["the archive_sha256 of the base differs"]))
        #expect(verdict(["archive_sha256": archive, "builder_commit": String(repeating: "9", count: 40)]) == (.untested, ["the builder_commit of the base differs"]))
        #expect(verdict(["archive_sha256": archive, "builder_commit": builder]) == (.verified, []))
    }
    @Test func aBaseForAnotherArchitectureIsIncompatible() throws {
        let dir = try Fixture.temporary(), a = try Self.archive(dir)
        var verifier = ArtifactVerifier(runner: SystemRunner())
        let checked = try verifier.verifyArchive(a.zip, manifest: a.manifest, pin: Self.pin)
        verifier.hostArchitecture = "x86_64"
        #expect(Shared.kind { _ = try verifier.extract(a.zip, checked: checked, pin: Self.pin, into: dir.appendingPathComponent("bases")) } == .incompatible)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("bases/\(Self.tag).utm").path))
    }
}

@Suite struct LocalMacOSBases {
    @Test func aLocalBaseIsComparedWithEveryPinTheCallerGives() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), verifier = ArtifactVerifier(runner: SystemRunner())
        let unpinned = try verifier.verifyLocal(bundle: base)
        #expect(unpinned.origin == .localBuild && unpinned.pin.id == "macos-27-arm64-r1" && unpinned.compared.isEmpty && unpinned.notCompared.count == 4)
        var pin = BasePin(os: .macos, release: "27", revision: "r1")
        pin.restoreBuild = "26C62"; pin.restoreSHA256 = String(repeating: "0", count: 64); pin.buildConfigSHA256 = String(repeating: "0", count: 64)
        let pinned = try verifier.verifyLocal(bundle: base, pin: pin)
        #expect(pinned.compared == ["restore image build", "restore image SHA-256", "build.toml SHA-256"] && pinned.notCompared == ["builder commit"])
        pin.restoreBuild = "26C91"
        #expect(Shared.kind { _ = try verifier.verifyLocal(bundle: base, pin: pin) } == .digestMismatch)
        pin.restoreBuild = "26C62"; pin.builderCommit = String(repeating: "d", count: 40)                 // the fixture's manifest names no builder commit
        #expect(Shared.kind { _ = try verifier.verifyLocal(bundle: base, pin: pin) } == .digestMismatch)
        #expect(Shared.kind { _ = try verifier.verifyLocal(bundle: base, pin: BasePin(os: .ubuntu, release: "26.04", revision: "r1")) } == .incompatible)
        #expect(Shared.kind { _ = try verifier.verifyLocal(bundle: base, pin: BasePin(os: .macos, release: "27", revision: "r2")) } == .incompatible)
    }
    @Test func theSameBaseGivesTheSamePinHoweverItWasNamed() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), verifier = ArtifactVerifier(runner: SystemRunner())
        var partial = BasePin(os: .macos, release: "27", revision: "r1"); partial.restoreBuild = "26C62"
        let byPath = try verifier.verifyLocal(bundle: base, deep: false), byPin = try verifier.verifyLocal(bundle: base, pin: partial, deep: false)
        #expect(byPath.pin == byPin.pin && byPath.pin.restoreBuild == "26C62" && byPath.pin.buildConfigSHA256 != nil)
        let resources = Resources(cpuCores: 4, memoryMiB: 6144)
        #expect(try Planner.plan(name: "demo", base: byPath, baseResources: resources).digest == (try Planner.plan(name: "demo", base: byPin, baseResources: resources).digest))
    }
    @Test func forwardsOfEveryAdapterAreSeenAndOnlyTheLoopbackOneIsLeft() throws {
        let dir = try Fixture.temporary()
        let plist: [String: Any] = ["Backend": "QEMU", "Network": [["Mode": "Emulated", "MacAddress": "02:00:00:00:00:01"],
                                                                 ["Mode": "Emulated", "MacAddress": "02:00:00:00:00:02", "PortForward": [["HostAddress": "", "HostPort": 8080, "GuestPort": 8080]]]]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: dir.appendingPathComponent("config.plist"))
        var config = try BundleConfig(bundle: dir)
        #expect(config.forwards == [BundleConfig.Forward(hostAddress: "", hostPort: 8080, guestPort: 8080)])       // on the second adapter
        try config.setLoopbackSSHForward(hostPort: 2200)
        #expect(config.forwards == [BundleConfig.Forward(hostAddress: "127.0.0.1", hostPort: 2200, guestPort: 22)])
    }
    @Test func aRegistryFileIsPublishedCompleteAndNeverReplaced() throws {
        let dir = try Fixture.temporary(), registry = FileIdentityRegistry(directory: dir.appendingPathComponent("ids"))
        let first = try Identities.generate(name: "demo", guest: .ubuntu, adapters: 1, takenPorts: []), second = try Identities.generate(name: "demo", guest: .ubuntu, adapters: 1, takenPorts: [])
        #expect(try registry.reserveOrLoad("demo", candidate: first) == first)
        #expect(try registry.reserveOrLoad("demo", candidate: second) == first)        // the first attempt's identity
        #expect(try FileManager.default.contentsOfDirectory(atPath: registry.directory.path) == ["demo.json"])    // nothing of the second is left
        #expect(try registry.bindings() == [first])
        try registry.release("demo"); try registry.release("demo")
        #expect(try registry.bindings().isEmpty)
    }
    @Test func aChangedBundleFailsTheDeepCheckOnly() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), verifier = ArtifactVerifier(runner: SystemRunner())
        let disk = base.appendingPathComponent("Data/D.img")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: disk.path)
        try Data([9]).write(to: disk)
        #expect(Shared.kind { _ = try verifier.verifyLocal(bundle: base, deep: false) } == nil)
        #expect(Shared.kind { _ = try verifier.verifyLocal(bundle: base) } == .digestMismatch)
    }
}

@Suite struct InstancesWithAnApplication {
    struct Setup {
        let dir: URL, vm = FakeUTM(), guest = Shared.Guest(), m: CopyManager, base: VerifiedBase, echo: ApplicationRecipe, folder: URL
        init() throws {
            dir = try Fixture.temporary()
            m = CopyManager(runner: guest.runner, vm: vm, data: DataRoot(dir.appendingPathComponent("data")))
            m.sleep = { _ in }
            base = try ArtifactVerifier(runner: SystemRunner()).verifyLocal(bundle: try Fixture.sealedBase(in: dir))
            let catalog = try Shared.catalog()
            echo = try catalog.application(os: .macos, id: "echo/1.0-r1"); folder = catalog.folder(of: echo)!
        }
        func create(_ name: String, settings: [String: String] = [:], cores: Int = 2) throws -> CopyRecord {
            let plan = try Planner.plan(name: name, base: base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), application: echo, settings: settings,
                                        resources: Resources(cpuCores: cores, memoryMiB: 8192), hostCores: 8, hostMemoryMiB: 16384)
            let r = try m.create(plan: plan, base: base)
            try m.keepApplication(name, from: folder)
            vm.addressesByID[r.id] = ["192.0.2.9"]
            guest.instance = (r.instanceID, name)
            guest.onShutdown = { [vm] in vm.machines[r.id]?.status = "stopped" }
            return r
        }
    }
    @Test func theInstanceGetsItsOwnResourcesAndTheBaseKeepsIts() throws {
        let s = try Setup(), r = try s.create("demo")
        let made = try BundleConfig(bundle: try s.vm.registeredBundle(r.id))
        #expect(made.cpuCores == 2 && made.memoryMiB == 8192 && r.plan?.resources == Resources(cpuCores: 2, memoryMiB: 8192))
        #expect(try BundleConfig(bundle: s.base.bundleURL).cpuCores == 4)
        #expect(r.kind == .macos && r.sshPort == nil && made.forwards.isEmpty)
    }
    @Test func theRecipeAndItsEnvironmentAreHandedToTheGuestAndNothingElse() throws {
        let s = try Setup()
        _ = try s.create("demo", settings: ["ECHO_PORT": "9000"])
        let started = try s.m.start("demo", waitSeconds: 5)
        #expect(started.firstBoot && started.application == "applied" && started.address == "192.0.2.9" && started.port == 22)
        // The declaration and the environment file travel; the example file stays on the Mac.
        #expect(s.guest.copied == ["mise.toml -> vmuser@192.0.2.9:.local/share/utm-cli/application/mise.toml", "application.env -> vmuser@192.0.2.9:.local/share/utm-cli/application/.env"])
        #expect(s.guest.commands.contains { $0.contains("utm-app-select .local/share/utm-cli/application --env-file .local/share/utm-cli/application.env") })
        let env = try String(contentsOf: s.m.directory("demo").appendingPathComponent("application.env"), encoding: .utf8)
        #expect(env.contains("ECHO_PORT=9000") && env.contains("ECHO_TEXT=hello") && env.contains("# Port on the VM's loopback address."))
        // A second start hands nothing over again: the guest starts its selection itself.
        let before = s.guest.copied.count
        let again = try s.m.start("demo", waitSeconds: 5)
        #expect(again.alreadyRunning && again.application == "unchanged; the guest starts it at login" && s.guest.copied.count == before)
    }
    @Test func aStartCanLeaveTheApplicationForLater() throws {
        let s = try Setup()
        _ = try s.create("demo")
        let first = try s.m.start("demo", waitSeconds: 5, application: false)
        #expect(first.application?.hasPrefix("not handed to the guest") == true && s.guest.copied.isEmpty)
        #expect(try s.m.diagnose("demo").result("service")?.outcome == .failed)             // selected, not yet handed over
        #expect(try s.m.start("demo", waitSeconds: 5).application == "applied")
    }
    @Test func anApplicationThatDoesNotStartIsAGuestFailureAndTheInstanceStaysUp() throws {
        let s = try Setup(), r = try s.create("demo")
        s.guest.answers = [("utm-app-select", ProcessResult(status: 1, stderr: "MODEL_PATH is not a file"))]
        do { _ = try s.m.start("demo", waitSeconds: 5); Issue.record("a failed application was reported as started") }
        catch let e as UTMError { #expect(e.message.contains("runs and answers on SSH") && e.message.contains("MODEL_PATH is not a file")) }
        #expect(s.vm.machines[r.id]?.status == "started")
        #expect(try s.m.load("demo").applied == nil)
    }
    @Test func aChangedFileOfTheKeptRecipeIsNotHandedOver() throws {
        let s = try Setup()
        _ = try s.create("demo")
        try "tampered".write(to: s.m.directory("demo").appendingPathComponent("application/mise.toml"), atomically: true, encoding: .utf8)
        #expect(Shared.kind { _ = try s.m.start("demo", waitSeconds: 5) } == .digestMismatch)
        #expect(s.guest.copied.isEmpty)
    }
    @Test func anUnfinishedCreationIsNotFinishedWithOtherSettings() throws {
        let s = try Setup()
        s.m.checkpoint = { if $0 == "planned" { throw CopyManager.Interruption() } }
        #expect(throws: CopyManager.Interruption.self) { _ = try s.create("demo", settings: ["ECHO_TEXT": "first"]) }
        s.m.checkpoint = { _ in }
        #expect(Shared.kind { _ = try s.create("demo", settings: ["ECHO_TEXT": "second"]) } == .conflictingInputs)
        #expect(try s.create("demo", settings: ["ECHO_TEXT": "first"]).plan?.settings == ["ECHO_TEXT": "first"])
    }
    @Test func aHandOverThatFailsIsNotRememberedAsDone() throws {
        let s = try Setup()
        _ = try s.create("demo")
        s.guest.answers = [("utm-app-select", ProcessResult(status: 1, stderr: "install failed"))]
        #expect(Shared.kind { _ = try s.m.start("demo", waitSeconds: 5) } != nil)
        #expect(try s.m.load("demo").applied == nil)
        // The instance stays up for diagnosis, and the next start hands the files over again.
        #expect(s.vm.machines.values.first?.status == "started")
        s.guest.answers = []
        let before = s.guest.copied.count
        #expect(try s.m.start("demo", waitSeconds: 5).application == "applied")
        #expect(s.guest.copied.count == before + 2)
    }
    @Test func aProbeThatNeverReachedTheGuestIsUntested() throws {
        let s = try Setup()
        _ = try s.create("demo")
        _ = try s.m.start("demo", waitSeconds: 5)
        s.guest.answers = [("mktemp", ProcessResult(status: 255, stderr: "Connection closed")), ("launchctl print", ProcessResult(status: 255, stderr: "Connection closed"))]
        let seen = try s.m.diagnose("demo")
        #expect(seen.result("storage")?.outcome == .untested && seen.result("service")?.outcome == .untested)
        #expect(seen.result("ssh")?.outcome == .passed)
        // A probe that was made and came out wrong still fails.
        s.guest.answers = [("mktemp", ProcessResult(status: 1, stderr: "Read-only file system"))]
        #expect(try s.m.diagnose("demo").result("storage")?.outcome == .failed)
    }
    @Test func aMacOSGuestIsAskedToShutDownWithItsOwnersRights() throws {
        let s = try Setup(), r = try s.create("demo")
        _ = try s.m.start("demo", waitSeconds: 5)
        guard case .shutDownOverSSH = try s.m.stop("demo") else { Issue.record("not reported as shut down by the guest"); return }
        let asked = try #require(s.guest.commands.last { $0.contains("shutdown") })
        #expect(asked.contains("sudo -n /sbin/shutdown -h now") && asked.contains("sudo -S -p '' /sbin/shutdown -h now < /var/db/utm-base/credential"))
        #expect(s.vm.stopRequests.isEmpty && s.vm.machines[r.id]?.status == "stopped")
    }
    @Test func aGuestThatBootedAsAnotherInstanceIsNotAccepted() throws {
        let s = try Setup()
        _ = try s.create("demo")
        s.guest.instance = (UUID().uuidString.lowercased(), "demo")
        #expect(Shared.kind { _ = try s.m.start("demo", waitSeconds: 5) } == .identityConflict)
        #expect(try s.m.load("demo").firstBoot == nil)
    }
}

@Suite struct Benchmarks {
    @Test func onlyNumbersAreMeasurements() {
        let answer = Data(#"{"content":"x","timings":{"prompt_n":512,"prompt_per_second":955.8,"cached":false,"note":"text"},"other":{"a":1}}"#.utf8)
        #expect(CopyManager.numbers(in: answer, key: "timings") == ["prompt_n": 512, "prompt_per_second": 955.8])
        #expect(CopyManager.numbers(in: answer, key: nil).isEmpty && CopyManager.numbers(in: answer, key: "absent").isEmpty && CopyManager.numbers(in: Data("not json".utf8), key: "timings").isEmpty)
    }
    @Test func theMedianAndTheGPUReading() {
        #expect(Statistics.median([3, 1, 2]) == 2 && Statistics.median([4, 1, 2, 3]) == 2.5 && Statistics.median([]) == nil)
        #expect(GPUSampler.parse(#""PerformanceStatistics" = {"Device Utilization %"=87,"Renderer Utilization %"=80}"#) == 87)
        #expect(GPUSampler.parse("no such key") == nil)
    }
    @Test func aRunIsRecordedWithItsWorkloadAndAFailedRequestIsAFailureNotAnotherWorkload() throws {
        let s = try InstancesWithAnApplication.Setup()
        _ = try s.create("demo")
        _ = try s.m.start("demo", waitSeconds: 5)
        var served = 0
        s.guest.answers = [
            ("curl", ProcessResult(status: 0, stdout: "")),     // replaced below for each request
            ("shasum -a 256", ProcessResult(status: 0, stdout: String(repeating: "a", count: 64) + "\n")),
            ("utm-base-app.log", ProcessResult(status: 0, stdout: "load_tensors: offloaded 25/25 layers to GPU\nother line\n")),
        ]
        let guest = s.guest
        s.guest.runner.handler = { [original = s.guest.runner.handler] exe, args in
            if exe == "/usr/sbin/ioreg" { return ProcessResult(status: 0, stdout: "\"Device Utilization %\"=90") }
            if exe == "/usr/bin/ssh", let c = args.last, c.hasPrefix("curl -sS -m 30 ") {
                served += 1
                guest.commands.append(c)
                let status = served == 4 ? 500 : 200
                return ProcessResult(status: 0, stdout: "{\"timings\":{\"predicted_per_second\":\(60 + served),\"predicted_n\":256}}\n\(status) 1.\(served)")
            }
            return original(exe, args)
        }
        var request = BenchmarkRequest(url: "http://127.0.0.1:8080/completion", body: Data(#"{"prompt":"x"}"#.utf8))
        request.metrics = "timings"; request.timeoutSeconds = 30; request.warmRuns = 5
        request.evidence = ["offloaded [0-9]+/[0-9]+ layers", "never appears"]; request.artifacts = ["/Users/vmuser/models/model.gguf"]
        let out = s.dir.appendingPathComponent("answers")
        let report = try s.m.benchmark("demo", request: request, responses: out)
        #expect(report.runs.map(\.phase) == ["cold", "warm", "warm", "warm", "warm", "warm"] && report.runs.map(\.httpStatus) == [200, 200, 200, 500, 200, 200])
        // The medians are over the warm runs that were answered: 62, 63, 65, 66.
        #expect(report.warmMedians["predicted_per_second"] == 64 && report.warmMedians["predicted_n"] == 256)
        #expect(report.workload.requestSHA256 == Digest.sha256(request.body) && report.workload.application == "echo/1.0-r1" && report.workload.offeredBackend == "metal-shim")
        #expect(report.workload.artifacts == ["/Users/vmuser/models/model.gguf": String(repeating: "a", count: 64)])
        #expect(report.evidence["offloaded [0-9]+/[0-9]+ layers"] == ["load_tensors: offloaded 25/25 layers to GPU"])
        #expect(report.failures == ["warm request 3 was answered with HTTP 500", "no line of the application log matches never appears"])
        #expect(report.gpu?.mean == 90)
        #expect(FileManager.default.fileExists(atPath: out.appendingPathComponent("warm-5.json").path) && FileManager.default.fileExists(atPath: out.appendingPathComponent("report.json").path))
        // The instance's status now carries the benchmark as a check of its own, failed because a request failed.
        #expect(try s.m.diagnose("demo").result("benchmark")?.outcome == .failed)
        #expect(Shared.kind { _ = try s.m.benchmark("nobody", request: request) } != nil)
        // A pattern that cannot be read is refused before a single request is sent.
        let sent = served
        request.evidence = ["["]
        #expect(Shared.kind { _ = try s.m.benchmark("demo", request: request) } == .invalidInput)
        #expect(served == sent)
        // A log that cannot be read gives no evidence, whatever the pattern; an unreadable GPU is said.
        request.evidence = [".*"]
        s.guest.answers.removeAll { $0.0 == "utm-base-app.log" }
        s.guest.answers.append(("utm-base-app.log", ProcessResult(status: 1, stderr: "cat: No such file or directory")))
        let noLog = try s.m.benchmark("demo", request: request)
        #expect(noLog.evidence.isEmpty && noLog.failures.contains { $0.hasPrefix("the application log could not be read") })
    }
}

@Suite struct ObservedBackends {
    /// Excerpts of real server logs, one for each way a workload ran: Tests/fixtures/backend.
    static func log(_ name: String) throws -> [String] {
        try String(contentsOf: Shared.fixtures.appendingPathComponent("backend/\(name).log"), encoding: .utf8).split(separator: "\n").map(String.init)
    }
    static func seen(_ guest: GuestKind, _ file: String, served: Bool? = true, shim: Bool? = nil, gpu: Double?) throws -> ObservedBackend {
        ObservedBackend.classify(BackendEvidence(guest: guest, servedByApplication: served, shimLoaded: shim, log: try log(file), gpuMean: gpu))
    }
    @Test func theFourWaysAWorkloadRanAreToldApart() throws {
        #expect(try Self.seen(.macos, "macos-shim", shim: true, gpu: 94).observed == "metal-shim")
        #expect(try Self.seen(.macos, "macos-stock", shim: false, gpu: 26).observed == "metal")
        #expect(try Self.seen(.macos, "macos-cpu", shim: false, gpu: 12).observed == "cpu")
        #expect(try Self.seen(.ubuntu, "ubuntu-venus", gpu: 97).observed == "vulkan-venus")
        // The guest's kind does not decide it: a macOS guest that offers the shim ran this one on its CPU,
        // whether or not the shim was loaded into the process.
        #expect(try Self.seen(.macos, "macos-cpu", shim: true, gpu: 90).observed == "cpu")
        // The basis names what was seen.
        let shim = try Self.seen(.macos, "macos-shim", shim: true, gpu: 94)
        #expect(shim.basis.contains { $0.contains("offloaded 25/25 layers") } && shim.basis.contains { $0.contains("MTL0_Mapped model buffer size") } && shim.basis.contains { $0.contains("94% busy") })
        #expect(try Self.seen(.macos, "macos-stock", shim: false, gpu: 26).basis.contains { $0.contains("CPU_REPACK model buffer size") })
    }
    @Test func withoutEnoughEvidenceTheBackendIsUnverified() throws {
        // The measured address is served by something else, or nobody could say: the log is not about this workload.
        #expect(try Self.seen(.macos, "macos-shim", served: false, shim: true, gpu: 94).observed == "unverified")
        #expect(try Self.seen(.macos, "macos-shim", served: nil, shim: true, gpu: 94).observed == "unverified")
        // A Metal device and no word on the shim; the shim and an idle GPU; the shim and no GPU reading.
        #expect(try Self.seen(.macos, "macos-shim", shim: nil, gpu: 94).observed == "unverified")
        #expect(try Self.seen(.macos, "macos-shim", shim: true, gpu: 4).observed == "unverified")
        #expect(try Self.seen(.macos, "macos-shim", shim: true, gpu: nil).observed == "unverified")
        #expect(try Self.seen(.ubuntu, "ubuntu-venus", gpu: nil).observed == "unverified")
        #expect(try Self.seen(.ubuntu, "ubuntu-venus", gpu: 3).observed == "unverified")
        // Stock Metal needs the same GPU observation as the other GPU paths.
        #expect(try Self.seen(.macos, "macos-stock", shim: false, gpu: nil).observed == "unverified")
        #expect(try Self.seen(.macos, "macos-stock", shim: false, gpu: 0).observed == "unverified")
        // A log of the other guest's device, and a log that says nothing about placement.
        #expect(try Self.seen(.ubuntu, "macos-shim", gpu: 94).observed == "unverified")
        #expect(try Self.seen(.macos, "ubuntu-venus", shim: true, gpu: 94).observed == "unverified")
        #expect(ObservedBackend.classify(BackendEvidence(guest: .macos, servedByApplication: true, shimLoaded: true, log: ["server is listening"], gpuMean: 94)).observed == "unverified")
        // Every unverified answer says why.
        #expect(try Self.seen(.macos, "macos-shim", served: false, shim: true, gpu: 94).basis.last?.hasPrefix("not verified: ") == true)
        // The last start in a log counts, not an earlier one.
        let restarted = try Self.log("macos-shim") + (try Self.log("macos-cpu"))
        #expect(ObservedBackend.classify(BackendEvidence(guest: .macos, servedByApplication: true, shimLoaded: true, log: restarted, gpuMean: 94)).observed == "cpu")
    }
    @Test func aBenchmarkReportsWhatItSawNotWhatTheGuestOffers() throws {
        let s = try InstancesWithAnApplication.Setup()
        _ = try s.create("demo")
        _ = try s.m.start("demo", waitSeconds: 5)
        var serving = "application=yes shim=yes"
        var startedAt = "Fri_Dec_25_23:00:00_2026"
        let shimLog = "[start] $ exec utm-metal-shim run llama-server\n" + (try Self.log("macos-shim").joined(separator: "\n")) + "\n"
        let original = s.guest.runner.handler
        s.guest.runner.handler = { exe, args in
            if exe == "/usr/sbin/ioreg" { return ProcessResult(status: 0, stdout: "\"Device Utilization %\"=93") }
            if exe == "/usr/bin/ssh", let c = args.last {
                if c.hasPrefix("curl -sS -m 30 ") { return ProcessResult(status: 0, stdout: "{\"timings\":{\"predicted_per_second\":60}}\n200 1.0") }
                if c.contains("lsof -nP -iTCP:8081") { return ProcessResult(status: 0, stdout: serving.isEmpty ? "" : "p772\nf3\ntIPv4\nn127.0.0.1:8081\n") }
                if c.hasPrefix("l=772;") { return ProcessResult(status: 0, stdout: serving + " startcommand=no started=\(startedAt)\n") }
                if c.contains("utm-base-app.log") { return ProcessResult(status: 0, stdout: shimLog) }
            }
            return original(exe, args)
        }
        var request = BenchmarkRequest(url: "http://127.0.0.1:8081/completion", body: Data("{}".utf8))
        request.metrics = "timings"; request.timeoutSeconds = 30; request.warmRuns = 1
        let shim = try s.m.benchmark("demo", request: request)
        #expect(shim.backend.observed == "metal-shim" && shim.workload.offeredBackend == "metal-shim")
        // The same guest, the same log, but another process answers on that port: a server started by hand.
        serving = "application=no shim=no"
        let byHand = try s.m.benchmark("demo", request: request)
        #expect(byHand.backend.observed == "unverified" && byHand.workload.offeredBackend == "metal-shim")
        // The application's own process without the shim: stock Metal, though the guest offers the shim.
        serving = "application=yes shim=no"
        #expect(try s.m.benchmark("demo", request: request).backend.observed == "metal")
        // Nobody could be asked.
        serving = ""
        #expect(try s.m.benchmark("demo", request: request).backend.observed == "unverified")
        // The server is replaced while it is measured: the log found afterwards is not the measured server's.
        serving = "application=yes shim=yes"
        var lookups = 0
        let stable = s.guest.runner.handler
        s.guest.runner.handler = { exe, args in
            if exe == "/usr/bin/ssh", let c = args.last, c.hasPrefix("l=772;") { lookups += 1; startedAt = lookups == 1 ? "Fri_Dec_25_23:00:00_2026" : "Fri_Dec_25_23:09:00_2026" }
            return stable(exe, args)
        }
        let replaced = try s.m.benchmark("demo", request: request)
        #expect(replaced.backend.observed == "unverified" && replaced.backend.basis.last?.contains("changed during the measurement") == true)
        s.guest.runner.handler = stable; startedAt = "Fri_Dec_25_23:00:00_2026"
        #expect(try s.m.benchmark("demo", request: request).backend.observed == "metal-shim")
        // Replaced between the lookup after the requests and the reading of its log: the third lookup differs.
        lookups = 0
        s.guest.runner.handler = { exe, args in
            if exe == "/usr/bin/ssh", let c = args.last, c.hasPrefix("l=772;") { lookups += 1; startedAt = lookups <= 2 ? "Fri_Dec_25_23:00:00_2026" : "Fri_Dec_25_23:11:00_2026" }
            return stable(exe, args)
        }
        let late = try s.m.benchmark("demo", request: request)
        #expect(lookups == 3 && late.backend.observed == "unverified" && late.backend.basis.last?.contains("changed while its log was read") == true)
        // The first lookup fails and the second succeeds: the server that answered was never identified.
        lookups = 0; startedAt = "Fri_Dec_25_23:00:00_2026"
        s.guest.runner.handler = { exe, args in
            if exe == "/usr/bin/ssh", let c = args.last, c.contains("lsof -nP -iTCP:8081") { lookups += 1; if lookups == 1 { return ProcessResult(status: 255, stderr: "Connection closed") } }
            return stable(exe, args)
        }
        let unidentified = try s.m.benchmark("demo", request: request)
        #expect(unidentified.backend.observed == "unverified" && unidentified.backend.basis.last?.contains("could not be identified before the measurement") == true)
        // The guest reports no start time for the serving process: in the second lookup only, and in every lookup.
        // Without an identity its log is not read and nothing is verified.
        for missingFrom in [2, 1] {
            lookups = 0
            // Every command the runner was asked to run is counted, before any handler answers it.
            func logReads() -> Int { s.guest.runner.calls.filter { $0.1.last?.contains("utm-base-app.log") == true }.count }
            let readsBefore = logReads()
            s.guest.runner.handler = { exe, args in
                if exe == "/usr/bin/ssh", let c = args.last, c.hasPrefix("l=772;") { lookups += 1; startedAt = lookups >= missingFrom ? "" : "Fri_Dec_25_23:00:00_2026" }
                return stable(exe, args)
            }
            let nameless = try s.m.benchmark("demo", request: request)
            #expect(nameless.backend.observed == "unverified", "missing from lookup \(missingFrom)")
            #expect(nameless.backend.basis.last?.contains("could not be read, so this run of it cannot be identified") == true || nameless.backend.basis.last?.contains("was not found after it") == true, "missing from lookup \(missingFrom): \(nameless.backend.basis.last ?? "")")
            #expect(logReads() == readsBefore, "missing from lookup \(missingFrom): the application log was read")
        }
        startedAt = "Fri_Dec_25_23:00:00_2026"
        // The same count does move when the log is read, so the assertion above can fail.
        s.guest.runner.handler = stable
        let counted = s.guest.runner.calls.filter { $0.1.last?.contains("utm-base-app.log") == true }.count
        #expect(try s.m.benchmark("demo", request: request).backend.observed == "metal-shim")
        #expect(s.guest.runner.calls.filter { $0.1.last?.contains("utm-base-app.log") == true }.count == counted + 1)
        // Nothing listened before and the application does afterwards: it appeared.
        lookups = 0
        s.guest.runner.handler = { exe, args in
            if exe == "/usr/bin/ssh", let c = args.last, c.contains("lsof -nP -iTCP:8081") { lookups += 1; if lookups == 1 { return ProcessResult(status: 1, stdout: "") } }
            return stable(exe, args)
        }
        #expect(try s.m.benchmark("demo", request: request).backend.basis.last?.contains("appeared during the measurement") == true)
        // A stable server that is not the application: the same process before and after, and the reason
        // stays that it is not the application, not that anything appeared or changed.
        s.guest.runner.handler = stable
        serving = "application=no shim=no"
        let foreign = try s.m.benchmark("demo", request: request)
        #expect(foreign.backend.observed == "unverified" && foreign.backend.basis.last?.contains("is not served by the instance's application") == true)
        serving = "application=yes shim=yes"
        // An address on another host is not the guest's to describe, whatever runs locally on that port.
        serving = "application=yes shim=yes"
        request.url = "http://other-host:8081/completion"
        let elsewhere = try s.m.benchmark("demo", request: request)
        #expect(elsewhere.backend.observed == "unverified" && elsewhere.backend.basis.last?.contains("not an address inside the guest") == true)
    }
    @Test func anUbuntuWorkloadIsReadFromTheContainerThatPublishesThePort() throws {
        // What the guest's commands print, line breaks included, as a real guest does.
        let dir = try Fixture.temporary(), vm = FakeUTM(), guest = Shared.Guest()
        let m = CopyManager(runner: guest.runner, vm: vm, data: DataRoot(dir.appendingPathComponent("data")))
        let record = CopyRecord(state: .ready, name: "demo", id: "X", screenSharing: false, base: "/b.utm", baseDigest: "d", mac: ["02:00:00:00:00:01"], machineIdentifier: "", plannedMachineIdentifier: nil,
                                instanceID: "i", baseIdentity: HardwareIdentity(uuid: "B", mac: ["02:00:00:00:00:02"], machineIdentifier: ""), created: "", address: nil, seedAttached: true, tunnel: nil,
                                guest: .ubuntu, sshPort: 2200)
        let session = GuestSSH(user: "ubuntu", host: "127.0.0.1", port: 2200, key: dir, knownHosts: dir, runner: guest.runner)
        let venus = try Self.log("ubuntu-venus").joined(separator: "\n") + "\n"
        let v4 = CopyManager.GuestEndpoint(address: .v4, port: 8080)
        guest.answers = [("docker ps --format", ProcessResult(status: 0, stdout: "84fa05beefb3|127.0.0.1:8080->8080/tcp|/home/ubuntu/.local/share/utm-cli/application\n")),
                         ("docker inspect -f", ProcessResult(status: 0, stdout: "2026-12-25T23:00:00.123456789Z\n")),
                         ("docker logs --since", ProcessResult(status: 0, stdout: venus))]
        let served = m.servingProcess(record, session: session, endpoint: v4)
        #expect(served.identity == "container 84fa05beefb3 started 2026-12-25T23:00:00.123456789Z")
        // Asked for the process only, no log is read.
        let logsRead = guest.commands.filter { $0.contains("docker logs") }.count
        let only = m.servingProcess(record, session: session, endpoint: v4, readLog: false)
        #expect(only.identity == served.identity && only.log == nil && guest.commands.filter { $0.contains("docker logs") }.count == logsRead)
        #expect(served.application == true && served.log?.contains { $0.contains("offloaded 25/25 layers") } == true)
        // Its own log since its current start, with both streams merged in the guest in the order written.
        #expect(guest.commands.contains { $0 == "docker logs --since 2026-12-25T23:00:00.123456789Z 84fa05beefb3 2>&1" })
        // No start time for the container: it is not identified, and its log is not read.
        let venusReads = guest.commands.filter { $0.contains("docker logs") }.count
        guest.answers[1] = ("docker inspect -f", ProcessResult(status: 0, stdout: "\n"))
        let nameless = m.servingProcess(record, session: session, endpoint: v4)
        #expect(nameless.application == nil && nameless.identity == nil && nameless.log == nil && nameless.unknown?.contains("the start time of container 84fa05beefb3 could not be read") == true)
        guest.answers[1] = ("docker inspect -f", ProcessResult(status: 1, stderr: "Error: No such object"))
        #expect(m.servingProcess(record, session: session, endpoint: v4).unknown?.contains("could not be read") == true)
        #expect(guest.commands.filter { $0.contains("docker logs") }.count == venusReads)
        // A container of another project on that port, and no container at all.
        guest.answers = [("docker ps --format", ProcessResult(status: 0, stdout: "0123456789ab|127.0.0.1:8080->8080/tcp|/home/ubuntu/other\n"))]
        #expect(m.servingProcess(record, session: session, endpoint: v4).application == false)
        guest.answers = [("docker ps --format", ProcessResult(status: 0, stdout: "\n"))]
        #expect(m.servingProcess(record, session: session, endpoint: v4).application == false)
        guest.answers = [("docker ps --format", ProcessResult(status: 255, stderr: "Connection closed"))]
        #expect(m.servingProcess(record, session: session, endpoint: v4).application == nil)
    }
    static let project = "/home/ubuntu/.local/share/utm-cli/application"
    static func on(_ address: CopyManager.GuestEndpoint.Loopback, _ port: Int, _ listing: String) -> CopyManager.Publisher {
        CopyManager.publisher(of: CopyManager.GuestEndpoint(address: address, port: port), in: listing)
    }
    @Test func theGuestsSideOfABindingDecidesWhichContainerServesAPort() {
        // A main service on the guest's 8080 that listens on 8000 inside, and a sidecar on the guest's 8081 that listens on 8080 inside.
        let listing = "aaaaaaaaaaaa|127.0.0.1:8081->8080/tcp|\(Self.project)\nbbbbbbbbbbbb|127.0.0.1:8080->8000/tcp, 9000/tcp|\(Self.project)\n"
        #expect(Self.on(.v4, 8080, listing) == .one(id: "bbbbbbbbbbbb", project: Self.project))
        #expect(Self.on(.v4, 8081, listing) == .one(id: "aaaaaaaaaaaa", project: Self.project))
        // The port inside a container, an exposed port without a binding, and a port that only ends alike do not match.
        #expect(Self.on(.v4, 8000, listing) == .none && Self.on(.v4, 9000, listing) == .none && Self.on(.v4, 80, listing) == .none)
        // One container bound on every address of both families is one container, whichever address is asked.
        let everywhere = "cccccccccccc|0.0.0.0:8080->80/tcp, [::]:8080->80/tcp|/x\n"
        for address in [CopyManager.GuestEndpoint.Loopback.v4, .v6, .either] { #expect(Self.on(address, 8080, everywhere) == .one(id: "cccccccccccc", project: "/x")) }
        // A published range of ports.
        #expect(Self.on(.v4, 8005, "dddddddddddd|0.0.0.0:8000-8010->8000-8010/tcp|/x\n") == .one(id: "dddddddddddd", project: "/x"))
        #expect(Self.on(.v4, 8011, "dddddddddddd|0.0.0.0:8000-8010->8000-8010/tcp|/x\n") == .none)
        #expect(Self.on(.v4, 8080, "") == .none)
    }
    @Test func aUDPBindingOnTheSamePortIsNotTheTCPEndpoint() {
        // A UDP service and a TCP service publish the same port number: only the TCP one answers an HTTP request.
        let listing = "udpudpudpudp|127.0.0.1:8080->8080/udp|\(Self.project)\ntcptcptcptcp|127.0.0.1:8080->8000/tcp|\(Self.project)\n"
        #expect(Self.on(.v4, 8080, listing) == .one(id: "tcptcptcptcp", project: Self.project))
        // Listed the other way round, the answer is the same: the order of the listing decides nothing.
        #expect(Self.on(.v4, 8080, listing.split(separator: "\n").reversed().joined(separator: "\n")) == .one(id: "tcptcptcptcp", project: Self.project))
        // UDP alone is no TCP endpoint at all, and one container with both protocols on the port is that container.
        #expect(Self.on(.v4, 8080, "udpudpudpudp|127.0.0.1:8080->8080/udp|\(Self.project)\n") == .none)
        #expect(Self.on(.v4, 8080, "bothbothboth|127.0.0.1:8080->8080/udp, 127.0.0.1:8080->8080/tcp|\(Self.project)\n") == .one(id: "bothbothboth", project: Self.project))
    }
    @Test func theBindingAddressDecidesWhichContainerAnAddressReaches() {
        // The same TCP port published by three containers on three addresses of the guest.
        let listing = "loop4loop4lo|127.0.0.1:8080->8000/tcp|\(Self.project)\nloop6loop6lo|[::1]:8080->8000/tcp|/other\nlanlanlanlan|192.0.2.10:8080->8000/tcp|/lan\n"
        #expect(Self.on(.v4, 8080, listing) == .one(id: "loop4loop4lo", project: Self.project))
        #expect(Self.on(.v6, 8080, listing) == .one(id: "loop6loop6lo", project: "/other"))
        // "localhost" can mean either loopback address, and two different containers answer on them: no answer.
        #expect(Self.on(.either, 8080, listing) == .ambiguous(["loop4loop4lo", "loop6loop6lo"]))
        // A binding to another address of the guest is never what a loopback request reaches.
        #expect(Self.on(.v4, 8080, "lanlanlanlan|192.0.2.10:8080->8000/tcp|/lan\n") == .none)
        #expect(Self.on(.v6, 8080, "loop4loop4lo|127.0.0.1:8080->8000/tcp|/x\n") == .none && Self.on(.v4, 8080, "anyv6anyv6an|[::]:8080->8000/tcp|/x\n") == .none)
        // Another address of the loopback network is another endpoint: it is neither chosen nor a second candidate.
        #expect(Self.on(.v4, 8080, "otherloopxxx|127.0.0.2:8080->8000/tcp|\(Self.project)\n") == .none)
        #expect(Self.on(.either, 8080, "otherloopxxx|127.0.0.2:8080->8000/tcp|\(Self.project)\n") == .none)
        #expect(Self.on(.v4, 8080, "otherloopxxx|127.0.0.2:8080->9000/tcp|/other\nloop4loop4lo|127.0.0.1:8080->8000/tcp|\(Self.project)\n") == .one(id: "loop4loop4lo", project: Self.project))
        #expect(Self.on(.v4, 8080, "far127far127|127.1.2.3:8080->8000/tcp|/x\nnot127not127|12.7.0.0:8080->8000/tcp|/y\n") == .none)
        // Two containers that both count for one address are ambiguous too, however that came about.
        #expect(Self.on(.v4, 8080, "oneoneoneone|127.0.0.1:8080->8000/tcp|/a\ntwotwotwotwo|0.0.0.0:8080->9000/tcp|/b\n") == .ambiguous(["oneoneoneone", "twotwotwotwo"]))
    }
    @Test func anAmbiguousEndpointIsUnverifiedAndNoLogIsRead() throws {
        let dir = try Fixture.temporary(), vm = FakeUTM(), guest = Shared.Guest()
        let m = CopyManager(runner: guest.runner, vm: vm, data: DataRoot(dir.appendingPathComponent("data")))
        let record = CopyRecord(state: .ready, name: "demo", id: "X", screenSharing: false, base: "/b.utm", baseDigest: "d", mac: ["02:00:00:00:00:01"], machineIdentifier: "", plannedMachineIdentifier: nil,
                                instanceID: "i", baseIdentity: HardwareIdentity(uuid: "B", mac: ["02:00:00:00:00:02"], machineIdentifier: ""), created: "", address: nil, seedAttached: true, tunnel: nil,
                                guest: .ubuntu, sshPort: 2200)
        let session = GuestSSH(user: "ubuntu", host: "127.0.0.1", port: 2200, key: dir, knownHosts: dir, runner: guest.runner)
        // The application on the IPv4 loopback address with the GPU, another project's container on the IPv6 one.
        guest.answers = [("docker ps --format", ProcessResult(status: 0, stdout: "aaaaaaaaaaaa|127.0.0.1:8080->8080/tcp|\(Self.project)\nbbbbbbbbbbbb|[::1]:8080->8080/tcp|/home/ubuntu/other\n")),
                         ("docker inspect -f", ProcessResult(status: 0, stdout: "2026-12-25T23:00:00.123456789Z\n")),
                         ("docker logs --since", ProcessResult(status: 0, stdout: try Self.log("ubuntu-venus").joined(separator: "\n") + "\n"))]
        let byName = m.servingProcess(record, session: session, endpoint: try #require(CopyManager.guestLocal("http://localhost:8080/completion")))
        #expect(byName.application == nil && byName.log == nil && byName.unknown?.contains("more than one container publishes TCP port 8080") == true)
        #expect(!guest.commands.contains { $0.contains("docker logs") })
        let seen = ObservedBackend.classify(BackendEvidence(guest: .ubuntu, servedByApplication: byName.application, log: byName.log ?? [], gpuMean: 97, servingUnknown: byName.unknown))
        #expect(seen.observed == "unverified" && seen.basis.last?.contains("aaaaaaaaaaaa, bbbbbbbbbbbb") == true)
        // Asked by its exact address, the same guest gives one answer each way.
        let v4 = m.servingProcess(record, session: session, endpoint: try #require(CopyManager.guestLocal("http://127.0.0.1:8080/completion")))
        #expect(v4.application == true && v4.log?.contains { $0.contains("offloaded 25/25 layers") } == true)
        #expect(m.servingProcess(record, session: session, endpoint: try #require(CopyManager.guestLocal("http://[::1]:8080/completion"))).application == false)
    }
    static func listening(_ address: CopyManager.GuestEndpoint.Loopback, _ port: Int, _ listing: String) -> CopyManager.Listener {
        CopyManager.listener(of: CopyManager.GuestEndpoint(address: address, port: port), in: listing)
    }
    @Test func aMacOSListenerIsMatchedByItsAddressAndPort() {
        // What a real guest prints for the application's server.
        let real = "p772\nf3\ntIPv4\nn127.0.0.1:8080\n"
        #expect(Self.listening(.v4, 8080, real) == .one(772) && Self.listening(.either, 8080, real) == .one(772))
        #expect(Self.listening(.v6, 8080, real) == .none && Self.listening(.v4, 8081, real) == .none && Self.listening(.v4, 8080, "") == .none)
        // Two processes on the same port and different addresses: each address reaches its own process, and
        // the first one listed is not simply taken.
        let two = "p900\nf4\ntIPv4\nn127.0.0.2:8080\np772\nf3\ntIPv4\nn127.0.0.1:8080\np650\nf7\ntIPv6\nn[::1]:8080\n"
        #expect(Self.listening(.v4, 8080, two) == .one(772))
        #expect(Self.listening(.v6, 8080, two) == .one(650))
        // "localhost" can mean either loopback address, and two different processes answer on them: no answer.
        #expect(Self.listening(.either, 8080, two) == .ambiguous([772, 650]))
        // Another loopback address or another address of the guest is another endpoint.
        #expect(Self.listening(.v4, 8080, "p900\nf4\ntIPv4\nn127.0.0.2:8080\n") == .none)
        #expect(Self.listening(.v4, 8080, "p901\nf4\ntIPv4\nn192.0.2.10:8080\n") == .none)
        // Every address of the family reaches the loopback address of that family, and of that family only.
        #expect(Self.listening(.v4, 8080, "p10\nf4\ntIPv4\nn*:8080\n") == .one(10) && Self.listening(.v6, 8080, "p10\nf4\ntIPv4\nn*:8080\n") == .none)
        #expect(Self.listening(.v6, 8080, "p11\nf5\ntIPv6\nn*:8080\n") == .one(11))
        // An IPv6 socket on every address may answer IPv4 too, which the listing cannot show: undecided, not none,
        // unless a socket that certainly fits is there as well.
        #expect(Self.listening(.v4, 8080, "p11\nf5\ntIPv6\nn*:8080\n") == .undecided([11]))
        #expect(Self.listening(.v4, 8080, "p11\nf5\ntIPv6\nn*:8080\np772\nf3\ntIPv4\nn127.0.0.1:8080\n") == .one(772))
        #expect(Self.listening(.v4, 8080, "p11\nf5\ntIPv6\nn[::1]:8080\n") == .none)
        // One process with a socket for each family is one process; a port that only ends alike does not match.
        #expect(Self.listening(.either, 8080, "p12\nf4\ntIPv4\nn*:8080\nf5\ntIPv6\nn*:8080\n") == .one(12))
        #expect(Self.listening(.v4, 80, real) == .none && Self.listening(.v4, 18080, real) == .none)
        // Two processes that both count for one address are ambiguous, for example workers sharing a socket.
        #expect(Self.listening(.v4, 8080, "p20\nf3\ntIPv4\nn127.0.0.1:8080\np21\nf3\ntIPv4\nn127.0.0.1:8080\n") == .ambiguous([20, 21]))
        #expect(Self.listening(.v4, 8080, "p30\nf3\ntIPv4\nn127.0.0.1:8080\np31\nf4\ntIPv4\nn*:8080\n") == .ambiguous([30, 31]))
    }
    @Test func aMacOSWorkloadIsReadFromTheProcessThatListensOnTheMeasuredAddress() throws {
        let dir = try Fixture.temporary(), vm = FakeUTM(), guest = Shared.Guest()
        let m = CopyManager(runner: guest.runner, vm: vm, data: DataRoot(dir.appendingPathComponent("data")))
        let record = CopyRecord(state: .ready, name: "demo", id: "X", screenSharing: false, base: "/b.utm", baseDigest: "d", mac: ["02:00:00:00:00:01"], machineIdentifier: "m", plannedMachineIdentifier: nil,
                                instanceID: "i", baseIdentity: HardwareIdentity(uuid: "B", mac: ["02:00:00:00:00:02"], machineIdentifier: "n"), created: "", address: "192.0.2.9", seedAttached: true, tunnel: nil,
                                guest: .macos)
        let session = GuestSSH(user: "vmuser", host: "192.0.2.9", key: dir, knownHosts: dir, runner: guest.runner)
        let shimLog = "[start] $ run\n" + (try Self.log("macos-shim").joined(separator: "\n")) + "\n"
        // The application's server on 127.0.0.1 and a server started by hand on ::1, listed first.
        let listing = "p650\nf7\ntIPv6\nn[::1]:8080\np772\nf3\ntIPv4\nn127.0.0.1:8080\n"
        guest.answers = [("lsof -nP -iTCP:8080", ProcessResult(status: 0, stdout: listing)),
                         ("l=772;", ProcessResult(status: 0, stdout: "application=yes shim=yes startcommand=no started=Fri_Dec_25_23:00:00_2026\n")),
                         ("l=650;", ProcessResult(status: 0, stdout: "application=no shim=no startcommand=no started=Fri_Dec_25_23:05:00_2026\n")),
                         ("utm-base-app.log", ProcessResult(status: 0, stdout: shimLog))]
        func endpoint(_ url: String) throws -> CopyManager.GuestEndpoint { try #require(CopyManager.guestLocal(url)) }
        // By its exact address the application's process is found, though another process is listed first.
        let v4 = m.servingProcess(record, session: session, endpoint: try endpoint("http://127.0.0.1:8080/completion"))
        #expect(v4.application == true && v4.shim == true && v4.log?.contains { $0.contains("offloaded 25/25 layers") } == true)
        #expect(guest.commands.contains { $0.hasPrefix("l=772;") } && !guest.commands.contains { $0.hasPrefix("l=650;") })
        // The other address reaches the other process, which is not the application.
        let v6 = m.servingProcess(record, session: session, endpoint: try endpoint("http://[::1]:8080/completion"))
        #expect(v6.application == false && v6.log == nil)
        // By name either could answer: unverified with the reason, and neither process nor the log is asked.
        let asked = guest.commands.count
        let byName = m.servingProcess(record, session: session, endpoint: try endpoint("http://localhost:8080/completion"))
        #expect(byName.application == nil && byName.log == nil && byName.unknown?.contains("more than one process listens on TCP port 8080") == true)
        #expect(guest.commands.count == asked + 1)                  // the listing, and nothing after it
        let seen = ObservedBackend.classify(BackendEvidence(guest: .macos, servedByApplication: byName.application, shimLoaded: byName.shim, log: byName.log ?? [], gpuMean: 95, servingUnknown: byName.unknown))
        #expect(seen.observed == "unverified" && seen.basis.last?.contains("process 650, 772") == true)
        #expect(v4.identity == "process 772 started Fri_Dec_25_23:00:00_2026")
        // The same process started through the base's start command: its start writes no line of its own, so an
        // earlier start's lines, which are in the log, are not taken for it.
        guest.answers[1] = ("l=772;", ProcessResult(status: 0, stdout: "application=yes shim=yes startcommand=yes started=Fri_Dec_25_23:00:00_2026\n"))
        let commanded = m.servingProcess(record, session: session, endpoint: try endpoint("http://127.0.0.1:8080/completion"))
        #expect(commanded.application == nil && commanded.log == nil && commanded.unknown?.contains("started through a start command") == true && commanded.identity == v4.identity)
        #expect(ObservedBackend.classify(BackendEvidence(guest: .macos, servedByApplication: commanded.application, shimLoaded: commanded.shim, log: commanded.log ?? [], gpuMean: 95, servingUnknown: commanded.unknown)).observed == "unverified")
        // The selection could not be looked at: that is not "no start command", and the log stays unread.
        let readsBefore = guest.commands.filter { $0.contains("utm-base-app.log") }.count
        guest.answers[1] = ("l=772;", ProcessResult(status: 0, stdout: "application=yes shim=yes startcommand=unknown started=Fri_Dec_25_23:00:00_2026\n"))
        let unseen = m.servingProcess(record, session: session, endpoint: try endpoint("http://127.0.0.1:8080/completion"))
        #expect(unseen.application == nil && unseen.log == nil && unseen.unknown?.contains("could not be looked at") == true)
        // No start time: the process is not identified, so it is neither the application for certain nor read.
        guest.answers[1] = ("l=772;", ProcessResult(status: 0, stdout: "application=yes shim=yes startcommand=no started=\n"))
        let nameless = m.servingProcess(record, session: session, endpoint: try endpoint("http://127.0.0.1:8080/completion"))
        #expect(nameless.application == nil && nameless.identity == nil && nameless.log == nil && nameless.unknown?.contains("the start time of process 772 could not be read") == true)
        #expect(guest.commands.filter { $0.contains("utm-base-app.log") }.count == readsBefore)
        #expect(ObservedBackend.classify(BackendEvidence(guest: .macos, servedByApplication: nameless.application, shimLoaded: true, log: try Self.log("macos-shim"), gpuMean: 95, servingUnknown: nameless.unknown)).observed == "unverified")
        guest.answers[1] = ("l=772;", ProcessResult(status: 0, stdout: "application=yes shim=yes startcommand=no started=Fri_Dec_25_23:00:00_2026\n"))
        // Nothing listens: lsof ends with status 1 and says nothing. That is an absent listener.
        guest.answers = [("lsof -nP -iTCP:8080", ProcessResult(status: 1, stdout: ""))]
        #expect(m.servingProcess(record, session: session, endpoint: try endpoint("http://127.0.0.1:8080/")).application == false)
        // lsof itself failed: that is a question without an answer, not an absent listener.
        for failed in [ProcessResult(status: 1, stdout: "", stderr: "lsof: no pwd entry for UID 501\n"), ProcessResult(status: 127, stdout: "", stderr: "sh: lsof: command not found\n")] {
            guest.answers = [("lsof -nP -iTCP:8080", failed)]
            let unanswered = m.servingProcess(record, session: session, endpoint: try endpoint("http://127.0.0.1:8080/"))
            #expect(unanswered.application == nil && unanswered.unknown == nil)
        }
        // Only an IPv6 socket on every address for an IPv4 request: not known, and said so, rather than "not served".
        guest.answers = [("lsof -nP -iTCP:8080", ProcessResult(status: 0, stdout: "p800\nf5\ntIPv6\nn*:8080\n"))]
        let dual = m.servingProcess(record, session: session, endpoint: try endpoint("http://127.0.0.1:8080/"))
        #expect(dual.application == nil && dual.unknown?.contains("only an IPv6 socket on every address listens on TCP port 8080 (process 800)") == true)
        guest.answers = [("lsof -nP -iTCP:8080", ProcessResult(status: 255, stderr: "Connection closed"))]
        #expect(m.servingProcess(record, session: session, endpoint: try endpoint("http://127.0.0.1:8080/")).application == nil)
    }
    @Test func onlyTheCurrentStartOfAMacOSLogCounts() throws {
        let shim = try Self.log("macos-shim")
        // Two starts: the earlier one placed its layers on the GPU, the current one has not said anything yet.
        let quiet = ["[start] $ run", "server is starting"]
        let log = ["[start] $ run"] + shim + quiet
        #expect(CopyManager.currentStart(log) == ["server is starting"])
        let current = BackendEvidence(guest: .macos, servedByApplication: true, shimLoaded: true, log: CopyManager.currentStart(log) ?? [], gpuMean: 94)
        #expect(ObservedBackend.classify(current).observed == "unverified")
        // The current start's own statement is what counts, and a log with no start line shows no current start.
        #expect(CopyManager.currentStart(["[start] $ run"] + (try Self.log("macos-cpu")) + ["[start] $ run"] + shim)?.contains { $0.contains("offloaded 25/25") } == true)
        #expect(CopyManager.currentStart(shim) == nil && CopyManager.currentStart([]) == nil)
    }
    @Test func onlyAnAddressInsideTheGuestIsTiedToAProcess() {
        typealias Endpoint = CopyManager.GuestEndpoint
        #expect(CopyManager.guestLocal("http://127.0.0.1:8080/completion") == Endpoint(address: .v4, port: 8080) && CopyManager.guestLocal("http://localhost/health") == Endpoint(address: .either, port: 80))
        #expect(CopyManager.guestLocal("https://127.0.0.1/x") == Endpoint(address: .v4, port: 443) && CopyManager.guestLocal("http://[::1]:9000/") == Endpoint(address: .v6, port: 9000))
        #expect(CopyManager.guestLocal("http://other-host:8081/") == nil && CopyManager.guestLocal("http://192.0.2.7:8080/") == nil)
        #expect(CopyManager.guestLocal("ftp://127.0.0.1/") == nil && CopyManager.guestLocal("not a url") == nil)
    }
}

@Suite struct OneOperationAtATime {
    @Test func aSecondOperationOnTheSameInstanceIsRefusedAndChangesNothing() throws {
        let s = try InstancesWithAnApplication.Setup()
        let r = try s.create("demo", settings: ["ECHO_TEXT": "first"])
        // A second manager on the same data, as a second process would be.
        let other = CopyManager(runner: s.guest.runner, vm: s.vm, data: DataRoot(s.dir.appendingPathComponent("data")))
        other.sleep = { _ in }
        var refused: [FailureKind?] = [], tried = false
        s.vm.onList = {
            guard !tried else { return }
            tried = true
            refused = [Shared.kind { _ = try other.connectionsExclusively("demo") }, Shared.kind { _ = try other.stop("demo") },
                       Shared.kind { _ = try other.start("demo", waitSeconds: 1) }, Shared.kind { _ = try other.restart("demo", waitSeconds: 1) },
                       Shared.kind { try other.remove("demo") }, Shared.kind { _ = try other.shutdownAndRelease("demo") }]
        }
        _ = try s.m.start("demo", waitSeconds: 5)
        #expect(refused == Array(repeating: FailureKind.state, count: 6))
        // Nothing of the refused operations happened: the settings, the machine and the record are as they were.
        #expect(try s.m.load("demo").plan?.settings == ["ECHO_TEXT": "first"])
        #expect(s.vm.machines[r.id]?.status == "started" && s.vm.stopRequests.isEmpty && s.guest.commands.filter { $0.contains("shutdown") }.isEmpty)
        // Once the first operation is over, the same operations go through.
        #expect(try other.start("demo", waitSeconds: 5).alreadyRunning)
    }
    @Test func aRestartIsOneOperationFromTheStopToTheStart() throws {
        let s = try InstancesWithAnApplication.Setup()
        _ = try s.create("demo")
        _ = try s.m.start("demo", waitSeconds: 5)
        let other = CopyManager(runner: s.guest.runner, vm: s.vm, data: DataRoot(s.dir.appendingPathComponent("data")))
        var between: [FailureKind?] = []
        // The guest is asked to shut down in the middle of the restart; another operation tries to get in right then.
        s.guest.onShutdown = { [vm = s.vm, guest = s.guest] in
            vm.machines.keys.forEach { vm.machines[$0]?.status = "stopped" }
            between = [Shared.kind { _ = try other.start("demo", waitSeconds: 1) }, Shared.kind { try other.remove("demo") }]
            _ = guest
        }
        let around = try s.m.restart("demo", waitSeconds: 5)
        #expect(between == [.state, .state] && !around.start.alreadyRunning)
        #expect(try s.m.load("demo").plan?.settings == [:])
    }
    @Test func theFrontEndIsToldOfAConfirmedStopAndNotOfTheStopInsideARestart() throws {
        let s = try InstancesWithAnApplication.Setup()
        _ = try s.create("demo")
        var stops: [String] = [], starts: [String] = []
        s.m.afterStop = { stops.append($0) }; s.m.afterStart = { starts.append($0) }
        s.guest.onShutdown = { [vm = s.vm] in vm.machines.keys.forEach { vm.machines[$0]?.status = "stopped" } }
        _ = try s.m.start("demo", waitSeconds: 5)
        _ = try s.m.restart("demo", waitSeconds: 5)
        #expect(stops.isEmpty && starts == ["demo", "demo"])       // a restart leaves the machine's window to the start that follows
        _ = try s.m.stop("demo")
        #expect(stops == ["demo"])
        _ = try s.m.stop("demo")                                   // stopping a stopped instance tidies up as well
        #expect(stops == ["demo", "demo"])
    }
    @Test func anOperationNeverActsOnWhatAnEarlierOneLeftBehind() throws {
        let s = try InstancesWithAnApplication.Setup()
        let first = try s.create("demo")
        let other = CopyManager(runner: s.guest.runner, vm: s.vm, data: DataRoot(s.dir.appendingPathComponent("data")))
        other.sleep = { _ in }
        // What one manager wrote is what the other then works with: nothing it held is written back.
        _ = try other.start("demo", waitSeconds: 5)
        _ = try s.m.stop("demo")
        #expect(try other.load("demo").firstBoot != nil)
        // A replacement under the same name is another machine; an operation started afterwards reaches only that one.
        try other.remove("demo")
        let second = try s.create("demo")
        #expect(second.id != first.id && s.vm.machines[first.id] == nil)
        _ = try s.m.start("demo", waitSeconds: 5)
        #expect(s.vm.machines[second.id]?.status == "started" && s.vm.deleted == [first.id])
    }
}

@Suite struct RemovalNeedsAVerifiedIdentity {
    @Test func aMachineWhoseIdentityCannotBeReadOrDiffersIsNotDeleted() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM()
        let m = CopyManager(runner: SystemRunner(), vm: vm, data: DataRoot(dir.appendingPathComponent("data")))
        let r = try m.create(base: base, name: "demo")
        let config = try vm.registeredBundle(r.id).appendingPathComponent("config.plist"), good = try Data(contentsOf: config)
        let identity = dir.appendingPathComponent("data/instances/.identities/demo.json")
        func untouched() throws -> Bool { try vm.deleted.isEmpty && vm.machines[r.id] != nil && m.load("demo").id == r.id && FileManager.default.fileExists(atPath: identity.path) }
        // The configuration cannot be read.
        try Data("not a property list".utf8).write(to: config)
        #expect(Shared.kind { try m.remove("demo") } == .identityConflict)
        #expect(try untouched())
        // The bundle is gone altogether.
        let bundle = try vm.registeredBundle(r.id)
        vm.machines[r.id]?.bundle = nil
        #expect(Shared.kind { try m.remove("demo") } == .identityConflict)
        #expect(try untouched())
        vm.machines[r.id]?.bundle = bundle
        // It reads, and holds another hardware address.
        try good.write(to: config)
        var changed = try BundleConfig(bundle: bundle)
        try changed.apply(name: "demo", uuid: r.id, mac: ["02:00:00:00:00:09"], machineIdentifier: Data([7, 7, 7]))
        try changed.write(to: bundle)
        #expect(Shared.kind { try m.remove("demo") } == .identityConflict)
        #expect(try untouched())
        // The verified machine is removed, with its record and its kept identity.
        try good.write(to: config)
        try m.remove("demo")
        #expect(vm.deleted == [r.id] && !FileManager.default.fileExists(atPath: identity.path) && !FileManager.default.fileExists(atPath: m.directory("demo").path))
    }
}

@Suite struct SourceRecords {
    /// A catalog with one `sources` file of the given text for one guest.
    func catalog(_ os: String, _ text: String, input: String = "cloud-init.yaml", release: String = "13") throws -> CatalogSnapshot {
        let root = try Fixture.temporary()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("apps"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("base-image/\(os)/\(release)/r1"), withIntermediateDirectories: true)
        try Files.write(text, to: root.appendingPathComponent("base-image/\(os)/sources"), mode: 0o644)
        try Files.write("#cloud-config\n", to: root.appendingPathComponent("base-image/\(os)/\(release)/r1/\(input)"), mode: 0o644)
        return try CatalogSnapshot(root: root)
    }
    static let sha512 = String(repeating: "4", count: 128), sha256 = String(repeating: "1", count: 64)
    static let debian = "build = \"20261217-2695\"\nurl = \"https://cloud.example.invalid/debian-13-generic-arm64-20261217-2695.qcow2\"\n"

    @Test func aSourceIsOneQuotedTableWithBuildAddressAndTheDigestOfItsDistribution() throws {
        let c = try catalog("debian", "[\"13-arm64-r1\"]\n\(Self.debian)sha512 = \"\(Self.sha512)\"\n")
        let s = try c.sources(.debian)
        #expect(s.count == 1 && s[0].key == "13-arm64-r1" && s[0].release == "13" && s[0].revision == "r1" && s[0].digest == Self.sha512)
        #expect(try c.base("debian-13-arm64-r1").sourceSHA512 == Self.sha512)
        // A dotted release stays one key because the table name is quoted.
        let u = try catalog("ubuntu", "[\"26.04-arm64-r1\"]\nbuild = \"20261212\"\nurl = \"https://x.example.invalid/a.img\"\nsha256 = \"\(Self.sha256)\"\n", release: "26.04")
        #expect(try u.bases().map(\.id) == ["ubuntu-26.04-arm64-r1"])
    }
    @Test func missingConflictingAndMalformedPinsAreRefused() throws {
        let header = "[\"13-arm64-r1\"]\n"
        let bad: [(String, String)] = [
            ("no digest", header + Self.debian),
            ("the other distribution's digest", header + Self.debian + "sha256 = \"\(Self.sha256)\"\n"),
            ("both digests", header + Self.debian + "sha512 = \"\(Self.sha512)\"\nsha256 = \"\(Self.sha256)\"\n"),
            ("a digest of the wrong length", header + Self.debian + "sha512 = \"\(Self.sha256)\"\n"),
            ("no build", header + "url = \"https://x.example.invalid/a.qcow2\"\nsha512 = \"\(Self.sha512)\"\n"),
            ("an address that is not https", header + "build = \"1\"\nurl = \"http://x.example.invalid/a.qcow2\"\nsha512 = \"\(Self.sha512)\"\n"),
            ("a builder pin", header + Self.debian + "sha512 = \"\(Self.sha512)\"\nbuilder_commit = \"\(String(repeating: "3", count: 40))\"\n"),
            ("a key of another form", "[\"13-r1\"]\n" + Self.debian + "sha512 = \"\(Self.sha512)\"\n"),
            ("the same base twice", header + Self.debian + "sha512 = \"\(Self.sha512)\"\n" + header + Self.debian + "sha512 = \"\(Self.sha512)\"\n"),
            ("the earlier line format", "13-arm64-r1=20261217-2695 https://x.example.invalid/a.qcow2 sha512:\(Self.sha512)\n"),
        ]
        for (what, text) in bad {
            let c = try catalog("debian", text)
            #expect(Shared.kind { _ = try c.sources(.debian) } == .invalidInput, "accepted \(what)")
            #expect(Shared.kind { _ = try c.bases() } == .invalidInput, "listed bases with \(what)")
        }
    }
    @Test func aPinnedBaseNeedsItsOneInputFile() throws {
        let c = try catalog("debian", "[\"13-arm64-r1\"]\n\(Self.debian)sha512 = \"\(Self.sha512)\"\n", input: "other.yaml")
        #expect(Shared.kind { _ = try c.bases() } == .missingData)
    }
}

@Suite struct ComposeServices {
    @Test func aStartTaskThatEndedWithoutAnErrorIsNotAFailure() {
        #expect(CopyManager.finishedCleanly("not running\nexit 0"))
        #expect(!CopyManager.finishedCleanly("running\nexit 0"))                  // a server that runs again after an earlier run
        #expect(!CopyManager.finishedCleanly("not running\nexit 1"))              // the start task failed
        #expect(!CopyManager.finishedCleanly("not running\nexit (never exited)")) // never ran
        #expect(!CopyManager.finishedCleanly("not running"))
        #expect(!CopyManager.finishedCleanly(""))
    }
    @Test func aFinishedStartTaskCountsOnlyForAnEnvironmentTheGuestStarts() {
        let ended = "not running\nexit 0"
        #expect(CopyManager.startTaskCompleted(ended, interfaces: 0, startsAtBoot: true, addressGiven: false))
        #expect(!CopyManager.startTaskCompleted(ended, interfaces: 1, startsAtBoot: true, addressGiven: false))    // a server that stopped
        #expect(!CopyManager.startTaskCompleted(ended, interfaces: nil, startsAtBoot: true, addressGiven: false))  // the interfaces could not be read
        #expect(!CopyManager.startTaskCompleted("not running\nexit 1", interfaces: 0, startsAtBoot: true, addressGiven: false))
    }
    @Test func aCleanExitAloneNeverPassesWithAutostartOff() {
        // The base's starter ends with status 0 without running the task, so the exit says nothing about the task.
        #expect(!CopyManager.startTaskCompleted("not running\nexit 0", interfaces: 0, startsAtBoot: false, addressGiven: false))
        #expect(!CopyManager.startTaskCompleted("not running\nexit 0", interfaces: 0, startsAtBoot: false, addressGiven: true))
    }
    @Test func aCleanExitAloneNeverPassesWhenAnAddressWasGiven() {
        // --service-url names a request that is still owed: the check goes on to ask it and does not stop at the exit.
        #expect(!CopyManager.startTaskCompleted("not running\nexit 0", interfaces: 0, startsAtBoot: true, addressGiven: true))
    }

    @Test func everyContainerOfEveryServiceCounts() {
        #expect(CopyManager.composeRuns("web 1 running\nworker 2 running running"))
        #expect(!CopyManager.composeRuns("web 1 running\nworker 2 running exited"))      // a second container that stopped
        #expect(!CopyManager.composeRuns("web 1 running\nworker 1"))                     // a service with no container
        #expect(!CopyManager.composeRuns("web 2 running"))                               // fewer containers than wanted
        #expect(CopyManager.composeRuns("web 1 running\nbatch 0"))                       // none wanted, none there
        #expect(!CopyManager.composeRuns("") && !CopyManager.composeRuns("web x running"))
    }
}

@Suite struct WrittenContracts {
    /// The examples in Tests/fixtures/contracts are what the library writes: each decodes, and writing it again
    /// gives the same document. UTM_WRITE_CONTRACTS=1 rewrites them from the values below.
    static func check<T: Codable & Equatable>(_ file: String, _ value: T) throws {
        let url = Shared.fixtures.appendingPathComponent("contracts/\(file)")
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let written = try e.encode(value) + Data("\n".utf8)
        if ProcessInfo.processInfo.environment["UTM_WRITE_CONTRACTS"] == "1" { try written.write(to: url) }
        let kept = try Data(contentsOf: url)
        #expect(try JSONDecoder().decode(T.self, from: kept) == value, "\(file)")
        #expect(kept == written, "\(file) is not what the library writes now")
    }
    @Test func theExamplesAreWhatTheLibraryWrites() throws {
        let catalog = try Shared.catalog()
        var pin = try catalog.base("ubuntu-26.04-arm64-r1"); pin.archiveSHA256 = String(repeating: "5", count: 64)
        let base = VerifiedBase(pin: pin, origin: .downloadedArchive, bundle: "/data/images/ubuntu-26.04-arm64/r1-55555555/ubuntu-26.04-arm64-r1.utm", treeSHA256: String(repeating: "9", count: 64),
                                archiveSHA256: pin.archiveSHA256, manifestSHA256: String(repeating: "4", count: 64), builderCommit: String(repeating: "8", count: 40),
                                recipeCommit: String(repeating: "6", count: 40), compared: ["archive SHA-256 with the manifest", "source image SHA-256", "build cloud-init SHA-256", "archive entries"],
                                notCompared: ["archive SHA-256"])
        let plan = try Planner.plan(name: "demo", base: base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), application: try catalog.application(os: .linux, id: "echo/1.0-r1"),
                                    settings: ["ECHO_EXTRA": "x"], resources: Resources(cpuCores: 2, memoryMiB: 4096), hostCores: 8, hostMemoryMiB: 16384)
        try Self.check("verified-base.json", base)
        try Self.check("launch-plan.json", plan)
        try Self.check("identity-binding.json", IdentityBinding(name: "demo", guest: .ubuntu, instanceID: "0f2a8f0e-3c0d-4d5e-9a67-0c1d2e3f4a5b",
                                                               hardware: HardwareIdentity(uuid: "6B1F0E2A-7C3D-4E5F-8A9B-0C1D2E3F4A5B", mac: ["02:1a:2b:3c:4d:5e"], machineIdentifier: ""),
                                                               machineIdentifier: nil, seedDrive: "9C8B7A69-5D4E-4F3A-8B2C-1D0E9F8A7B6C", sshPort: 2200))
        try Self.check("observation.json", Observation(name: "demo", id: "6B1F0E2A-7C3D-4E5F-8A9B-0C1D2E3F4A5B", guest: .ubuntu, recorded: "ready", power: "started", identity: "matches",
                                                      base: "ubuntu-26.04-arm64-r1", application: "echo/1.0-r1", address: "127.0.0.1", sshPort: 2200))
        try Self.check("diagnostics.json", Diagnostics(name: "demo", guest: .ubuntu, taken: "2026-12-25T12:00:00Z", results: [
            ReadinessCheck("boot", .passed, "the machine is started", values: ["power": "started"]),
            ReadinessCheck("connectivity", .passed, "the guest's SSH port answers", values: ["address": "127.0.0.1", "port": "2200"]),
            ReadinessCheck("ssh", .passed, "the guest accepts the instance's key"),
            ReadinessCheck("storage", .passed, "the disk is writable", values: ["free_kib": "20465820", "size_kib": "23284224"]),
            ReadinessCheck("service", .failed, "echo/1.0-r1 is not running: no container"),
            ReadinessCheck("acceleration", .passed, "Vulkan reaches the Mac's GPU: Virtio-GPU Venus (Apple M4)", values: ["offers": "vulkan-venus"]),
            ReadinessCheck("benchmark", .untested, "no benchmark was run on this instance"),
        ]))
        let kinds = try JSONDecoder().decode([FailureKind].self, from: Data(contentsOf: Shared.fixtures.appendingPathComponent("contracts/failure-kinds.json")))
        #expect(kinds.count == 11 && kinds.first == .invalidInput && kinds.last == .other)
        _ = try ReleaseManifest.load(Shared.fixtures.appendingPathComponent("contracts/release-manifest.json"))
    }
}
