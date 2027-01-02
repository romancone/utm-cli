import Foundation
import Testing
import UTMCore

// What a host service does with UTMCore, from outside the repository's own package: only the library product,
// its own adapter, registry and runner, and assertions on values, never on text printed for a person.

@Suite struct DependencyGraph {
    @Test func theResolvedGraphIsTheCoreAtThePinnedRevisionAndItsOneDependency() throws {
        let manifest = try String(contentsOf: Scratch.package.appendingPathComponent("Package.swift"), encoding: .utf8)
        let pinned = try #require(manifest.split(separator: "\n").first { $0.hasPrefix("let reviewedRevision") }?.split(separator: "\"").dropFirst().first.map(String.init))
        let resolved = try JSONSerialization.jsonObject(with: Data(contentsOf: Scratch.package.appendingPathComponent("Package.resolved"))) as? [String: Any]
        let pins = (resolved?["pins"] as? [[String: Any]]) ?? []
        #expect(Set(pins.compactMap { $0["identity"] as? String }) == ["utm-cli", "tomldecoder"])
        let core = pins.first { $0["identity"] as? String == "utm-cli" }?["state"] as? [String: Any]
        #expect(core?["revision"] as? String == pinned)
    }
    @Test func onlyTheCoreIsLinked() {
        // The nominal type descriptors of one type of each module, looked up in this test's own process.
        let here = dlopen(nil, RTLD_NOW)
        #expect(dlsym(here, "$s7UTMCore11CopyManagerCMn") != nil)            // UTMCore.CopyManager
        #expect(dlsym(here, "$s8StockUTM14UTMApplicationVMn") == nil)        // StockUTM.UTMApplication
        #expect(dlsym(here, "$s6UTMCLI9ArgumentsVMn") == nil)                // UTMCLI.Arguments
    }
}

@Suite struct Verification {
    @Test func aLocalArchiveIsVerifiedAgainstItsManifestAndPinsBeforeExtraction() throws {
        let host = try Host()
        #expect(host.base.origin == .downloadedArchive && host.base.guest == .ubuntu)
        #expect(host.base.compared.contains("source image SHA-256") && host.base.compared.contains("archive entries"))
        #expect(host.base.notCompared == ["archive SHA-256"])       // the caller pinned no archive digest, and that is said
        #expect(host.base.pin.archiveSHA256 == host.base.archiveSHA256)
        // The extracted bundle is sealed and described by a record next to it; verifying it again reads every file.
        let again = try host.verifier.verifyLocal(bundle: host.base.bundleURL, pin: Scratch.pin)
        #expect(again.treeSHA256 == host.base.treeSHA256)
        // The base found again is the same base: the same pin and so the same plan as right after extraction.
        #expect(again.pin == host.base.pin)
        let later = try Planner.plan(name: "demo", base: again, baseResources: host.baseResources, hostCores: 8, hostMemoryMiB: 16384)
        #expect(later.digest == (try Planner.plan(name: "demo", base: host.base, baseResources: host.baseResources, hostCores: 8, hostMemoryMiB: 16384).digest))
        #expect(FileManager.default.isWritableFile(atPath: host.base.bundleURL.appendingPathComponent("Data/disk.qcow2").path) == false)
    }
    @Test func aBadDigestIsRejectedAndNothingIsExtracted() throws {
        let root = try Scratch.folder(), release = try Scratch.release(in: root)
        let verifier = ArtifactVerifier(runner: SystemRunner())
        // One changed byte of the archive.
        let handle = try FileHandle(forUpdating: release.zip)
        try handle.seek(toOffset: 200); try handle.write(contentsOf: Data([0xFF])); try handle.close()
        #expect(kind { _ = try verifier.verifyArchive(release.zip, manifest: release.manifest, pin: Scratch.pin) } == .digestMismatch)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["\(Scratch.tag)-utm.zip", "\(Scratch.tag).manifest.json"])
    }
    @Test func aPinThatDiffersFromTheManifestIsADigestMismatch() throws {
        let release = try Scratch.release(in: try Scratch.folder())
        let verifier = ArtifactVerifier(runner: SystemRunner())
        var other = Scratch.pin; other.sourceSHA256 = String(repeating: "9", count: 64)
        #expect(kind { _ = try verifier.verifyArchive(release.zip, manifest: release.manifest, pin: other) } == .digestMismatch)
        var pinned = Scratch.pin; pinned.archiveSHA256 = String(repeating: "0", count: 64)
        #expect(kind { _ = try verifier.verifyArchive(release.zip, manifest: release.manifest, pin: pinned) } == .digestMismatch)
        #expect(kind { _ = try verifier.verifyArchive(release.zip, manifest: release.manifest, pin: BasePin(os: .ubuntu, release: "26.04", revision: "r2")) } == .incompatible)
        #expect(kind { _ = try verifier.verifyArchive(release.zip, manifest: release.manifest, pin: BasePin(os: .macos, release: "27", revision: "r1")) } == .incompatible)
    }
    @Test func aBundleThatChangedAfterItsVerificationIsRejected() throws {
        let host = try Host()
        let disk = host.base.bundleURL.appendingPathComponent("Data/disk.qcow2")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: disk.path)
        try Data([1, 2, 3]).write(to: disk)
        #expect(kind { _ = try host.verifier.verifyLocal(bundle: host.base.bundleURL, pin: Scratch.pin) } == .digestMismatch)
    }
    @Test func theFixturesAreReadAsPlainFiles() throws {
        let catalog = try CatalogSnapshot(root: Scratch.fixtures.appendingPathComponent("catalog"))
        #expect(try catalog.bases().map(\.id) == ["ubuntu-26.04-arm64-r1", "debian-13-arm64-r1", "macos-27-arm64-r1"])
        #expect(try catalog.base("ubuntu-26.04-arm64-r1").sourceSHA256 == Scratch.sourceDigest)
        let echo = try catalog.application(os: .linux, id: "echo/1.0-r1")
        #expect(echo.declared == ["ECHO_TEXT", "ECHO_PORT", "ECHO_EXTRA"])
        #expect(kind { _ = try catalog.application(os: .linux, id: "echo/9.9-r1") } == .missingData)
        let manifest = try ReleaseManifest.load(Scratch.fixtures.appendingPathComponent("contracts/release-manifest.json")).manifest
        #expect(manifest.tag == Scratch.tag)
    }
}

