import Foundation
import Testing
@testable import UTMCore
@testable import StockUTM

// Offline tests: no virtual machine, no UTM, no network. System tools that ship with macOS are used for real.

@Suite struct InputContract {
    @Test func acceptsTheDocumentedDocument() throws {
        let dir = try Fixture.temporary()
        let loaded = try BuildConfig.load(try Fixture.writeConfig(Fixture.config, in: dir))
        #expect(loaded.pins.metal_shim.commit.count == 40 && loaded.pins.tools.uv.version == "1.0")
        #expect(Names.sha256(loaded.sha256))
    }
    @Test func theBuildersOwnConfigurationIsValidAndHoldsOnlyItsPins() throws {
        let file = Fixture.repository.appendingPathComponent("Tests/fixtures/catalog/base-image/macos/27/r1/build.toml")
        let loaded = try BuildConfig.load(file)
        #expect(loaded.pins.tools.mise.url.hasPrefix("https://") && loaded.pins.metal_shim.commit.count == 40 && loaded.pins.workspace.jupyterlab == "4.7.0")
        // No restore image, Apple build, image digest or builder commit in it.
        let text = Files.text(file) ?? ""
        for foreign in [".ipsw", "[restore]", "26C62", "builder_commit"] { #expect(!text.contains(foreign)) }
    }
    @Test(arguments: [
        (["metal_shim", "commit"], Optional<String>.none),          // a missing pin
        (["tools", "uv"], Optional<String>.none),                   // a missing tool
        (["tools", "mise", "sha256"], Optional<String>.none),
        (["metal_shim", "commit"], "main"),                         // a branch is not a pin
        (["tools", "uv", "sha256"], "abc"),
        (["tools", "mise", "archive_binary"], "../mise"),           // leaves the archive
        (["tools", "mise", "url"], "http://example.invalid/mise"),
        (["applications"], "llama.cpp"),                            // anything else
        (["catalog"], "x"),
        // The restore image and the builder's own commit are the caller's to name, not this file's.
        (["restore", "url"], "https://example.invalid/a.ipsw"),
        (["restore", "sha256"], String(repeating: "a", count: 64)),
        (["build"], "26C62"),
        (["builder", "commit"], String(repeating: "d", count: 40)),
    ])
    func refusesEverythingElse(path: [String], value: String?) throws {
        let dir = try Fixture.temporary()
        let file = try Fixture.writeConfig(Fixture.changed(path, to: value), in: dir)
        #expect(throws: UTMError.self) { try BuildConfig.load(file) }
    }
    @Test func conflictingPinsAreRefused() throws {
        let dir = try Fixture.temporary()
        let valid = Files.text(try Fixture.writeConfig(Fixture.config, in: dir)) ?? ""
        // The same pin twice with two values, and the same table twice.
        for conflict in [valid.replacingOccurrences(of: "commit = ", with: "commit = \"\(String(repeating: "d", count: 40))\"\ncommit = "),
                         valid + "\n[tools.uv]\nversion = \"2.0\"\n"] {
            let file = dir.appendingPathComponent("conflict-\(UUID().uuidString).toml")
            try conflict.write(to: file, atomically: true, encoding: .utf8)
            #expect(throws: UTMError.self) { try BuildConfig.load(file) }
        }
    }
    @Test func aDocumentThatIsNotTOMLIsRefused() throws {
        let dir = try Fixture.temporary(), file = dir.appendingPathComponent("build.toml")
        try "{\"tools\": {}}".write(to: file, atomically: true, encoding: .utf8)
        #expect(throws: UTMError.self) { try BuildConfig.load(file) }
        #expect(throws: UTMError.self) { try BuildConfig.load(dir.appendingPathComponent("absent.toml")) }
    }
    @Test func restoreIdentity() throws {
        #expect(throws: UTMError.self) { try RestoreSource(url: "http://example.invalid/a.ipsw", build: "26C62", sha256: String(repeating: "a", count: 64)) }
        #expect(throws: UTMError.self) { try RestoreSource(url: "https://example.invalid/a.img", build: "26C62", sha256: String(repeating: "a", count: 64)) }
        #expect(throws: UTMError.self) { try RestoreSource(url: "https://example.invalid/a.ipsw", build: "27.3", sha256: String(repeating: "a", count: 64)) }
        #expect(throws: UTMError.self) { try RestoreSource(url: "https://example.invalid/a.ipsw", build: "26C62", sha256: "abc") }
        #expect(try RestoreSource(url: "https://example.invalid/a.ipsw", build: "26C62", sha256: String(repeating: "A", count: 64)).sha256 == String(repeating: "a", count: 64))
    }
    @Test func appleCatalogListsTheImageForVirtualMacs() throws {
        let url = "https://updates.cdn-apple.com/x/UniversalMac_27.3.1_26C91_Restore.ipsw"
        let entry: [String: Any] = ["BuildVersion": "26C91", "FirmwareURL": url]
        let catalog: [String: Any] = ["MobileDeviceSoftwareVersionsByVersion": ["1": ["MobileDeviceSoftwareVersions": [
            "VirtualMac2,1": ["26C91": ["Restore": entry]],
            "Mac16,1": ["26C91": ["Restore": entry.merging(["FirmwareSHA1": "5069A448777FA91C545C0175EFA9FAE459804EA1"]) { $1 }]]]]]]
        let data = try PropertyListSerialization.data(fromPropertyList: catalog, format: .xml, options: 0)
        #expect(AppleRestoreCatalog.listedSHA1(catalog: data, build: "26C91", url: url) == "5069a448777fa91c545c0175efa9fae459804ea1")
        #expect(AppleRestoreCatalog.listedSHA1(catalog: data, build: "26C62", url: url) == nil)                // another build
        #expect(AppleRestoreCatalog.listedSHA1(catalog: data, build: "26C91", url: url + "x") == nil)          // another address
    }
}

@Suite struct UnsafePaths {
    func request(inputs: URL, output: URL, work: URL?) throws -> BuildRequest {
        var r = BuildRequest(restore: try RestoreSource(url: "https://example.invalid/a.ipsw", build: "26C62", sha256: String(repeating: "a", count: 64)),
                             configFile: inputs, revision: "r1", output: output, executable: "/usr/bin/true")
        r.work = work
        return r
    }
    func builder(_ data: URL) -> BaseBuilder {
        let log = StepLog(); log.quiet = true
        return BaseBuilder(runner: ScriptedRunner(), vm: FakeUTM(), data: DataRoot(data), progress: log)
    }
    @Test func aWorkspaceWithOtherFilesIsRefusedAndLeftAlone() throws {
        let dir = try Fixture.temporary(), used = dir.appendingPathComponent("used")
        try FileManager.default.createDirectory(at: used, withIntermediateDirectories: true)
        try "keep".write(to: used.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let r = try request(inputs: try Fixture.writeConfig(Fixture.config, in: dir), output: dir.appendingPathComponent("out"), work: used)
        #expect(throws: UTMError.self) { try builder(dir).validate(r) }
        #expect(Files.text(used.appendingPathComponent("notes.txt")) == "keep")
        #expect(!Files.exists(dir.appendingPathComponent("out")))
    }
    @Test func anOutputInsideTheWorkspaceIsRefused() throws {
        let dir = try Fixture.temporary()
        let inputs = try Fixture.writeConfig(Fixture.config, in: dir)
        #expect(throws: UTMError.self) { try builder(dir).validate(try request(inputs: inputs, output: dir.appendingPathComponent("job/out"), work: dir.appendingPathComponent("job"))) }
        #expect(throws: UTMError.self) { try builder(dir).validate(try request(inputs: inputs, output: dir.appendingPathComponent("job"), work: dir.appendingPathComponent("job"))) }
        // Through a symlink it is still the same folder.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("real"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("link"), withDestinationURL: dir.appendingPathComponent("real"))
        #expect(throws: UTMError.self) { try builder(dir).validate(try request(inputs: inputs, output: dir.appendingPathComponent("link/out"), work: dir.appendingPathComponent("real"))) }
    }
    @Test func anExistingOutputIsNeverOverwritten() throws {
        let dir = try Fixture.temporary(), out = dir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: out.appendingPathComponent("macos-27-arm64-r1.utm"), withIntermediateDirectories: true)
        let r = try request(inputs: try Fixture.writeConfig(Fixture.config, in: dir), output: out, work: nil)
        #expect(throws: UTMError.self) { try builder(dir).validate(r) }
        #expect(Files.isDirectory(out.appendingPathComponent("macos-27-arm64-r1.utm")))
    }
    @Test func aNewWorkspaceAndASeparateOutputAreAccepted() throws {
        let dir = try Fixture.temporary()
        let checked = try builder(dir).validate(try request(inputs: try Fixture.writeConfig(Fixture.config, in: dir), output: dir.appendingPathComponent("out"), work: dir.appendingPathComponent("job")))
        #expect(checked.work.lastPathComponent == "job")
        #expect(!Files.exists(checked.work))      // validation creates nothing
    }
    @Test func aWrongRestoreImageDigestStopsBeforeAnythingIsInstalled() throws {
        let dir = try Fixture.temporary()
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("cache"), withIntermediateDirectories: true)
        try "not a restore image".write(to: dir.appendingPathComponent("cache/a.ipsw"), atomically: true, encoding: .utf8)
        let vm = FakeUTM(); let log = StepLog(); log.quiet = true
        let b = BaseBuilder(runner: ScriptedRunner(), vm: vm, data: DataRoot(dir), progress: log)
        let wrong = try RestoreSource(url: "https://example.invalid/a.ipsw", build: "26C62", sha256: String(repeating: "f", count: 64))
        #expect(throws: UTMError.self) { try b.verifiedRestoreImage(wrong, publisherCheck: false) }
        let right = try RestoreSource(url: "https://example.invalid/a.ipsw", build: "26C62", sha256: try Digest.sha256(dir.appendingPathComponent("cache/a.ipsw")))
        #expect(try b.verifiedRestoreImage(right, publisherCheck: false).check.contains("was not compared"))
        // Apple's list does not name it: refused.
        #expect(throws: UTMError.self) { try b.verifiedRestoreImage(right, publisherCheck: true, catalog: try PropertyListSerialization.data(fromPropertyList: [String: Any](), format: .xml, options: 0)) }
        #expect(try vm.list().isEmpty)
    }
}

@Suite struct Sealing {
    let items: [String]
    init() throws { items = try SealRecord.items(inSealScript: Files.text(Fixture.guestAssets.appendingPathComponent("seal.sh")) ?? "") }
    func record(_ lines: [String]) -> String { (["guest=27.3 (26C62)"] + lines).joined(separator: "\n") + "\n" }
    var complete: [String] { items.map { "sealed \($0)" } + ["seal=complete \(items.count) 2026-12-23T11:07:50Z"] }

    @Test func theGuestScriptNamesItsItems() { #expect(items.contains("helper-password") && items.contains("build-access") && items.count >= 8) }
    @Test func aCompleteRecordIsAccepted() throws { #expect(try BaseBuilder.confirmedSeal(record(complete), items: items).lines.count == items.count + 2) }
    @Test func aMachineStoppedBeforeTheSealRanIsRefused() {
        // Stopped during the first seconds of the detached phase: only the first phase's lines are there.
        #expect(SealRecord(text: record([])).verdict(expecting: items) == .incomplete("not confirmed: \(items.joined(separator: ", "))"))
        #expect(throws: UTMError.self) { try BaseBuilder.confirmedSeal(record([]), items: items) }
    }
    @Test func aSealInterruptedHalfwayIsRefused() {
        #expect(throws: UTMError.self) { try BaseBuilder.confirmedSeal(record(Array(complete.prefix(4))), items: items) }
        #expect(throws: UTMError.self) { try BaseBuilder.confirmedSeal(record(complete.dropLast()), items: items) }       // every item, no completion
    }
    @Test func aFailedCredentialReplacementIsRefused() {
        let text = record(["sealed account-password", "seal=failed: the password of imagesetup could not be replaced"])
        guard case .failed(let why) = SealRecord(text: text).verdict(expecting: items) else { Issue.record("not reported as failed"); return }
        #expect(why.contains("imagesetup"))
        #expect(throws: UTMError.self) { try BaseBuilder.confirmedSeal(text, items: items) }
        // A completion line does not outweigh a failure, and a missing helper step is not overlooked.
        #expect(throws: UTMError.self) { try BaseBuilder.confirmedSeal(record(complete + ["seal=failed: late"]), items: items) }
        #expect(throws: UTMError.self) { try BaseBuilder.confirmedSeal(record(complete.filter { $0 != "sealed helper-password" }), items: items) }
    }
    @Test func aCompletionForFewerItemsIsRefused() {
        #expect(throws: UTMError.self) { try BaseBuilder.confirmedSeal(record(items.map { "sealed \($0)" } + ["seal=complete 2 2026-12-23T11:07:50Z"]), items: items) }
    }
    @Test func thePasswordHelperReportsAProgramEndedByASignal() {
        let feed = Fixture.guestAssets.appendingPathComponent("feed.exp").path
        func run(_ script: String) -> Int32 { SystemRunner().run("/usr/bin/expect", ["-f", feed, "P", "/bin/sh", "-c", script], input: nil, timeout: 60, environment: ["P": "x", "PATH": "/usr/bin:/bin"], directory: nil).status }
        #expect(run("exit 0") == 0)
        #expect(run("exit 3") == 3)
        #expect(run("kill -9 $$") != 0)
    }
}

@Suite struct TransportAndProbes {
    @Test func aFailedConnectionIsNotAnAnswer() {
        #expect(RemoteOutcome.classify(ProcessResult(status: 255, stderr: "ssh: connect to host 192.0.2.1 port 22: Operation timed out")) == .transport("ssh: connect to host 192.0.2.1 port 22: Operation timed out"))
        #expect(RemoteOutcome.classify(ProcessResult(status: 124, local: .timedOut)) == .transport("ssh exited 124"))
        #expect(RemoteOutcome.classify(ProcessResult(status: 70, stdout: "x")) == .exited(status: 70, stdout: "x", stderr: ""))
    }
    @Test func probeOutcomes() {
        #expect(ProbeOutcome.from(.exited(status: 0, stdout: "", stderr: "")) == .passed)
        #expect(ProbeOutcome.from(.exited(status: 70, stdout: "", stderr: "")) == .failed)
        #expect(ProbeOutcome.from(.exited(status: 69, stdout: "", stderr: "")) == .missing)
        // Neither an SSH failure nor any other status is a failed probe.
        #expect(ProbeOutcome.from(.transport("no route")).label.hasPrefix("error"))
        #expect(ProbeOutcome.from(.exited(status: 1, stdout: "", stderr: "")).label.hasPrefix("error"))
        #expect(ProbeOutcome.from(.transport("no route")) != .failed)
    }
    @Test func aFailedSSHCallIsAnErrorThatNamesTheStep() {
        let ssh = GuestSSH(user: "vmuser", host: "192.0.2.1", key: URL(fileURLWithPath: "/nonexistent"), knownHosts: URL(fileURLWithPath: "/dev/null"),
                           runner: ScriptedRunner { exe, _ in exe == "/usr/bin/ssh" ? ProcessResult(status: 255, stderr: "Connection refused") : nil })
        #expect(ssh.run("true") == .transport("Connection refused"))
        #expect(!ssh.reachable())
        #expect(throws: UTMError.self) { try ssh.require("reading the guest version", "sw_vers") }
    }
    @Test func theMissingShimIsRefusedByTheGuestLauncher() {
        // The launcher itself, run here where no shim is installed.
        guard !Files.exists(URL(fileURLWithPath: ShimBuild.guestDirectory)) else { return }
        let r = SystemRunner().run("/bin/bash", [Fixture.guestAssets.appendingPathComponent("utm-metal-shim").path, "run", "/usr/bin/true"])
        #expect(ProbeOutcome.from(RemoteOutcome.classify(r)) == .missing)
        #expect(r.stderr.contains("is not installed"))
    }
    @Test func anEmptyExpectationNeverPasses() {
        let log = StepLog(); log.quiet = true
        let v = Verifier(runner: ScriptedRunner(), vm: FakeUTM(), copies: CopyManager(runner: ScriptedRunner(), vm: FakeUTM(), data: DataRoot(URL(fileURLWithPath: "/nonexistent"))), progress: log)
        #expect(!v.check("x", "empty against empty", expected: "", observed: ""))
        #expect(v.check("x", "equal", expected: "a", observed: "a"))
        #expect(v.failures == 1)
    }
}

@Suite struct OwnedProcesses {
    @Test func onlyTheRecordedProcessIsStopped() throws {
        let runner = SystemRunner()
        let pid = try CopyManager.spawnDetached("/bin/sleep", ["60"])
        defer { kill(pid, SIGKILL) }
        let mine = try #require(OwnedProcess.record(pid: pid, runner: runner))
        // The same identifier with another start time is another process: it is not signalled.
        let reused = OwnedProcess(pid: pid, started: "Mon Jan  1 00:00:00 2001")
        #expect(!reused.stop(runner: runner))
        #expect(mine.isAlive(runner: runner))
        // The start time is kept in UTC, so the process is the same one in whatever time zone it is asked about;
        // a record of an earlier version, in local time, is still recognised.
        #expect(mine.started == OwnedProcess.startTime(of: pid, runner: runner, zone: "UTC") && mine.started != OwnedProcess.startTime(of: pid, runner: runner, zone: "Asia/Tokyo"))
        let local = try #require(OwnedProcess.startTime(of: pid, runner: runner, zone: nil))
        #expect(mine.utc == true && OwnedProcess(pid: pid, started: local).isAlive(runner: runner))
        // A marked record is never matched by a time of another zone: that would be another process of the same identifier.
        let elsewhere = try #require(OwnedProcess.startTime(of: pid, runner: runner, zone: "Asia/Tokyo"))
        #expect(!OwnedProcess(pid: pid, started: elsewhere, utc: true).isAlive(runner: runner) && !OwnedProcess(pid: pid, started: elsewhere, utc: true).stop(runner: runner))
        #expect(mine.stop(runner: runner))
        for _ in 0..<50 where mine.isAlive(runner: runner) { usleep(100_000) }
        #expect(!mine.isAlive(runner: runner))
        #expect(!mine.stop(runner: runner))      // gone: nothing is signalled
    }
}

@Suite struct Seeds {
    static let key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOx0C5cKq0mL9q1o3o0m4b1bYw3s9mV0k0m3n0r0e0p0"
    @Test func theGuestReaderAcceptsWhatTheHostWrites() throws {
        let dir = try Fixture.temporary()
        let seed = try Seed(hostname: "demo", publicKey: Seeds.key + " comment")
        #expect(seed.document.split(separator: "\n").count == 4)
        #expect(seed.publicKey == Seeds.key)
        let file = dir.appendingPathComponent("first-boot.seed"); try seed.document.write(to: file, atomically: true, encoding: .utf8)
        func guestReads(_ f: URL) -> Bool { SystemRunner().run("/bin/bash", ["-c", ". \"$1\"; read_seed \"$2\"", "_", Fixture.guestAssets.appendingPathComponent("seed.sh").path, f.path]).ok }
        #expect(guestReads(file))
        let extra = dir.appendingPathComponent("extra.seed"); try (seed.document + "run=id\n").write(to: extra, atomically: true, encoding: .utf8)
        #expect(!guestReads(extra))
    }
    @Test func unsafeValuesAreRefused() {
        #expect(throws: UTMError.self) { try Seed(hostname: "Demo VM", publicKey: Seeds.key) }
        #expect(throws: UTMError.self) { try Seed(hostname: "demo", publicKey: "command=\"id\" " + Seeds.key) }
        #expect(throws: UTMError.self) { try Seed(hostname: "demo", publicKey: "ssh-rsa AAAA") }
    }
}

@Suite struct Copies {
    func manager(_ dir: URL, _ vm: FakeUTM) -> CopyManager {
        let m = CopyManager(runner: SystemRunner(), vm: vm, data: DataRoot(dir.appendingPathComponent("data")))
        m.sleep = { _ in }
        return m
    }
    @Test func aCopyIsWritableHasItsOwnIdentityAndLeavesTheBaseAlone() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM()
        let before = try Digest.tree(base).digest
        let r = try manager(dir, vm).create(base: base, name: "demo")
        let baseConfig = try BundleConfig(bundle: base)
        #expect(r.id != baseConfig.uuid && Set(r.mac).isDisjoint(with: baseConfig.macAddresses))
        #expect(vm.machines[r.id]?.name == "demo")
        #expect(vm.machines[r.id]?.readOnlyEntries == 0)                 // never a read-only bundle in UTM
        #expect(try Digest.tree(base).digest == before)
        #expect(try Verifier.writableEntries(base) == 0)
        #expect(Files.exists(dir.appendingPathComponent("data/instances/demo/key")))
        #expect(!Files.exists(dir.appendingPathComponent("data/instances/demo/staging")))       // the clone went to UTM and is not kept
    }
    @Test func everyCopyIsADifferentMac() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        let a = try m.create(base: base, name: "one"), b = try m.create(base: base, name: "two")
        let inherited = try HardwareIdentity(config: try BundleConfig(bundle: base))
        #expect(a.baseIdentity == inherited)
        // Nothing of the base, nothing of each other: UTM identifier, hardware address, Apple machine identifier.
        for c in [a, b] {
            #expect(c.id != inherited.uuid && Set(c.mac).isDisjoint(with: inherited.mac) && c.machineIdentifier != inherited.machineIdentifier)
            #expect(vm.machines[c.id]?.machineIdentifier == c.machineIdentifier)         // what UTM received is what was recorded
        }
        #expect(a.id != b.id && Set(a.mac).isDisjoint(with: b.mac) && a.machineIdentifier != b.machineIdentifier)
        #expect(Files.text(m.keyFile("one").appendingPathExtension("pub")) != Files.text(m.keyFile("two").appendingPathExtension("pub")))
    }
    @Test func identifierReuseIsRejectedBeforeBoot() throws {
        let base = HardwareIdentity(uuid: "A", mac: ["5e:1b:20:b4:7c:95"], machineIdentifier: "m-base")
        let other = HardwareIdentity(uuid: "B", mac: ["02:00:00:00:00:01"], machineIdentifier: "m-other")
        let fresh = HardwareIdentity(uuid: "C", mac: ["02:00:00:00:00:02"], machineIdentifier: "m-fresh")
        #expect(fresh.refusal(against: [base, other]) == nil)
        #expect(HardwareIdentity(uuid: "C", mac: fresh.mac, machineIdentifier: "m-base").refusal(against: [base, other]) == "reused Apple machine identifier")
        #expect(HardwareIdentity(uuid: "C", mac: fresh.mac, machineIdentifier: "M-OTHER").refusal(against: [base, other]) == "reused Apple machine identifier")
        #expect(HardwareIdentity(uuid: "b", mac: fresh.mac, machineIdentifier: "m-fresh").refusal(against: [base, other]) == "reused UTM identifier")
        #expect(HardwareIdentity(uuid: "C", mac: ["5E:1B:20:B4:7C:95"], machineIdentifier: "m-fresh").refusal(against: [base, other]) == "reused hardware address")
        #expect(HardwareIdentity(uuid: "C", mac: [], machineIdentifier: "m-fresh").refusal(against: []) != nil)
        #expect(HardwareIdentity(uuid: "C", mac: fresh.mac, machineIdentifier: "").refusal(against: []) != nil)

        // A copy whose record names an identity another copy has is not started, and UTM is never asked to.
        let dir = try Fixture.temporary(), sealed = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        let one = try m.create(base: sealed, name: "one")
        var two = try m.create(base: sealed, name: "two")
        two.machineIdentifier = one.machineIdentifier
        try Files.writeJSON(two, to: m.directory("two").appendingPathComponent("copy.json"))
        #expect(throws: UTMError.self) { try m.start("two", waitSeconds: 1) }
        #expect(vm.machines[two.id]?.status == "stopped")
        // And one that inherited the base's identifier is not started either.
        var three = try m.create(base: sealed, name: "three")
        three.machineIdentifier = three.baseIdentity.machineIdentifier
        try Files.writeJSON(three, to: m.directory("three").appendingPathComponent("copy.json"))
        #expect(throws: UTMError.self) { try m.start("three", waitSeconds: 1) }
        #expect(vm.machines[three.id]?.status == "stopped")
    }
    @Test func aConflictingNameIsRefusedAndTheExistingCopyIsUntouched() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        let first = try m.create(base: base, name: "demo")
        let key = Files.text(m.keyFile("demo"))
        #expect(throws: UTMError.self) { try m.create(base: base, name: "demo") }
        #expect(try m.load("demo") == first)
        #expect(Files.text(m.keyFile("demo")) == key)
        #expect(vm.machines.count == 1 && vm.deleted.isEmpty)
        // A folder someone else put there is a taken name too, and stays as it is.
        let foreign = m.directory("theirs")
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
        try "theirs".write(to: foreign.appendingPathComponent("notes"), atomically: true, encoding: .utf8)
        #expect(throws: UTMError.self) { try m.create(base: base, name: "theirs") }
        #expect(Files.text(foreign.appendingPathComponent("notes")) == "theirs")
    }
    @Test func aFailedCreationRemovesOnlyWhatItMade() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        _ = try m.create(base: base, name: "kept")
        vm.importError = UTMError("UTM: the import failed")
        #expect(throws: UTMError.self) { try m.create(base: base, name: "broken") }
        #expect(!Files.exists(m.directory("broken")))                    // the reservation is released
        #expect(vm.machines.count == 1 && (try? m.load("kept")) != nil)  // the other copy and its machine are still there
        // UTM registered it under another identifier: that machine is this call's and is removed with the rest.
        vm.importError = nil; vm.importReturns = "11111111-1111-4111-8111-111111111111"
        #expect(throws: UTMError.self) { try m.create(base: base, name: "renamed") }
        #expect(vm.deleted.contains("11111111-1111-4111-8111-111111111111") && !Files.exists(m.directory("renamed")))
        #expect(vm.machines.count == 1)
        // A base that no longer matches its manifest is refused before anything is reserved for good.
        let other = try Fixture.temporary(), changed = try Fixture.sealedBase(in: other)
        Files.setWritable(changed, true); try Data([0]).write(to: changed.appendingPathComponent("Data/D.img")); Files.setWritable(changed, false)
        vm.importReturns = nil
        #expect(throws: UTMError.self) { try m.create(base: changed, name: "tampered") }
        #expect(!Files.exists(m.directory("tampered")))
    }
    @Test func cleanupChecksThatTheMachineIsStillThisCopy() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        let r = try m.create(base: base, name: "demo")
        // The identifier now belongs to a machine of another name: it is not removed, and neither is the state.
        vm.machines[r.id]?.name = "someone-elses"
        #expect(throws: UTMError.self) { try m.remove("demo") }
        #expect(vm.deleted.isEmpty && Files.exists(m.directory("demo")))
        vm.machines[r.id]?.name = "demo"; vm.machines[r.id]?.status = "started"
        #expect(throws: UTMError.self) { try m.remove("demo") }           // running: stop it first
        vm.machines[r.id]?.status = "stopped"
        try m.remove("demo")
        #expect(vm.deleted == [r.id] && !Files.exists(m.directory("demo")))
        #expect(throws: UTMError.self) { try m.load("demo") }
    }
    @Test func aCopyThatNeverAnswersOnSSHIsNotReportedReady() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        let r = try m.create(base: base, name: "demo")
        #expect(throws: UTMError.self) { try m.start("demo", waitSeconds: 1) }      // no address at all
        #expect(try m.load("demo").address == nil)
        vm.machines[r.id]?.status = "stopped"
        #expect(throws: UTMError.self) { try m.stop("nobody") }
    }
    @Test func stoppingSaysHowTheCopyStopped() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        let r = try m.create(base: base, name: "demo")
        #expect(try m.stop("demo") == .alreadyStopped)
        vm.machines[r.id]?.status = "started"
        // A guest that ignores the request keeps running: its power is cut only with explicit permission.
        do { _ = try m.stop("demo"); Issue.record("a guest that ignores the request was stopped without permission to force") }
        catch let e as UTMError { #expect(e.kind == .notPermitted) }
        #expect(vm.stopRequests == [.request] && vm.machines[r.id]?.status == "started")
        guard case .forced = try m.stop("demo", allowForce: true) else { Issue.record("a guest that ignores the request must be reported as forced"); return }
        #expect(vm.stopRequests == [.request, .request, .force])
        vm.machines[r.id]?.status = "started"; vm.stopsHonoured = [.request, .force]
        guard case .stoppedOnRequest = try m.stop("demo") else { Issue.record("not reported as stopped on request"); return }
    }
}