@Suite struct Preparation {
    @Test func thePlanIsDeterministicAndKeepsResourcesApartFromSettings() throws {
        let host = try Host()
        let echo = try CatalogSnapshot(root: Scratch.fixtures.appendingPathComponent("catalog")).application(os: .linux, id: "echo/1.0-r1")
        let a = try host.plan("demo", application: echo, settings: ["ECHO_EXTRA": "x"]), b = try host.plan("demo", application: echo, settings: ["ECHO_EXTRA": "x"])
        #expect(a == b && a.digest == b.digest)
        #expect(a.resources == Resources(cpuCores: 2, memoryMiB: 2048) && a.settings == ["ECHO_EXTRA": "x"] && a.computeBackend == "vulkan-venus")
        // Other settings: the same instance, another environment. Other resources: another plan.
        let c = try host.plan("demo", application: echo, settings: ["ECHO_EXTRA": "y"])
        #expect(c.identityDigest == a.identityDigest && c.digest != a.digest)
        #expect(try host.plan("demo", cores: 4, application: echo, settings: ["ECHO_EXTRA": "x"]).identityDigest != a.identityDigest)
        // Only the overridden key changes in the environment; the other default and every comment stay.
        let environment = try #require(try c.environment())
        #expect(environment.value("ECHO_EXTRA") == "y" && environment.value("ECHO_TEXT") == "hello" && environment.value("ECHO_PORT") == "8080")
        #expect(environment.text.contains("# The text the service answers with."))
    }
    @Test func aRecipesCheckReachesALibraryCallerWithItsInterfaces() throws {
        // A recipe as a host service reads it: a folder with the guest's file and an example environment.
        let folder = try Scratch.folder().appendingPathComponent("api"); defer { try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "services:\n  a:\n    image: x@sha256:\(String(repeating: "0", count: 64))\n    ports: [\"127.0.0.1:${PORT:-8080}:80\"]\n".write(to: folder.appendingPathComponent("compose.yaml"), atomically: true, encoding: .utf8)
        func load(_ env: String) throws -> ApplicationRecipe {
            try env.write(to: folder.appendingPathComponent(".env.example"), atomically: true, encoding: .utf8)
            return try ApplicationRecipe.load(folder: folder, os: .linux)
        }
        let app = try load("PORT=8080\nUTM_VAR_API=http://{PORT}/v1\nUTM_CHECK_API=/models\nUTM_VAR_UI={PORT}/\n")
        // The check comes with the interface, with no argument of the caller's, and follows an override of the port.
        let api = try #require(try app.interfaces(overrides: ["PORT": "8090"]).first)
        #expect(api.check == "/models" && api.guestPort == 8090 && api.address(clientPort: 18090) == "http://127.0.0.1:18090/v1")
        #expect(InterfaceProbe.checked(api.address(clientPort: 18090), api.check) == "http://127.0.0.1:18090/v1/models")
        #expect(try app.interfaces(overrides: [:]).map(\.check) == ["/models", nil])
        // Metadata never reaches the workload and is no input of a caller.
        #expect(try !app.workloadEnvironment(overrides: [:]).text.contains("UTM_CHECK_"))
        #expect(throws: UTMError.self) { _ = try LaunchInputs.prepare(application: app, overrides: [(key: "UTM_CHECK_API", value: "/health")]) }
        // A check that names another address, or no interface of the recipe, is refused when the recipe is read for launch.
        for bad in ["UTM_CHECK_API=http://127.0.0.1:9/models", "UTM_CHECK_API=//example.org/x", "UTM_CHECK_API=", "UTM_CHECK_OTHER=/x"] {
            let broken = try load("PORT=8080\nUTM_VAR_API=http://{PORT}/v1\n\(bad)\n")
            #expect(throws: UTMError.self, "\(bad)") { _ = try LaunchInputs.prepare(application: broken) }
        }
    }
    @Test func whatDoesNotGoTogetherIsRefusedBeforeAnythingIsMade() throws {
        let host = try Host()
        let catalog = try CatalogSnapshot(root: Scratch.fixtures.appendingPathComponent("catalog"))
        let forMac = try catalog.application(os: .macos, id: "echo/1.0-r1"), echo = try catalog.application(os: .linux, id: "echo/1.0-r1")
        #expect(kind { _ = try host.plan("demo", application: forMac) } == .incompatible)
        #expect(kind { _ = try host.plan("demo", application: echo, settings: ["NOT_DECLARED": "1"]) } == .invalidInput)
        #expect(kind { _ = try host.plan("demo", settings: ["ECHO_TEXT": "1"]) } == .invalidInput)       // a bare guest has no settings
        #expect(kind { _ = try host.plan("demo", cores: 64) } == .invalidInput)
        #expect(kind { _ = try host.plan("Not A Host Name") } == .invalidInput)
        #expect(host.adapter.calls.isEmpty && host.registry.reservations == 0)
    }
    @Test func aPreparedInstanceHasItsOwnIdentityResourcesAndFirstBootImage() throws {
        let host = try Host()
        let before = try Digest.tree(host.base.bundleURL).digest
        let record = try host.create("one")
        #expect(host.adapter.count("import") == 1 && record.state == .ready && record.guest == .ubuntu)
        let base = try BundleConfig(bundle: host.base.bundleURL), made = try BundleConfig(bundle: try host.adapter.registeredBundle(record.id))
        #expect(made.name == "one" && made.uuid == record.id && made.uuid != base.uuid)
        #expect(made.macAddresses == record.mac && Set(made.macAddresses).isDisjoint(with: base.macAddresses))
        #expect(made.cpuCores == 2 && made.memoryMiB == 2048 && base.cpuCores == 4)
        let port = try #require(record.sshPort)
        #expect(made.forwards == [BundleConfig.Forward(hostAddress: "127.0.0.1", hostPort: port, guestPort: 22)] && base.forwards.isEmpty)
        #expect(made.drives.count == 2 && made.drives[1].identifier == record.seedDrive && made.drives[1].readOnly)
        // The registry holds exactly this identity, and the base is byte for byte what it was.
        let kept = try #require(host.registry.kept["one"])
        #expect(kept.hardware.uuid == record.id && kept.hardware.mac == record.mac && kept.instanceID == record.instanceID && kept.sshPort == port)
        #expect(try Digest.tree(host.base.bundleURL).digest == before)
        #expect(try host.manager.observe("one").identity == "matches")
    }
    @Test func twoInstancesShareNothing() throws {
        let host = try Host()
        let one = try host.create("one"), two = try host.create("two")
        #expect(one.id != two.id && Set(one.mac).isDisjoint(with: two.mac) && one.instanceID != two.instanceID && one.sshPort != two.sshPort && one.seedDrive != two.seedDrive)
        let a = try host.adapter.registeredBundle(one.id).appendingPathComponent("Data/disk.qcow2"), b = try host.adapter.registeredBundle(two.id).appendingPathComponent("Data/disk.qcow2")
        try Data("written by one".utf8).write(to: a)                       // each has a writable disk of its own
        #expect(try Data(contentsOf: b) != Data("written by one".utf8))
    }
}

@Suite struct Identity {
    @Test func aCollisionIsRejectedBeforeTheAdapterSeesTheInstance() throws {
        let host = try Host()
        let one = try host.create("one")
        let taken = try #require(host.registry.kept["one"])
        // The registry answers the next reservation with an identity that reuses a part of the first instance.
        for (what, colliding) in [
            ("hardware address", { (c: IdentityBinding) in IdentityBinding(name: c.name, guest: c.guest, instanceID: c.instanceID, hardware: HardwareIdentity(uuid: c.hardware.uuid, mac: taken.hardware.mac, machineIdentifier: ""), machineIdentifier: nil, seedDrive: c.seedDrive, sshPort: c.sshPort) }),
            ("UTM identifier", { c in IdentityBinding(name: c.name, guest: c.guest, instanceID: c.instanceID, hardware: HardwareIdentity(uuid: taken.hardware.uuid, mac: c.hardware.mac, machineIdentifier: ""), machineIdentifier: nil, seedDrive: c.seedDrive, sshPort: c.sshPort) }),
            ("first-boot instance identifier", { c in IdentityBinding(name: c.name, guest: c.guest, instanceID: taken.instanceID, hardware: c.hardware, machineIdentifier: nil, seedDrive: c.seedDrive, sshPort: c.sshPort) }),
            ("loopback SSH port", { c in IdentityBinding(name: c.name, guest: c.guest, instanceID: c.instanceID, hardware: c.hardware, machineIdentifier: nil, seedDrive: c.seedDrive, sshPort: taken.sshPort) }),
        ] as [(String, (IdentityBinding) -> IdentityBinding)] {
            host.registry.answer = colliding
            do { try host.create("two"); Issue.record("an instance with a reused \(what) was created") }
            catch let e as UTMError { #expect(e.kind == .identityConflict, "\(what): \(e.message)") }
            #expect(host.adapter.count("import") == 1 && host.adapter.machines.count == 1, "\(what)")
            #expect(host.registry.kept["two"] == nil && !FileManager.default.fileExists(atPath: host.manager.directory("two").path), "\(what)")
        }
        // An identity inherited from the base, and one with a part missing, are refused the same way.
        let base = try BundleConfig(bundle: host.base.bundleURL)
        host.registry.answer = { c in IdentityBinding(name: c.name, guest: c.guest, instanceID: c.instanceID, hardware: HardwareIdentity(uuid: c.hardware.uuid, mac: base.macAddresses, machineIdentifier: ""), machineIdentifier: nil, seedDrive: c.seedDrive, sshPort: c.sshPort) }
        #expect(kind { try host.create("two") } == .identityConflict)
        host.registry.answer = { c in IdentityBinding(name: c.name, guest: c.guest, instanceID: "", hardware: c.hardware, machineIdentifier: nil, seedDrive: c.seedDrive, sshPort: c.sshPort) }
        #expect(kind { try host.create("two") } == .identityConflict)
        host.registry.answer = nil
        #expect(try host.create("two").id != one.id)                    // and a clean identity is accepted
    }
    @Test func aRetryAfterAnInterruptionGetsTheSameIdentityAndNoSecondMachine() throws {
        for step in ["planned", "staged", "imported"] {
            let host = try Host()
            host.manager.checkpoint = { if $0 == step { throw CopyManager.Interruption() } }
            #expect(throws: CopyManager.Interruption.self) { try host.create("demo") }
            let planned = try #require(host.registry.kept["demo"])
            #expect(try host.manager.observe("demo").recorded == "creating")
            #expect(kind { _ = try host.manager.start("demo", waitSeconds: 1) } == .other)          // an unfinished instance is not started
            host.manager.checkpoint = { _ in }
            let done = try host.create("demo")
            #expect(done.state == .ready && done.id == planned.hardware.uuid && done.mac == planned.hardware.mac && done.instanceID == planned.instanceID && done.sshPort == planned.sshPort, "\(step)")
            #expect(host.adapter.count("import") == 1 && host.adapter.machines.count == 1 && host.registry.kept.count == 1, "\(step)")
            // The same call once more finds the finished instance and makes nothing.
            #expect(try host.create("demo") == done && host.adapter.count("import") == 1, "\(step)")
        }
    }
    @Test func aRecoveryTakesTheIdentityTheRegistryKept() throws {
        // The host lost its local state; its registry still holds the instance's identity.
        let host = try Host()
        let kept = try Identities.generate(name: "demo", guest: .ubuntu, adapters: 1, takenPorts: [])
        host.registry.kept["demo"] = kept
        let record = try host.create("demo")
        #expect(record.id == kept.hardware.uuid && record.mac == kept.hardware.mac && record.instanceID == kept.instanceID && record.sshPort == kept.sshPort && record.seedDrive == kept.seedDrive)
    }
    @Test func otherInputsUnderTheSameNameAreRefused() throws {
        let host = try Host()
        let record = try host.create("demo")
        #expect(kind { _ = try host.manager.create(plan: try host.plan("demo", cores: 4), base: host.base) } == .conflictingInputs)
        #expect(kind { _ = try host.manager.create(plan: try host.plan("demo", memory: 4096), base: host.base) } == .conflictingInputs)
        let echo = try CatalogSnapshot(root: Scratch.fixtures.appendingPathComponent("catalog")).application(os: .linux, id: "echo/1.0-r1")
        #expect(kind { _ = try host.manager.create(plan: try host.plan("demo", application: echo, settings: ["ECHO_EXTRA": "x"]), base: host.base) } == .conflictingInputs)
        #expect(try host.manager.load("demo") == record && host.adapter.count("import") == 1)
    }
    @Test func aReplacementGetsANewIdentity() throws {
        let host = try Host()
        let first = try host.create("demo")
        try host.manager.remove("demo")
        #expect(host.registry.kept.isEmpty)
        let second = try host.create("demo")
        #expect(second.id != first.id && Set(second.mac).isDisjoint(with: first.mac) && second.instanceID != first.instanceID)
    }
}

@Suite struct Lifecycle {
    @Test func theLifecycleRunsThroughTheSuppliedAdapter() throws {
        let host = try Host()
        let record = try host.create("demo"), id = record.id
        // Start: the adapter is asked once; the first boot is confirmed against the planned instance identifier.
        let started = try host.manager.start("demo", waitSeconds: 5)
        #expect(!started.alreadyRunning && started.firstBoot && started.address == "127.0.0.1" && started.port == record.sshPort && started.application == nil)
        #expect(host.adapter.count("start") == 1 && host.runner.guestCommands.contains { $0.contains("cloud-init status --wait") })
        // Start when running: nothing is started, and the first boot is not confirmed a second time.
        let again = try host.manager.start("demo", waitSeconds: 5)
        #expect(again.alreadyRunning && !again.firstBoot && host.adapter.count("start") == 1)
        #expect(host.runner.guestCommands.filter { $0.contains("cloud-init status --wait") }.count == 1)
        // Stop: the guest is asked and the adapter confirms. Stop when stopped succeeds and asks nothing.
        #expect(try host.manager.stop("demo").graceful)
        #expect(host.adapter.machines[id]?.status == "stopped" && host.adapter.count("stop") == 0)
        #expect(try host.manager.stop("demo") == .alreadyStopped)
        // Restart: stopped, confirmed, then started; the same identity and no second first boot.
        _ = try host.manager.start("demo", waitSeconds: 5)
        let around = try host.manager.restart("demo", waitSeconds: 5)
        #expect(around.stop.graceful && !around.start.alreadyRunning && !around.start.firstBoot && host.adapter.count("start") == 3)
        #expect(try host.manager.load("demo").instanceID == record.instanceID)
        #expect(try host.manager.observe("demo").identity == "matches")
    }
    @Test func aForcedShutdownNeedsExplicitPermission() throws {
        let host = try Host()
        let id = try host.create("demo").id
        _ = try host.manager.start("demo", waitSeconds: 5)
        host.runner.guestShutsDown = false                              // the guest ignores every request
        #expect(kind { _ = try host.manager.stop("demo", graceSeconds: 2) } == .notPermitted)
        #expect(host.adapter.machines[id]?.status == "started" && host.adapter.calls.filter { $0.hasPrefix("stop") } == ["stop \(id) request"])
        // A restart does not start a machine that was not confirmed stopped.
        #expect(kind { _ = try host.manager.restart("demo", waitSeconds: 5) } == .notPermitted)
        #expect(host.adapter.count("start") == 1)
        #expect(try host.manager.stop("demo", allowForce: true, graceSeconds: 2).wasForced)
        #expect(host.adapter.machines[id]?.status == "stopped" && host.adapter.calls.last == "stop \(id) force")
    }
    @Test func resourcesAreReleasedOnlyAfterAConfirmedShutdown() throws {
        let host = try Host()
        let id = try host.create("demo").id
        _ = try host.manager.start("demo", waitSeconds: 5)
        let released = try host.manager.shutdownAndRelease("demo")
        #expect(released.stop.graceful && released.observation.power == "stopped")
        #expect(host.adapter.calls.last == "release \(id) while stopped")
        // The instance, its storage and its identity are still there.
        #expect(host.adapter.machines[id] != nil && host.registry.kept["demo"] != nil)
    }
    @Test func removalChecksTheSelectedInstanceAndLeavesEverythingElse() throws {
        let host = try Host()
        let one = try host.create("one"), two = try host.create("two")
        let external = host.root.appendingPathComponent("models/model.bin")
        try FileManager.default.createDirectory(at: external.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("external data".utf8).write(to: external)
        let before = try Digest.tree(host.base.bundleURL).digest
        // A running instance is not removed.
        _ = try host.manager.start("one", waitSeconds: 5)
        #expect(kind { try host.manager.remove("one") } == .state)
        _ = try host.manager.stop("one")
        // A machine under that identifier that no longer has the instance's identity is not this instance's to delete.
        let held = try host.adapter.registeredBundle(two.id)
        var config = try BundleConfig(bundle: held)
        try config.apply(name: "two", uuid: two.id, mac: ["02:00:00:00:00:01"], machineIdentifier: nil)
        try config.write(to: held)
        #expect(kind { try host.manager.remove("two") } == .identityConflict)
        #expect(host.adapter.machines[two.id] != nil && host.adapter.count("delete") == 0)
        // A machine that was renamed is not this instance's either.
        host.adapter.machines[one.id]?.name = "someone-else"
        #expect(kind { try host.manager.remove("one") } == .other && host.adapter.count("delete") == 0)
        host.adapter.machines[one.id]?.name = "one"
        // The selected instance goes: its machine, its folder and its identity. Nothing else does.
        try host.manager.remove("one")
        #expect(host.adapter.calls.filter { $0.hasPrefix("delete") } == ["delete \(one.id)"])
        #expect(host.adapter.machines[one.id] == nil && host.adapter.machines[two.id] != nil)
        #expect(host.registry.kept["one"] == nil && host.registry.kept["two"] != nil)
        #expect(!FileManager.default.fileExists(atPath: host.manager.directory("one").path) && FileManager.default.fileExists(atPath: host.manager.directory("two").path))
        #expect(try Digest.tree(host.base.bundleURL).digest == before)
        #expect(try Data(contentsOf: external) == Data("external data".utf8))
    }
    @Test func aRemovalStaysRetryableUntilTheRegistryReleasedTheIdentity() throws {
        let host = try Host()
        let record = try host.create("demo")
        host.registry.releaseFails = true
        #expect(kind { try host.manager.remove("demo") } == .other)
        // The machine is gone, but the record and the identity are both still there, so nothing can inherit it.
        #expect(host.adapter.machines[record.id] == nil && host.registry.kept["demo"] != nil)
        #expect(try host.manager.load("demo").id == record.id)
        host.registry.releaseFails = false
        try host.manager.remove("demo")
        #expect(host.registry.kept.isEmpty && !FileManager.default.fileExists(atPath: host.manager.directory("demo").path))
    }
    @Test func aMachineWhoseIdentityCannotBeReadIsNotDeleted() throws {
        let host = try Host()
        let record = try host.create("demo")
        let config = try host.adapter.registeredBundle(record.id).appendingPathComponent("config.plist"), good = try Data(contentsOf: config)
        try Data("unreadable".utf8).write(to: config)
        #expect(kind { try host.manager.remove("demo") } == .identityConflict)
        // The adapter received no delete request; the record and the binding are kept for another try.
        #expect(host.adapter.count("delete") == 0 && host.adapter.machines[record.id] != nil && host.registry.kept["demo"] != nil)
        #expect(try host.manager.load("demo").id == record.id)
        try good.write(to: config)
        try host.manager.remove("demo")
        #expect(host.adapter.calls.filter { $0.hasPrefix("delete") } == ["delete \(record.id)"] && host.registry.kept.isEmpty)
    }
    @Test func anIdentityLeftWithoutARecordCanBeReleased() throws {
        let host = try Host()
        // A creation that could write neither its record nor release its identity leaves only the binding.
        let orphan = try Identities.generate(name: "ghost", guest: .ubuntu, adapters: 1, takenPorts: [])
        host.registry.kept["ghost"] = orphan
        // While a machine holds that identity nothing is released.
        host.adapter.machines[orphan.hardware.uuid] = .init(name: "ghost", status: "stopped", bundle: host.root)
        #expect(kind { try host.manager.remove("ghost") } == .identityConflict && host.registry.kept["ghost"] != nil)
        host.adapter.machines.removeValue(forKey: orphan.hardware.uuid)
        try host.manager.remove("ghost")
        #expect(host.registry.kept.isEmpty && host.adapter.count("delete") == 0)
        #expect(kind { try host.manager.remove("ghost") } == .other)          // and then there is no such copy
    }
    @Test func aCreationThatCanNeitherWriteItsRecordNorReleaseItsIdentitySaysSoAndIsRecoverable() throws {
        let host = try Host()
        // Both failures at once: the record's place is taken by a folder, so it cannot be written, and the
        // registry refuses the release.
        let record = host.manager.directory("demo").appendingPathComponent("copy.json")
        host.registry.answer = { candidate in
            try? FileManager.default.createDirectory(at: record.appendingPathComponent("in the way"), withIntermediateDirectories: true)
            return candidate
        }
        host.registry.releaseFails = true
        do { try host.create("demo"); Issue.record("a creation that could not write its record succeeded") }
        catch let e as UTMError { #expect(e.message.contains("Its identity could not be released") && e.message.contains("stays kept for demo")) }
        // Nothing was made but the kept identity: no machine, no folder.
        #expect(host.adapter.count("import") == 0 && !FileManager.default.fileExists(atPath: host.manager.directory("demo").path))
        let kept = try #require(host.registry.kept["demo"])
        // Removal releases it once the registry answers again, and a new creation then gets another identity.
        #expect(kind { try host.manager.remove("demo") } == .other && host.registry.kept["demo"] != nil)
        host.registry.releaseFails = false; host.registry.answer = nil
        try host.manager.remove("demo")
        #expect(host.registry.kept.isEmpty)
        #expect(try host.create("demo").id != kept.hardware.uuid)
    }
    @Test func aSecondOperationOnTheSameInstanceIsRefused() throws {
        let host = try Host()
        _ = try host.create("demo")
        // A second manager over the same storage, adapter and registry, as a second process would be.
        let other = CopyManager(runner: host.runner, vm: host.adapter, data: DataRoot(host.root.appendingPathComponent("data")), registry: host.registry)
        var refused: [FailureKind?] = []
        host.manager.checkpoint = { _ in }
        host.runner.onGuestCommand = { command in
            guard command.contains("cloud-init status"), refused.isEmpty else { return }
            refused = [kind { _ = try other.stop("demo") }, kind { try other.remove("demo") }, kind { _ = try other.start("demo", waitSeconds: 1) }]
        }
        _ = try host.manager.start("demo", waitSeconds: 5)
        #expect(refused == [.state, .state, .state])
        #expect(host.adapter.count("start") == 1 && host.adapter.count("stop") == 0 && host.adapter.count("delete") == 0)
    }
    @Test func discoveryAndReconciliationReportAndChangeNothing() throws {
        let host = try Host()
        let one = try host.create("one")
        host.adapter.machines["FOREIGN"] = .init(name: "made-in-the-adapter", status: "stopped", bundle: host.root)
        let found = try host.manager.discover()
        #expect(found.first { $0.machine.id == one.id }?.instance == "one" && found.first { $0.machine.id == "FOREIGN" }?.instance == nil)
        _ = try host.create("two")
        host.adapter.machines.removeValue(forKey: one.id)                 // the adapter lost a machine
        let r = try host.manager.reconcile(expected: ["one", "gone"])
        #expect(r.missing == ["gone"] && r.unexpected == ["two"])
        #expect(r.observed.map(\.name) == ["one"] && r.observed[0].power == "absent" && r.observed[0].identity == "absent")
        #expect(host.adapter.count("delete") == 0 && host.adapter.count("import") == 2 && host.adapter.machines["FOREIGN"] != nil)
    }
}

@Suite struct Readiness {
    @Test func everyCheckIsReportedOnItsOwnAndUntestedIsNotFailed() throws {
        let host = try Host()
        _ = try host.create("demo")
        let stopped = try host.manager.diagnose("demo")
        #expect(stopped.results.map(\.check) == Diagnostics.checks)
        #expect(stopped.result("boot")?.outcome == .failed)
        for check in ["connectivity", "ssh", "storage", "service", "acceleration", "benchmark"] { #expect(stopped.result(check)?.outcome == .untested, "\(check)") }
        _ = try host.manager.start("demo", waitSeconds: 5)
        let running = try host.manager.diagnose("demo")
        for check in ["boot", "connectivity", "ssh", "storage"] { #expect(running.result(check)?.outcome == .passed, "\(check)") }
        #expect(running.result("storage")?.values["free_kib"] == "20465820")
        #expect(running.result("service")?.outcome == .untested)           // a bare guest
        #expect(running.result("acceleration")?.outcome == .failed)        // this stand-in guest offers a CPU renderer only
        #expect(running.result("acceleration")?.values["deviceType"] == "PHYSICAL_DEVICE_TYPE_CPU")
        #expect(running.result("benchmark")?.outcome == .untested)
        // The result is data: it survives a round trip through JSON.
        #expect(try JSONDecoder().decode(Diagnostics.self, from: try JSONEncoder().encode(running)) == running)
    }
}

@Suite struct Invocations {
    @Test func nothingOutsideTheCallersAdapterAndAFewSystemToolsIsInvoked() throws {
        let host = try Host()
        _ = try host.create("demo")
        _ = try host.manager.start("demo", waitSeconds: 5)
        _ = try host.manager.diagnose("demo")
        _ = try host.manager.restart("demo", waitSeconds: 5)
        _ = try host.manager.shutdownAndRelease("demo")
        try host.manager.remove("demo")
        let allowed: Set<String> = ["/usr/bin/zipinfo", "/usr/bin/unzip", "/bin/cp", "/usr/bin/hdiutil", "/usr/bin/ssh-keygen", "/usr/bin/ssh", "/usr/bin/nc"]
        #expect(Set(host.runner.executables).isSubset(of: allowed), "\(Set(host.runner.executables).subtracting(allowed))")
        #expect(!host.runner.executables.contains("/usr/bin/osascript") && !host.runner.executables.contains("/usr/bin/open"))
        // Every machine operation went through the adapter the caller supplied, in this order.
        let id = host.adapter.calls.first.map { String($0.dropFirst("import ".count)) } ?? ""
        #expect(host.adapter.calls == ["import \(id)", "start \(id)", "start \(id)", "release \(id) while stopped", "delete \(id)"])
    }

    /// The guest helpers are in the library itself: a consumer stages them and builds a base without a checkout
    /// of utm-cli, its executable or a resource bundle next to it.
    @Test func theGuestHelpersComeWithTheLibrary() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("consumer-helpers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        for (name, assets) in [("linux", GuestAssets.linux), ("macos", GuestAssets.macos)] {
            let folder = dir.appendingPathComponent(name)
            try GuestAssets.stage(assets, into: folder)
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == assets.map(\.name).sorted())
            #expect(try Digest.tree(folder).digest == GuestAssets.digest(assets).digest)
        }
        let seal = try String(contentsOf: dir.appendingPathComponent("linux/seal.sh"), encoding: .utf8)
        for check in LinuxBuilder.sealChecks { #expect(seal.contains("&& ok \(check) ")) }
        let mode = try FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("macos/utm-workspace").path)[.posixPermissions] as? Int
        #expect(mode == 0o755)
        // The builder's identity is the library's own, fixed when it was compiled.
        #expect(BuilderIdentity.current.version == BuilderIdentity.version)
        // A Linux build's inputs are checked through the library alone.
        #expect(throws: UTMError.self) { try LinuxSource(os: .debian, release: "13", url: "https://example.invalid/debian-13-generic-arm64-20261217-2695.qcow2", build: "20261217-2695", digest: "00") }
    }
}

@Suite struct HardwareQualification {
    /// A consumer holds recorded measurements and nothing else: no executable, no stock adapter, no network
    /// service. The grades and the reasons it calculates are the ones the record was stored with.
    @Test func recordedMeasurementsAreEvaluatedByTheLibraryAlone() throws {
        let expected: [(String, QualificationGrade, String)] = [("native-metal", .pass, "metal"), ("macos-guest-metal-shim", .pass, "metal-shim"),
                                                                ("ubuntu-guest-vulkan-venus", .pass, "vulkan-venus"), ("native-cpu", .unverified, "cpu")]
        for (name, grade, backend) in expected {
            let record = try JSONDecoder().decode(QualificationRecord.self, from: Data(contentsOf: Scratch.fixtures.appendingPathComponent("qualification/records/\(name).json")))
            let result = Qualification.evaluate(record.input)
            #expect(result == record.result)
            #expect(result.grade == grade && result.gpu.status == "verified" && result.gpu.observedBackend == backend)
            #expect(result.reasons == record.result.reasons && result.metrics.map(\.reason) == record.result.metrics.map(\.reason))
        }
    }
    /// UTM_QUALIFICATION_RECORDS names a folder of runs as `utm-cli` stored them (`<run>/record.json`): each is
    /// evaluated here, and the result must be the one the CLI stored and shows. Without the variable nothing runs.
    @Test func theRecordsOfThisMacGiveTheSameGradesAndReasonsHere() throws {
        guard let folder = ProcessInfo.processInfo.environment["UTM_QUALIFICATION_RECORDS"] else { return }
        let runs = try FileManager.default.contentsOfDirectory(atPath: folder).sorted().map { URL(fileURLWithPath: folder).appendingPathComponent($0).appendingPathComponent("record.json") }.filter { FileManager.default.fileExists(atPath: $0.path) }
        #expect(!runs.isEmpty)
        var lines: [String] = []
        for file in runs {
            let record = try JSONDecoder().decode(QualificationRecord.self, from: Data(contentsOf: file))
            let result = Qualification.evaluate(record.input)
            #expect(result == record.result, "\(record.id)")
            lines.append("\(record.id)\t\(result.grade.rawValue)\t\(result.gpu.status):\(result.gpu.observedBackend)\t\(result.reasons.joined(separator: " | "))")
        }
        if let out = ProcessInfo.processInfo.environment["UTM_QUALIFICATION_REPORT"] { try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: URL(fileURLWithPath: out)) }
    }
    @Test func aConsumerSeesARegressionACPUFallbackAndAMissingReferenceInTheSameInputs() throws {
        let record = try JSONDecoder().decode(QualificationRecord.self, from: Data(contentsOf: Scratch.fixtures.appendingPathComponent("qualification/records/ubuntu-guest-vulkan-venus.json")))
        // The same run against a native baseline twice as fast: below the minimum for prompts.
        var slow = record.input
        let b = try #require(slow.baseline)
        slow.baseline = NativeBaseline(record: b.record, hardware: b.hardware, modelSHA256: b.modelSHA256, promptRate: b.promptRate * 2, generationRate: b.generationRate, gpuVerified: true, referenceValid: true)
        let regression = Qualification.evaluate(slow)
        #expect(regression.grade == .fail && regression.gpu.status == "verified" && regression.reasons[0].hasPrefix("PP512: ") && regression.reasons[0].hasSuffix("below the minimum of 60%"))
        // No layer on the GPU: a failed GPU check at the same speed.
        var cpu = record.input; cpu.evidence.layersOnGPU = 0
        #expect(Qualification.evaluate(cpu).grade == .fail && Qualification.evaluate(cpu).gpu.observedBackend == "cpu")
        // A native run that was not itself compared with the developers' rates is nothing to qualify a guest against.
        var loose = record.input
        loose.baseline = NativeBaseline(record: b.record, hardware: b.hardware, modelSHA256: b.modelSHA256, promptRate: b.promptRate, generationRate: b.generationRate, gpuVerified: true, referenceValid: false)
        #expect(Qualification.evaluate(loose).grade == .unverified)
        // Two candidates for the GPU work: the claim is not verified.
        var shared = record.input; shared.evidence.gpuCandidates = 2
        #expect(Qualification.evaluate(shared).gpu.status == "unverified" && Qualification.evaluate(shared).grade == .unverified)
        // No native run to compare with: unverified, with the measurements kept.
        var alone = record.input; alone.baseline = nil
        let unverified = Qualification.evaluate(alone)
        #expect(unverified.grade == .unverified && unverified.metrics.allSatisfy { $0.measured != nil })
        // A configuration with no record at all is unverified on every path.
        #expect(QualificationSummary.of(latest: [:]).lines.map(\.grade) == [.unverified, .unverified, .unverified, .unverified])
    }
}