@Suite struct Adapter {
    @Test func valuesTravelAsArgumentsNotInTheScript() throws {
        var seen: [String] = []
        let utm = UTMApplication(runner: ScriptedRunner { exe, args in seen = args; return exe == "/usr/bin/osascript" ? ProcessResult(status: 0, stdout: "") : nil })
        let name = "x\" & (do shell script \"id\") & \""
        try utm.delete(name)
        let script = seen.enumerated().filter { $0.offset > 0 && seen[$0.offset - 1] == "-e" }.map(\.element).joined(separator: "\n")
        #expect(!script.contains("do shell script"))
        #expect(seen.last == name)
    }
    @Test func listAndProgress() throws {
        #expect(UTMApplication.parseList("A\tone\tstopped\nB\ttwo\tstarted\n") == [VMInfo(id: "A", name: "one", status: "stopped"), VMInfo(id: "B", name: "two", status: "started")])
        let utm = UTMApplication(runner: ScriptedRunner { _, _ in ProcessResult(status: 0, stdout: "true\t0,78\n") })
        let p = try utm.installProgress("A")
        #expect(p.installing && abs(p.fraction - 0.78) < 0.001)
        let refused = UTMApplication(runner: ScriptedRunner { _, _ in ProcessResult(status: 1, stderr: "execution error: Not authorized to send Apple events to UTM. (-1743)") })
        #expect(throws: UTMError.self) { try refused.list() }
    }
    @Test func theDataVolumeOfTheAttachedDiskIsFound() throws {
        let list: [String: Any] = ["Containers": [
            ["PhysicalStores": [["DeviceIdentifier": "disk3s2"]], "Volumes": [["DeviceIdentifier": "disk3s5", "Roles": ["Data"]]]],
            ["PhysicalStores": [["DeviceIdentifier": "disk4s2"]], "Volumes": [["DeviceIdentifier": "disk7s1", "Roles": ["System"]], ["DeviceIdentifier": "disk7s5", "Roles": ["Data"]]]]]]
        let data = try PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0)
        #expect(GuestDisk.dataVolume(apfsList: data, disk: "disk4") == "disk7s5")
        #expect(GuestDisk.dataVolume(apfsList: data, disk: "disk9") == nil)
    }
    @Test func theBundleDigestIsTheSameAsShasumGives() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir)
        let sh = SystemRunner().run("/bin/sh", ["-c", "cd \"$1\" && find . -type f | LC_ALL=C sort | while IFS= read -r f; do shasum -a 256 \"$f\"; done | shasum -a 256 | cut -d ' ' -f 1", "_", base.path])
        #expect(try Digest.tree(base).digest == sh.out)
    }
}

/// Regressions for defects found in review.
@Suite struct ReviewFindings {
    func quietBuilder(_ data: URL) -> BaseBuilder {
        let log = StepLog(); log.quiet = true
        return BaseBuilder(runner: ScriptedRunner(), vm: FakeUTM(), data: DataRoot(data), progress: log)
    }
    func manager(_ dir: URL, _ vm: FakeUTM, runner: CommandRunner = SystemRunner()) -> CopyManager {
        let m = CopyManager(runner: runner, vm: vm, data: DataRoot(dir.appendingPathComponent("data")))
        m.sleep = { _ in }
        return m
    }

    @Test func aValueWithATrailingLineBreakIsNotValid() {
        #expect(Names.valid("demo") && !Names.valid("demo\n"))
        #expect(Names.revision("r1") && !Names.revision("r1\n"))
        #expect(!Names.sha256(String(repeating: "a", count: 64) + "\n") && !Names.commit(String(repeating: "a", count: 40) + "\n"))
        #expect(Names.relativePath("libs/shim") && !Names.relativePath("libs/shim\n"))
        #expect(throws: UTMError.self) { try Seed(hostname: "demo\n", publicKey: Seeds.key) }
    }
    @Test func aWorkspaceInsideTheOutputFolderIsRefused() throws {
        let dir = try Fixture.temporary()
        var r = BuildRequest(restore: try RestoreSource(url: "https://example.invalid/a.ipsw", build: "26C62", sha256: String(repeating: "a", count: 64)),
                             configFile: try Fixture.writeConfig(Fixture.config, in: dir), revision: "r1", output: dir.appendingPathComponent("out"), executable: "/usr/bin/true")
        r.work = dir.appendingPathComponent("out/logs")
        #expect(throws: UTMError.self) { try quietBuilder(dir).validate(r) }
        r.work = dir.appendingPathComponent("out/elsewhere/job")
        #expect(throws: UTMError.self) { try quietBuilder(dir).validate(r) }
    }
    @Test func aWorkspaceIsHeldByOneBuildAndAFilledOneIsLeftAlone() throws {
        let dir = try Fixture.temporary()
        // A new folder: created, and gone when released unused.
        let new = try Workspace.acquire(dir.appendingPathComponent("new"))
        #expect(new.created && Files.isDirectory(new.url))
        #expect(throws: UTMError.self) { try Workspace.acquire(new.url) }                 // another build cannot adopt it
        new.release()
        #expect(!Files.exists(new.url))
        // An empty folder of the caller's: adopted once, and still there when released unused.
        let empty = dir.appendingPathComponent("empty"); try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let adopted = try Workspace.acquire(empty)
        #expect(!adopted.created)
        #expect(throws: UTMError.self) { try Workspace.acquire(empty) }
        adopted.release()
        #expect(Files.isDirectory(empty))
        #expect(try FileManager.default.contentsOfDirectory(atPath: empty.path).isEmpty)
        // A folder that was filled after it was checked: refused, and nothing in it is touched or added.
        let filled = dir.appendingPathComponent("filled"); try FileManager.default.createDirectory(at: filled, withIntermediateDirectories: true)
        try "keep".write(to: filled.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        #expect(throws: UTMError.self) { try Workspace.acquire(filled) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: filled.path) == ["notes.txt"])
        #expect(Files.text(filled.appendingPathComponent("notes.txt")) == "keep")
    }
    @Test func aGuestProgramsStatusIsNotATransportFailure() {
        // Through a working connection ssh passes on what the guest's program returned, 127 and 124 included.
        #expect(RemoteOutcome.classify(ProcessResult(status: 127, stderr: "bash: nosuch: command not found")) == .exited(status: 127, stdout: "", stderr: "bash: nosuch: command not found"))
        #expect(RemoteOutcome.classify(ProcessResult(status: 124)) == .exited(status: 124, stdout: "", stderr: ""))
        // ssh that never started, or was ended at its time limit, is no answer.
        #expect(RemoteOutcome.classify(ProcessResult(status: 127, stderr: "cannot run /usr/bin/ssh", local: .notStarted)) == .transport("cannot run /usr/bin/ssh"))
        #expect(RemoteOutcome.classify(ProcessResult(status: 124, local: .timedOut)) == .transport("ssh exited 124"))
        #expect(SystemRunner().run("/nonexistent/program", []).local == .notStarted)
        #expect(SystemRunner().run("/bin/sleep", ["5"], timeout: 0.2).local == .timedOut)
        #expect(SystemRunner().run("/bin/sh", ["-c", "exit 127"]).local == nil)
    }
    @Test func aHostKeyFileWithSpacesIsOneFileToSSH() throws {
        let file = URL(fileURLWithPath: "/tmp/utm data/100% \"mine\"/known_hosts")
        let ssh = GuestSSH(user: "vmuser", host: "192.0.2.1", key: URL(fileURLWithPath: "/nonexistent"), knownHosts: file, runner: SystemRunner())
        // ssh -G prints the configuration it would use, without connecting.
        let shown = SystemRunner().run("/usr/bin/ssh", ["-G"] + ssh.options + [ssh.destination]).stdout.split(separator: "\n").filter { $0.hasPrefix("userknownhostsfile ") }
        #expect(shown == ["userknownhostsfile \(file.path)"])
    }
    @Test func aSeedTheGuestWouldRejectIsRefusedOnTheHost() {
        #expect(throws: UTMError.self) { try Seed(hostname: "demo", publicKey: Seeds.key, instanceID: "invalid") }
        #expect(throws: UTMError.self) { try Seed(hostname: "demo", publicKey: Seeds.key, instanceID: UUID().uuidString) }   // upper case
        #expect((try? Seed(hostname: "demo", publicKey: Seeds.key)) != nil)
        // 68 base64 characters that are not an Ed25519 key in SSH's wire form.
        #expect(Seed.plainKey("ssh-ed25519 " + String(repeating: "A", count: 68)) == nil)
        #expect(Seed.plainKey("ssh-ed25519 AAAAB3NzaC1yc2EAAAAI" + String(repeating: "A", count: 44)) == nil)
        #expect(Seed.plainKey(Seeds.key) == Seeds.key)
    }
    @Test func aNameIsNotLeftReservedWhenTheCloneFails() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM()
        var failing = true
        let m = manager(dir, vm, runner: ScriptedRunner { exe, _ in exe == "/bin/cp" && failing ? ProcessResult(status: 1, stderr: "cp: No space left on device") : nil })
        #expect(throws: UTMError.self) { try m.create(base: base, name: "demo") }
        #expect(!Files.exists(m.directory("demo")) && vm.machines.isEmpty)
        failing = false
        #expect((try? m.create(base: base, name: "demo")) != nil)       // the name is free again
    }
    /// Rewrites the configuration UTM holds for a machine, as someone editing it in UTM would.
    func tamper(_ vm: FakeUTM, _ id: String, _ change: (inout BundleConfig) throws -> Void) throws {
        let bundle = try vm.registeredBundle(id)
        var config = try BundleConfig(bundle: bundle)
        try change(&config)
        try config.write(to: bundle)
    }
    @Test func aCopyWhoseRegisteredIdentityChangedInUTMIsNotStarted() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        let baseConfig = try BundleConfig(bundle: base)
        // The record still holds what the copy was given. What UTM would boot now has the base's hardware address.
        let a = try m.create(base: base, name: "address")
        try tamper(vm, a.id) { try $0.apply(name: "address", uuid: a.id, mac: baseConfig.macAddresses, machineIdentifier: a.plannedMachineIdentifier ?? BundleConfig.newMachineIdentifier()) }
        #expect(throws: UTMError.self) { try m.start("address", waitSeconds: 1) }
        // The same for the Apple machine identifier, which UTM's scripting does not report at all: the base's.
        let b = try m.create(base: base, name: "machine")
        try tamper(vm, b.id) { try $0.apply(name: "machine", uuid: b.id, mac: b.mac, machineIdentifier: baseConfig.machineIdentifier!) }
        #expect(throws: UTMError.self) { try m.start("machine", waitSeconds: 1) }
        // A configuration that cannot be read verifies nothing, so it does not start either.
        let c = try m.create(base: base, name: "unreadable")
        try Data("not a property list".utf8).write(to: try vm.registeredBundle(c.id).appendingPathComponent("config.plist"))
        #expect(throws: UTMError.self) { try m.start("unreadable", waitSeconds: 1) }
        for r in [a, b, c] { #expect(vm.machines[r.id]?.status == "stopped") }         // UTM was never asked to start them
        // An untouched copy passes the same gate (and then fails only because nothing answers on SSH in a test).
        let d = try m.create(base: base, name: "intact")
        #expect(throws: UTMError.self) { try m.start("intact", waitSeconds: 1) }
        #expect(vm.machines[d.id]?.status == "started")
    }
    @Test func anUnreadableIdentityRecordStopsCreationAndStart() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        let one = try m.create(base: base, name: "one")
        // Another copy's record is damaged: which identity it holds is no longer known.
        let two = try m.create(base: base, name: "two")
        try Data("{".utf8).write(to: m.directory("two").appendingPathComponent("copy.json"))
        #expect(throws: UTMError.self) { try m.create(base: base, name: "three") }
        #expect(!Files.exists(m.directory("three")) && vm.machines.count == 2)
        #expect(throws: UTMError.self) { try m.start("one", waitSeconds: 1) }
        #expect(vm.machines[one.id]?.status == "stopped")
        #expect(m.unreadable() == ["two"] && m.all().map(\.name) == ["one"])
        // A folder without any record is the same case, and so is a record that names another copy.
        try Files.writeJSON(two, to: m.directory("two").appendingPathComponent("copy.json"))
        try FileManager.default.createDirectory(at: m.directory("stray"), withIntermediateDirectories: true)
        #expect(throws: UTMError.self) { try m.create(base: base, name: "three") }
        try FileManager.default.removeItem(at: m.directory("stray"))
        var misnamed = two; misnamed.name = "one"
        try Files.writeJSON(misnamed, to: m.directory("two").appendingPathComponent("copy.json"))
        #expect(throws: UTMError.self) { try m.create(base: base, name: "three") }
        // Repaired: creation works again.
        try Files.writeJSON(two, to: m.directory("two").appendingPathComponent("copy.json"))
        #expect((try? m.create(base: base, name: "three")) != nil)
    }
    @Test(arguments: ["planned", "staged", "imported"])
    func anInterruptedCreationIsFinishedWithTheSameIdentityStorageAndSeed(at point: String) throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        m.checkpoint = { if $0 == point { throw CopyManager.Interruption() } }
        #expect(throws: CopyManager.Interruption.self) { try m.create(base: base, name: "demo") }
        // Nothing was cleaned up, and the plan is on disk.
        let planned = try m.load("demo")
        #expect(planned.state == .creating && planned.plannedMachineIdentifier != nil)
        let machinesAfterInterruption = vm.machines.count, importsBefore = vm.imports
        #expect(machinesAfterInterruption == (point == "imported" ? 1 : 0))
        let keyBefore = Files.text(m.keyFile("demo").appendingPathExtension("pub"))
        // An interrupted copy is not usable, and its name is not free for another base.
        #expect(throws: UTMError.self) { try m.start("demo", waitSeconds: 1) }
        let otherBase = try Fixture.sealedBase(in: try Fixture.temporary())
        #expect(throws: UTMError.self) { try m.create(base: otherBase, name: "demo") }
        #expect(try m.load("demo") == planned)
        // The retry finishes it: same identifier, hardware address, machine identifier, instance and key.
        m.checkpoint = { _ in }
        let done = try m.create(base: base, name: "demo")
        #expect(done.state == .ready && done.plannedMachineIdentifier == nil)
        #expect(done.id == planned.id && done.mac == planned.mac && done.machineIdentifier == planned.machineIdentifier && done.instanceID == planned.instanceID && done.created == planned.created)
        if point != "planned" { #expect(Files.text(m.keyFile("demo").appendingPathExtension("pub")) == keyBefore) }
        // One machine, and when UTM already held it, it was kept, not imported again.
        #expect(vm.machines.count == 1 && vm.imports == (point == "imported" ? importsBefore : importsBefore + 1))
        let registered = try BundleConfig(bundle: try vm.registeredBundle(done.id))
        #expect(try HardwareIdentity(config: registered).same(as: done.identity) && registered.name == "demo")
        // The seed in the machine is bound to the recorded instance and the copy's key.
        let seedFile = try #require((registered.plist["Drive"] as? [[String: Any]])?.last?["ImageName"] as? String)
        let mount = dir.appendingPathComponent("seed-mount"); try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        let image = try vm.registeredBundle(done.id).appendingPathComponent("Data").appendingPathComponent(seedFile).path
        #expect(SystemRunner().run("/usr/bin/hdiutil", ["attach", "-quiet", "-readonly", "-nobrowse", "-mountpoint", mount.path, image]).ok)
        let document = Files.text(mount.appendingPathComponent(Seed.fileName)) ?? ""
        SystemRunner().run("/usr/bin/hdiutil", ["detach", "-quiet", mount.path])
        #expect(document.split(separator: "\n").map(String.init) == ["utm-seed-v1", done.instanceID, "demo", (keyBefore ?? Files.text(m.keyFile("demo").appendingPathExtension("pub")) ?? "").split(separator: " ").prefix(2).joined(separator: " ")])
        #expect(!Files.exists(m.directory("demo").appendingPathComponent("staging")))
    }
    @Test func anInterruptedCreationCanBeRemovedAndItsNameUsedAgain() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        m.checkpoint = { if $0 == "imported" { throw CopyManager.Interruption() } }
        #expect(throws: CopyManager.Interruption.self) { try m.create(base: base, name: "demo") }
        let planned = try m.load("demo")
        try m.remove("demo")
        #expect(vm.deleted == [planned.id] && !Files.exists(m.directory("demo")))
        m.checkpoint = { _ in }
        let fresh = try m.create(base: base, name: "demo")
        #expect(fresh.id != planned.id)
    }
    @Test func screenSharingIsSwitchedOverSSHAndOnlyCountsWhenTheGuestConfirmsIt() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM()
        var answer = ProcessResult(status: 0, stdout: "screen_sharing=enabled service=loaded permission=granted allowed=vmuser\n")
        var commands: [String] = []
        let m = manager(dir, vm, runner: ScriptedRunner { exe, args in
            guard exe == "/usr/bin/ssh" else { return nil }
            commands.append(args.last ?? ""); return answer
        })
        var r = try m.create(base: base, name: "demo")
        #expect(!r.screenSharing)                                                        // off in a new copy
        #expect(throws: UTMError.self) { try m.setScreenSharing("demo", on: true) }      // not started: no address yet
        r.address = "192.0.2.1"; try Files.writeJSON(r, to: m.directory("demo").appendingPathComponent("copy.json"))
        #expect(try m.setScreenSharing("demo", on: true).line.hasPrefix("screen_sharing=enabled"))
        #expect(commands.last == "sudo -n /usr/local/libexec/utm-base/utm-base-desktop enable")
        #expect(try m.load("demo").screenSharing)
        // The helper recorded the switch but did not start the service (no firewall): that is not "on".
        answer = ProcessResult(status: 0, stdout: "screen_sharing=enabled service=not-loaded permission=granted\n")
        #expect(throws: UTMError.self) { try m.setScreenSharing("demo", on: true) }
        // sudo refuses, or the connection fails: an error, and the record does not change.
        answer = ProcessResult(status: 1, stderr: "sudo: a password is required")
        #expect(throws: UTMError.self) { try m.setScreenSharing("demo", on: false) }
        answer = ProcessResult(status: 255, stderr: "Connection refused")
        #expect(throws: UTMError.self) { try m.setScreenSharing("demo", on: false) }
        #expect(try m.load("demo").screenSharing)
        answer = ProcessResult(status: 0, stdout: "screen_sharing=disabled service=not-loaded permission=granted\n")
        try m.setScreenSharing("demo", on: false)
        #expect(commands.last == "sudo -n /usr/local/libexec/utm-base/utm-base-desktop disable")
        #expect(!(try m.load("demo").screenSharing))
    }
    @Test func theGuestsSudoRuleNamesOnlyTheScreenSharingHelper() throws {
        // The rule prepare.sh writes, as sudo itself reads it.
        let script = Files.text(Fixture.guestAssets.appendingPathComponent("prepare.sh")) ?? ""
        let line = try #require(script.split(separator: "\n").first { $0.contains("NOPASSWD") }.map(String.init))
        #expect(line.contains("%s ALL=(root) NOPASSWD: %s enable, %s disable, %s status") && !line.contains("ALL\\n") && script.contains("visudo -cqf"))
        let dir = try Fixture.temporary(), file = dir.appendingPathComponent("rule")
        let helper = "/usr/local/libexec/utm-base/utm-base-desktop"
        try "vmuser ALL=(root) NOPASSWD: \(helper) enable, \(helper) disable, \(helper) status\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(SystemRunner().run("/usr/sbin/visudo", ["-cqf", file.path]).ok)
    }
    @Test func aReplacementUnderTheSameNameIsADifferentMac() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        let first = try m.create(base: base, name: "demo")
        let firstKey = Files.text(m.keyFile("demo").appendingPathExtension("pub"))
        try m.remove("demo")
        let second = try m.create(base: base, name: "demo")
        #expect(second.id != first.id && Set(second.mac).isDisjoint(with: first.mac) && second.machineIdentifier != first.machineIdentifier && second.instanceID != first.instanceID)
        #expect(Files.text(m.keyFile("demo").appendingPathExtension("pub")) != firstKey)
        #expect(second.identity.refusal(against: [first.identity, second.baseIdentity]) == nil)
        #expect(vm.machines.count == 1 && vm.deleted == [first.id])
        #expect(try HardwareIdentity(config: try BundleConfig(bundle: try vm.registeredBundle(second.id))).same(as: second.identity))
    }
    @Test func aForwardWhoseRecordCannotBeSavedIsStopped() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM()
        let runner = ScriptedRunner { exe, _ in exe == "/usr/bin/nc" ? ProcessResult(status: 0) : nil }
        let m = manager(dir, vm, runner: runner)
        var r = try m.create(base: base, name: "demo")
        r.address = "192.0.2.1"; try Files.writeJSON(r, to: m.directory("demo").appendingPathComponent("copy.json"))
        var started: Int32 = 0
        // The state folder cannot be written from the moment the forward runs.
        let spawn: (String, [String]) throws -> Int32 = { _, _ in
            started = try CopyManager.spawnDetached("/bin/sleep", ["60"])
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: m.directory("demo").path)
            return started
        }
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: m.directory("demo").path); if started > 0 { _ = kill(started, SIGKILL) } }
        #expect(throws: UTMError.self) { try m.openScreenTunnel("demo", spawn: spawn) }
        #expect(started > 0)
        var gone = false
        for _ in 0..<50 where !gone { gone = OwnedProcess.startTime(of: started, runner: SystemRunner()) == nil; if !gone { Thread.sleep(forTimeInterval: 0.1) } }
        #expect(gone)
        #expect(try m.load("demo").tunnel == nil)
    }
    @Test func aListingThatFailsIsNotAnAbsentMachine() throws {
        let vm = FakeUTM()
        vm.machines["a"] = .init(name: "a", status: "stopped", readOnlyEntries: 0, machineIdentifier: "m")
        #expect(try vm.exists("a"))
        #expect(try !vm.exists("b"))
        vm.listError = UTMError("UTM: no answer")
        #expect(throws: UTMError.self) { try vm.exists("a") }
    }
    @Test func waitingIsLimitedByTimeNotByTheNumberOfRequests() {
        let vm = FakeUTM()
        vm.machines["a"] = .init(name: "a", status: "started", readOnlyEntries: 0, machineIdentifier: "m")
        vm.statusSeconds = 0.3                                  // every request to UTM is slow
        let began = Date()
        #expect(!vm.wait("a", status: "stopped", seconds: 3, sleep: { _ in }))
        // 3 s of budget at 1.3 s a round (0.3 s asked, 1 s paused): three requests, not thirty.
        #expect(vm.listCalls == 3 && Date().timeIntervalSince(began) < 2.5)
        vm.statusSeconds = 0; vm.machines["a"]?.status = "stopped"
        #expect(vm.wait("a", status: "stopped", seconds: 1, sleep: { _ in }))
    }
    @Test func theResultsAreWrittenWhenVerificationEndsOnAnError() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), report = dir.appendingPathComponent("report")
        vm.importError = UTMError("UTM: the import failed")
        let log = StepLog(); log.quiet = true
        let verifier = Verifier(runner: SystemRunner(), vm: vm, copies: manager(dir, vm), progress: log)
        #expect(throws: UTMError.self) { try verifier.verify(base: base, report: report) }
        let lines = (Files.text(report.appendingPathComponent("results.tsv")) ?? "").split(separator: "\n")
        #expect(lines.contains { $0.hasPrefix("PASS\tbase\tbundle digest equals the manifest, before the copies") })
        #expect(lines.contains { $0.hasPrefix("FAIL\t") && $0.contains("the copy could be created") })
        #expect(Files.exists(report.appendingPathComponent("shutdowns.txt")))
    }
}

/// The second review of the Swift builder: one test for each finding that code could settle.
@Suite struct SecondReview {
    func manager(_ dir: URL, _ vm: FakeUTM, runner: CommandRunner = SystemRunner()) -> CopyManager {
        let m = CopyManager(runner: runner, vm: vm, data: DataRoot(dir.appendingPathComponent("data")))
        m.sleep = { _ in }
        return m
    }
    func rewrite(_ bundle: URL, _ change: (inout [String: Any]) -> Void) throws {
        var c = try BundleConfig(bundle: bundle); change(&c.plist); try c.write(to: bundle)
    }

    // Identity

    @Test func aCopiesFolderThatCannotBeListedStopsCreationAndStart() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        let one = try m.create(base: base, name: "one")
        let instances = dir.appendingPathComponent("data/instances").path
        // Known paths in it can still be read and written, but its entries cannot be listed.
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: instances)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: instances) }
        #expect((try? m.load("one")) != nil)
        #expect(throws: UTMError.self) { try m.entries() }
        #expect(throws: UTMError.self) { try m.start("one", waitSeconds: 1) }
        #expect(vm.machines[one.id]?.status == "stopped")
        #expect(throws: UTMError.self) { try m.create(base: base, name: "two") }
        #expect(vm.machines.count == 1 && vm.imports == 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: instances)
        #expect(!Files.exists(m.directory("two")))
        #expect((try? m.create(base: base, name: "two")) != nil)
    }
    @Test func aRecordThatNamesAnotherCopyIsNotActedOn() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        let one = try m.create(base: base, name: "one"), two = try m.create(base: base, name: "two")
        // The record of "one" now sits in the folder of "two".
        try Files.writeJSON(one, to: m.directory("two").appendingPathComponent("copy.json"))
        #expect(throws: UTMError.self) { try m.load("two") }
        #expect(throws: UTMError.self) { try m.start("two", waitSeconds: 1) }
        #expect(throws: UTMError.self) { try m.stop("two") }
        #expect(throws: UTMError.self) { try m.remove("two") }
        #expect(vm.deleted.isEmpty && vm.machines[one.id]?.status == "stopped" && vm.machines[two.id]?.status == "stopped")
    }
    @Test(arguments: [nil, "", "not-an-address"] as [String?])
    func anAdapterWithoutAValidHardwareAddressPreventsBoot(_ address: String?) throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        let r = try m.create(base: base, name: "demo")
        // UTM's own configuration of the machine gains a second adapter with no usable address.
        try rewrite(try vm.registeredBundle(r.id)) {
            var nets = $0["Network"] as? [[String: Any]] ?? []
            var extra: [String: Any] = ["Mode": "Shared"]; if let address { extra["MacAddress"] = address }
            nets.append(extra); $0["Network"] = nets
        }
        #expect(throws: UTMError.self) { try HardwareIdentity(config: try BundleConfig(bundle: try vm.registeredBundle(r.id))) }
        #expect(throws: UTMError.self) { try m.start("demo", waitSeconds: 1) }
        #expect(vm.machines[r.id]?.status == "stopped")
    }

    // Recovery and cleanup

    @Test func aFailureWhileFinishingACreationKeepsTheImportedMachine() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        m.checkpoint = { if $0 == "imported" { throw CopyManager.Interruption() } }
        #expect(throws: CopyManager.Interruption.self) { try m.create(base: base, name: "demo") }
        let planned = try m.load("demo")
        m.checkpoint = { _ in }
        // The retry fails for an ordinary reason: UTM cannot be asked.
        vm.listError = UTMError("UTM: no answer")
        #expect(throws: UTMError.self) { try m.create(base: base, name: "demo") }
        vm.listError = nil
        #expect(vm.deleted.isEmpty && vm.machines[planned.id] != nil)
        #expect(try m.load("demo") == planned)
        // And for another: what UTM holds is not what was planned.
        try rewrite(try vm.registeredBundle(planned.id)) { var n = $0["Network"] as! [[String: Any]]; n[0]["MacAddress"] = "02:00:00:00:00:01"; $0["Network"] = n }
        #expect(throws: UTMError.self) { try m.create(base: base, name: "demo") }
        #expect(vm.deleted.isEmpty && vm.machines[planned.id] != nil)
        #expect(try m.load("demo") == planned)
        try rewrite(try vm.registeredBundle(planned.id)) { var n = $0["Network"] as! [[String: Any]]; n[0]["MacAddress"] = planned.mac[0]; $0["Network"] = n }
        // Finished at last: the same machine, never imported a second time.
        let done = try m.create(base: base, name: "demo")
        #expect(done.state == .ready && done.id == planned.id && done.identity == planned.identity && vm.imports == 1 && vm.machines.count == 1)
    }
    @Test func aCleanupThatFailsKeepsTheRecordThatNamesTheMachine() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        // UTM registers the machine, reports a failure, and then refuses to delete it.
        vm.importError = UTMError("UTM: the import failed"); vm.deleteError = UTMError("UTM: busy")
        #expect(throws: UTMError.self) { try m.create(base: base, name: "demo") }
        let left = try m.load("demo")
        #expect(left.state == .creating && vm.machines[left.id] != nil)
        // The removal is refused the same way, and says so instead of returning.
        #expect(throws: UTMError.self) { try m.remove("demo") }
        #expect(Files.exists(m.directory("demo")))
        // UTM answers the deletion but still lists the machine: not removed either.
        vm.deleteError = nil; vm.deleteDoesNothing = true
        #expect(throws: UTMError.self) { try m.remove("demo") }
        #expect(Files.exists(m.directory("demo")))
        #expect(try m.load("demo").id == left.id)
        vm.deleteDoesNothing = false; vm.importError = nil
        try m.remove("demo")
        #expect(vm.deleted == [left.id] && !Files.exists(m.directory("demo")))
    }
    @Test func aStateFolderThatCannotBeRemovedIsAnError() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        let r = try m.create(base: base, name: "demo")
        let instances = dir.appendingPathComponent("data/instances").path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: instances)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: instances) }
        #expect(throws: UTMError.self) { try m.remove("demo") }
        #expect(vm.deleted == [r.id] && Files.exists(m.directory("demo")))
    }
    @Test func aSuppliedKeyInterruptedBeforeItsLinkIsCompletedOnTheRetry() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        let given = dir.appendingPathComponent("mine")
        #expect(SystemRunner().run("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", given.path]).ok)
        var options = CopyManager.CreateOptions(); options.publicKey = given.appendingPathExtension("pub")
        m.checkpoint = { if $0 == "key copied" { throw CopyManager.Interruption() } }
        #expect(throws: CopyManager.Interruption.self) { try m.create(base: base, name: "demo", options: options) }
        let planned = try m.load("demo"), key = m.keyFile("demo")
        #expect(Files.exists(key.appendingPathExtension("pub")) && (try? FileManager.default.destinationOfSymbolicLink(atPath: key.path)) == nil)
        m.checkpoint = { _ in }
        // Another key is not taken in its place.
        var other = CopyManager.CreateOptions(); other.publicKey = dir.appendingPathComponent("other.pub")
        #expect(throws: UTMError.self) { try m.create(base: base, name: "demo", options: other) }
        // The retry needs no option: the record names the key. The missing link is made; nothing else changes.
        let done = try m.create(base: base, name: "demo")
        #expect(done.state == .ready && done.identity == planned.identity && done.instanceID == planned.instanceID && vm.imports == 1)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: key.path) == given.standardizedFileURL.path)
        #expect(Files.text(key.appendingPathExtension("pub")) == Files.text(given.appendingPathExtension("pub")))
        // A public key alone, for use through the SSH agent, stays supported: nothing is linked.
        let alone = dir.appendingPathComponent("agent.pub")
        try FileManager.default.copyItem(at: given.appendingPathExtension("pub"), to: alone)
        var agent = CopyManager.CreateOptions(); agent.publicKey = alone
        _ = try m.create(base: base, name: "agent", options: agent)
        #expect(Files.exists(m.keyFile("agent").appendingPathExtension("pub")) && !Files.exists(m.keyFile("agent")))
    }

    // Exclusive ownership

    @Test func bothWaysIntoAWorkspaceCompeteForOneClaim() throws {
        let url = try Fixture.temporary().appendingPathComponent("work")
        // Build A has created the folder and is paused before its claim. Build B adopts the folder.
        #expect(mkdir(url.path, 0o700) == 0)
        let b = try Workspace.acquire(url)
        let claim = url.appendingPathComponent(Workspace.claim), bClaim = Files.text(claim)
        // A goes on: it does not get the workspace, B's claim is not replaced and the folder is not removed.
        #expect(throws: UTMError.self) { try Workspace.claimed(url, created: true) }
        #expect(Files.isDirectory(url) && Files.text(claim) == bClaim && bClaim == "\(getpid())\n")
        try "b".write(to: url.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        #expect(throws: UTMError.self) { try Workspace.acquire(url) }
        #expect(Files.text(url.appendingPathComponent("b.txt")) == "b")
        b.directory.remove()
    }
    @Test func removalAndCreationOfANameExcludeEachOther() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        m.checkpoint = { if $0 == "imported" { throw CopyManager.Interruption() } }
        #expect(throws: CopyManager.Interruption.self) { try m.create(base: base, name: "demo") }
        m.checkpoint = { _ in }
        let planned = try m.load("demo")
        // Another process holds the name, as a creation or a removal does from its first step to its last.
        let held = try m.lockName("demo")
        #expect(throws: UTMError.self) { try m.remove("demo") }
        #expect(throws: UTMError.self) { try m.create(base: base, name: "demo") }
        #expect(vm.deleted.isEmpty)
        #expect(try m.load("demo") == planned)
        m.unlockName(held)
        // The lock is the same file once the copy's folder is gone, and free again.
        try m.remove("demo")
        #expect(!Files.exists(m.directory("demo")) && vm.deleted == [planned.id])
        let again = try m.lockName("demo"); m.unlockName(again)
        #expect(try m.create(base: base, name: "demo").id != planned.id)
    }

    // The seed drive

    @Test func onlyTheSeedDriveIsDetachedAndOnlyAfterTheFirstStart() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        var r = try m.create(base: base, name: "demo")
        let seed = try #require(r.seedDrive), bundle = try vm.registeredBundle(r.id)
        // The person attached two drives of their own; one looks like a seed.
        try rewrite(bundle) {
            var d = $0["Drive"] as! [[String: Any]]
            d.append(["Identifier": "EXTRA-1", "ImageName": "EXTRA-1.img", "ReadOnly": false]); d.append(["Identifier": "EXTRA-2", "ImageName": "EXTRA-2.iso", "ReadOnly": true])
            $0["Drive"] = d
        }
        #expect(try BundleConfig(bundle: bundle).drives.map(\.identifier) == ["D", seed, "EXTRA-1", "EXTRA-2"])
        #expect(throws: UTMError.self) { try m.dropSeed("demo") }                 // never started: the seed is still needed
        r.address = "192.0.2.1"; try Files.writeJSON(r, to: m.directory("demo").appendingPathComponent("copy.json"))
        vm.machines[r.id]?.status = "started"
        #expect(throws: UTMError.self) { try m.dropSeed("demo") }                 // running
        vm.machines[r.id]?.status = "stopped"
        #expect(vm.removedDrives.isEmpty)
        try m.dropSeed("demo")
        #expect(vm.removedDrives == [seed])
        #expect(try BundleConfig(bundle: bundle).drives.map(\.identifier) == ["D", "EXTRA-1", "EXTRA-2"])
        #expect(!(try m.load("demo").seedAttached))
        #expect(throws: UTMError.self) { try m.dropSeed("demo") }                 // detached already
        #expect(vm.removedDrives == [seed])
        // A record that is behind (the drive went, the record was not written) is brought up to date, and nothing is detached.
        var behind = try m.load("demo"); behind.seedAttached = true
        try Files.writeJSON(behind, to: m.directory("demo").appendingPathComponent("copy.json"))
        try m.dropSeed("demo")
        #expect(vm.removedDrives == [seed])
        #expect(!(try m.load("demo").seedAttached))
        #expect(try BundleConfig(bundle: bundle).drives.map(\.identifier) == ["D", "EXTRA-1", "EXTRA-2"])
    }
    @Test func aSeedThatCannotBeToldApartIsNotDetached() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), m = manager(dir, vm)
        var r = try m.create(base: base, name: "demo")
        r.address = "192.0.2.1"
        let bundle = try vm.registeredBundle(r.id), seed = try #require(r.seedDrive), file = m.directory("demo").appendingPathComponent("copy.json")
        // The record does not name it.
        var unnamed = r; unnamed.seedDrive = nil; try Files.writeJSON(unnamed, to: file)
        #expect(throws: UTMError.self) { try m.dropSeed("demo") }
        // Two drives carry its identifier.
        try Files.writeJSON(r, to: file)
        try rewrite(bundle) { var d = $0["Drive"] as! [[String: Any]]; d.append(["Identifier": seed, "ImageName": "x.iso", "ReadOnly": true]); $0["Drive"] = d }
        #expect(throws: UTMError.self) { try m.dropSeed("demo") }
        // The drive with its identifier is the first one, or writable: not a seed this program attached.
        try rewrite(bundle) { $0["Drive"] = [["Identifier": seed, "ImageName": "\(seed).iso", "ReadOnly": true], ["Identifier": "D", "ImageName": "D.img", "ReadOnly": false]] }
        #expect(throws: UTMError.self) { try m.dropSeed("demo") }
        try rewrite(bundle) { $0["Drive"] = [["Identifier": "D", "ImageName": "D.img", "ReadOnly": false], ["Identifier": seed, "ImageName": "\(seed).iso", "ReadOnly": false]] }
        #expect(throws: UTMError.self) { try m.dropSeed("demo") }
        #expect(vm.removedDrives.isEmpty)
        #expect(try m.load("demo").seedAttached)
    }

    // Verification

    @Test func aBaseThatIsNotItsManifestIsNeverCloned() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM(), report = dir.appendingPathComponent("report")
        Files.setWritable(base, true); try Data([0]).write(to: base.appendingPathComponent("Data/D.img")); Files.setWritable(base, false)
        let log = StepLog(); log.quiet = true
        let verifier = Verifier(runner: SystemRunner(), vm: vm, copies: manager(dir, vm), progress: log)
        #expect(try verifier.verify(base: base, report: report) == false)
        #expect(vm.imports == 0 && vm.machines.isEmpty && !Files.exists(dir.appendingPathComponent("data/instances")))
        let lines = (Files.text(report.appendingPathComponent("results.tsv")) ?? "").split(separator: "\n")
        #expect(lines.count == 2 && lines[0].hasPrefix("FAIL\tbase\tbundle digest equals the manifest"))
        // A writable base is the same case.
        let other = try Fixture.temporary(), loose = try Fixture.sealedBase(in: other)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: loose.appendingPathComponent("config.plist").path)
        #expect(try verifier.verify(base: loose, report: other.appendingPathComponent("report")) == false)
        #expect(vm.imports == 0)
    }
    @Test func twoFailedProbesAreNotAGPUPass() {
        #expect(Verifier.gpu(atBuild: "passed", now: .passed) == "passed")
        #expect(Verifier.gpu(atBuild: "passed", now: .failed) == "not passed: failed")
        #expect(Verifier.gpu(atBuild: "passed", now: .missing) == "not passed: missing")
        // The same label at the build and now, and still not a pass: the base is unqualified.
        #expect(Verifier.gpu(atBuild: "failed", now: .failed).hasPrefix("unqualified"))
        #expect(Verifier.gpu(atBuild: "missing", now: .passed).hasPrefix("unqualified"))
        #expect(Verifier.gpu(atBuild: "", now: .passed).hasPrefix("unqualified"))
    }

    // Screen Sharing

    @Test func aListenerWithoutThePermissionIsReportedAsThat() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM()
        var answer = ProcessResult(status: 0, stdout: "screen_sharing=enabled service=loaded permission=missing(0/2) allowed=vmuser\n")
        let m = manager(dir, vm, runner: ScriptedRunner { exe, _ in exe == "/usr/bin/ssh" ? answer : nil })
        var r = try m.create(base: base, name: "demo")
        r.address = "192.0.2.1"; try Files.writeJSON(r, to: m.directory("demo").appendingPathComponent("copy.json"))
        // The service listens, so the switch is on; the missing permission is a fact of its own, not a failure:
        // a person can still grant it at the copy's window.
        let listening = try m.setScreenSharing("demo", on: true)
        #expect(listening.enabled && listening.serviceLoaded && !listening.consented && listening.permission == "missing(0/2)")
        answer = ProcessResult(status: 0, stdout: "screen_sharing=enabled service=loaded permission=granted allowed=vmuser\n")
        #expect(try m.setScreenSharing("demo", on: true).consented)
    }
    @Test func aForwardCountsAsClosedOnlyWhenItsProcessEnded() throws {
        let dir = try Fixture.temporary(), base = try Fixture.sealedBase(in: dir), vm = FakeUTM()
        let off = ProcessResult(status: 0, stdout: "screen_sharing=disabled service=not-loaded permission=granted\n")
        let m = manager(dir, vm, runner: ScriptedRunner { exe, _ in exe == "/usr/bin/ssh" ? off : nil })
        m.sleep = { Thread.sleep(forTimeInterval: $0) }
        var r = try m.create(base: base, name: "demo")
        let file = m.directory("demo").appendingPathComponent("copy.json")
        r.address = "192.0.2.1"; try Files.writeJSON(r, to: file)
        // No forward was ever opened.
        #expect(try m.setScreenSharing("demo", on: false).forward == .none)
        // A running one is ended, and seen to have ended.
        let pid = try CopyManager.spawnDetached("/bin/sleep", ["60"])
        defer { if pid > 0 { _ = kill(pid, SIGKILL) } }
        let process = try #require(OwnedProcess.record(pid: pid, runner: SystemRunner()))
        r.tunnel = .init(process: process, port: 5999); try Files.writeJSON(r, to: file)
        #expect(try m.setScreenSharing("demo", on: false).forward == .closed(port: 5999))
        #expect(!process.isAlive(runner: SystemRunner()))
        #expect(try m.load("demo").tunnel == nil)
        // A record of one that ended earlier is cleared, and reported as not running, not as closed now.
        r.tunnel = .init(process: process, port: 5999); try Files.writeJSON(r, to: file)
        #expect(try m.setScreenSharing("demo", on: false).forward == .notRunning(port: 5999))
    }

    // Shared downloads, the wait budget

    @Test func twoBuildsThatNeedTheSameDownloadDoNotDisturbEachOther() throws {
        let dir = try Fixture.temporary(), content = Data("tool".utf8)
        let tool = try JSONDecoder().decode(BuilderPins.Tool.self, from: JSONSerialization.data(withJSONObject:
            ["version": "1.0", "url": "https://example.invalid/tool.tar.gz", "sha256": Digest.sha256(content), "archive_binary": "tool"]))
        let counter = NSLock(); var downloads = 0
        func builder() -> BaseBuilder {
            let log = StepLog(); log.quiet = true
            return BaseBuilder(runner: ScriptedRunner { exe, args in
                guard exe == "/usr/bin/curl", let o = args.firstIndex(of: "-o") else { return nil }
                counter.lock(); downloads += 1; counter.unlock()
                Thread.sleep(forTimeInterval: 0.4)                     // both builds would be downloading at once
                try? content.write(to: URL(fileURLWithPath: args[o + 1]))
                return ProcessResult(status: 0)
            }, vm: FakeUTM(), data: DataRoot(dir), progress: log)
        }
        let results = NSLock(); var files: [URL] = [], errors: [Error] = []
        let group = DispatchGroup()
        for b in [builder(), builder()] {
            DispatchQueue.global().async(group: group) {
                do { let f = try b.cachedTool("tool", tool); results.lock(); files.append(f); results.unlock() }
                catch { results.lock(); errors.append(error); results.unlock() }
            }
        }
        group.wait()
        #expect(errors.isEmpty && files.count == 2 && downloads == 1)
        #expect(try Data(contentsOf: dir.appendingPathComponent("cache/tool-1.0.tar.gz")) == content)
        #expect(!Files.exists(dir.appendingPathComponent("cache/tool-1.0.tar.gz.part")))
    }
    @Test func theWaitBudgetIsReadFromAClockThatOnlyRunsForwardBeforeEveryPoll() {
        let vm = FakeUTM()
        vm.machines["a"] = .init(name: "a", status: "started", readOnlyEntries: 0, machineIdentifier: "m")
        // Every pause really takes five seconds, not the one it was asked for.
        var clock: TimeInterval = 1000
        #expect(!vm.wait("a", status: "stopped", seconds: 10, sleep: { _ in clock += 5 }, now: { clock }))
        #expect(vm.listCalls == 2)                              // at 0 s and at 5 s; at 10 s the budget is spent before a third poll
        // A request that takes the whole budget leaves no further poll.
        let slow = FakeUTM(); slow.machines["a"] = vm.machines["a"]
        var t: TimeInterval = 0
        slow.onList = { t += 12 }
        #expect(!slow.wait("a", status: "stopped", seconds: 10, sleep: { _ in t += 1 }, now: { t }))
        #expect(slow.listCalls == 1)
    }
}

@Suite struct OwnerRights {
    /// First boot is what gives a copy its owner's rights: it must add the account to the administrators and stop
    /// if that did not hold, and it must never take the account out of them.
    @Test func firstBootMakesTheOwnerAnAdministratorAndNeverDemotesIt() {
        let script = Files.text(Fixture.guestAssets.appendingPathComponent("firstboot")) ?? ""
        #expect(script.contains(#"dseditgroup -o edit -a "$LOGIN" -t user admin"#))
        #expect(script.contains(#"log "$LOGIN is not an administrator"; exit 1"#))
        #expect(!script.contains(#"-d "$LOGIN" -t user admin"#))
    }

    /// The administrator check in a copy authenticates with the copy's own password without that password leaving
    /// the guest, and leaves no sudo ticket behind for a later check to pass on.
    @Test func theAdministratorCheckKeepsThePasswordInTheGuestAndLeavesNoTicket() {
        let command = Verifier.sudoWithCredential
        #expect(command.hasPrefix("sudo -k;"))
        #expect(command.hasSuffix("; sudo -k"))
        #expect(command.contains("< /var/db/utm-base/credential"))
        #expect(!command.contains("cat "))
    }
}
