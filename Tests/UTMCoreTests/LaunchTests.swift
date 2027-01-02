import Foundation
import Testing
@testable import UTMCore

/// A recipe written for one test: a folder with the guest's file and an example environment.
func recipe(_ os: Platform, env: String, in dir: URL, name: String = "demo-app") throws -> (app: ApplicationRecipe, folder: URL) {
    let folder = dir.appendingPathComponent("recipes/\(UUID().uuidString)/\(name)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let body = os == .linux ? "services:\n  a:\n    image: x@sha256:\(String(repeating: "0", count: 64))\n    ports: [\"127.0.0.1:${APP_PORT:-8080}:80\", \"127.0.0.1:${ADMIN_PORT:-9000}:90\"]\n    environment:\n      TEXT: ${APP_TEXT:-hi}\n"
                             : "[env]\n_.file = \".env\"\n[tasks.install]\nrun = \"true\"\n[tasks.start]\nrun = \"true\"\n"
    try body.write(to: folder.appendingPathComponent(os.applicationFile), atomically: true, encoding: .utf8)
    try env.write(to: folder.appendingPathComponent(".env.example"), atomically: true, encoding: .utf8)
    return (try ApplicationRecipe.load(folder: folder, os: os), folder)
}

@Suite struct NamedInterfaces {
    static let env = "APP_PORT=8080\nADMIN_PORT=9000\nAPP_TEXT=hi\n# metadata\nUTM_VAR_API={APP_PORT}/v1\nUTM_VAR_UI=https://{APP_PORT}/\nUTM_VAR_EVENTS=ws://{ADMIN_PORT}/events\nUTM_VAR_RAW=tcp://{ADMIN_PORT}\n"
    @Test func aDeclarationIsReadAsWrittenAndDefaultsToHTTP() throws {
        let d = try InterfaceDeclaration.all(in: EnvFile(text: Self.env))
        #expect(d.map(\.name) == ["API", "UI", "EVENTS", "RAW"] && d.map(\.scheme) == ["http", "https", "ws", "tcp"])
        #expect(d.map(\.portVariable) == ["APP_PORT", "APP_PORT", "ADMIN_PORT", "ADMIN_PORT"] && d.map(\.path) == ["/v1", "/", "/events", ""])
        // A comment that looks like a declaration is not one.
        #expect(try InterfaceDeclaration.all(in: EnvFile(text: "# UTM_VAR_API={PORT}/v1\nPORT=1\n")).isEmpty)
    }
    @Test func whatIsNotTheDocumentedFormIsRefused() {
        for bad in ["8080/v1", "ftp://{P}/", "{P}v1", "tcp://{P}/x", "{UTM_VAR_X}/", "{1P}/", "udp://{P}"] {
            #expect(Shared.kind { _ = try InterfaceDeclaration(key: "UTM_VAR_X", value: bad) } == .invalidInput, "\(bad)")
        }
        #expect(Shared.kind { _ = try InterfaceDeclaration.all(in: EnvFile(text: "UTM_VAR_A={P}/\nUTM_VAR_A={P}/x\n")) } == .invalidInput)
    }
    @Test func thePortIsResolvedAfterTheOverridesAndTheAddressUsesTheForwardedPort() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let app = try recipe(.linux, env: Self.env, in: dir).app
        #expect(try app.interfaces(overrides: [:]).map(\.guestPort) == [8080, 8080, 9000, 9000])
        let moved = try app.interfaces(overrides: ["APP_PORT": "8181"])
        #expect(moved.map(\.guestPort) == [8181, 8181, 9000, 9000])
        #expect(moved[0].address(clientPort: 20001) == "http://127.0.0.1:20001/v1" && moved[3].address(clientPort: 9000) == "tcp://127.0.0.1:9000")
        // Shared ports need one forward each, distinct ports one each; a recipe without interfaces needs none.
        #expect(Set(moved.map(\.guestPort)).count == 2)
        #expect(try recipe(.linux, env: "APP_PORT=8080\n", in: dir).app.interfaces(overrides: [:]).isEmpty)
    }
    @Test func aMissingReferenceOrAnInvalidPortIsRefused() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let missing = try recipe(.macos, env: "PORT=1\nUTM_VAR_API={OTHER}/\n", in: dir).app
        #expect(Shared.kind { _ = try missing.interfaces(overrides: [:]) } == .invalidInput)
        let app = try recipe(.linux, env: Self.env, in: dir).app
        for bad in ["0", "65536", "http", "", "080", " 80"] { #expect(Shared.kind { _ = try app.interfaces(overrides: ["APP_PORT": bad]) } == .invalidInput, "\(bad)") }
    }
    @Test func metadataIsNeitherASettingNorPartOfTheWorkloadEnvironment() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let app = try recipe(.linux, env: Self.env, in: dir).app
        #expect(app.declared == ["APP_PORT", "ADMIN_PORT", "APP_TEXT"])
        let env = try app.workloadEnvironment(overrides: ["APP_TEXT": "x"])
        #expect(!env.text.contains("UTM_VAR_") && env.value("APP_TEXT") == "x" && env.text.contains("# metadata"))
        #expect(Shared.kind { _ = try app.environment(overrides: ["UTM_VAR_API": "{APP_PORT}/x"]) } == .invalidInput)
        #expect(Shared.kind { _ = try LaunchInputs.prepare(application: app, overrides: [("UTM_VAR_NEW", "{APP_PORT}/")]) } == .invalidInput)
    }
}

@Suite struct LaunchInputOrder {
    @Test func theFileComesBeforeTheIndividualOverridesAndDefaultsStay() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let app = try recipe(.linux, env: NamedInterfaces.env, in: dir).app
        let inputs = try LaunchInputs.prepare(application: app, file: [("APP_TEXT", "file"), ("APP_PORT", "8100")], overrides: [("APP_TEXT", "first"), ("APP_TEXT", "last")])
        #expect(inputs.settings == ["APP_TEXT": "last", "APP_PORT": "8100"])
        let env = try app.workloadEnvironment(overrides: inputs.settings)
        #expect(env.value("APP_TEXT") == "last" && env.value("APP_PORT") == "8100" && env.value("ADMIN_PORT") == "9000")
    }
    @Test func anExtraVariableIsTakenOnlyWhereTheRuntimeDeliversIt() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let compose = try recipe(.linux, env: NamedInterfaces.env, in: dir).app, mise = try recipe(.macos, env: "PORT=8080\n", in: dir).app
        #expect(Shared.kind { _ = try LaunchInputs.prepare(application: compose, overrides: [("HF_TOKEN_FILE", "x")]) } == .invalidInput)
        #expect(try LaunchInputs.prepare(application: mise, overrides: [("OMP_NUM_THREADS", "2")]).settings == ["OMP_NUM_THREADS": "2"])
        #expect(try mise.workloadEnvironment(overrides: ["OMP_NUM_THREADS": "2"]).value("OMP_NUM_THREADS") == "2")
        #expect(Shared.kind { _ = try LaunchInputs.prepare(application: mise, overrides: [("1BAD", "x")]) } == .invalidInput)
    }
    @Test func aSecretIsANameAndAMarkAndNeverAValue() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try InstancesWithAnApplication.Setup()
        let mise = try recipe(.macos, env: "PORT=8080\n", in: dir).app
        // The mark alone is accepted, and the user is told where the value goes and who can read it.
        let inputs = try LaunchInputs.prepare(application: mise, overrides: [("PORT", "8090")], secrets: ["API_KEY"])
        #expect(inputs.secrets == ["API_KEY"] && inputs.settings == ["PORT": "8090"] && inputs.notes.count == 1)
        #expect(inputs.notes[0].contains("inside the VM over SSH") && inputs.notes[0].contains("owns this Mac") && inputs.notes[0].contains("may keep"))
        // A value for a marked name is refused by where it came from, and never repeated.
        for (how, file, overrides) in [("individual override", [], [("API_KEY", "dummy-value")]), ("environment file", [("API_KEY", "dummy-value")], [])] as [(String, [(key: String, value: String)], [(key: String, value: String)])] {
            do { _ = try LaunchInputs.prepare(application: mise, file: file, overrides: overrides, secrets: ["API_KEY"]); Issue.record("a secret value was accepted as \(how)") }
            catch let e as UTMError { #expect(e.kind == .invalidInput && e.message.contains(how) && e.message.contains("API_KEY") && !e.message.contains("dummy-value")) }
        }
        #expect(Shared.kind { _ = try LaunchInputs.prepare(application: mise, secrets: ["UTM_VAR_API"]) } == .invalidInput)
        #expect(Shared.kind { _ = try LaunchInputs.prepare(application: mise, secrets: ["1BAD"]) } == .invalidInput)
        // A caller of the library is held to the same rule by the planner.
        func plan(_ settings: [String: String], _ secrets: [String]) throws -> LaunchPlan {
            try Planner.plan(name: "demo", base: s.base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), application: mise, settings: settings, secrets: secrets, hostCores: 8, hostMemoryMiB: 16384)
        }
        do { _ = try plan(["API_KEY": "dummy-value"], ["API_KEY"]); Issue.record("the planner took a secret value") }
        catch let e as UTMError { #expect(e.kind == .invalidInput && !e.message.contains("dummy-value")) }
        let good = try plan(inputs.settings, inputs.secrets)
        #expect(good.secrets == ["API_KEY"] && good.publicSettings == ["PORT": "8090"] && good.publicArguments == ["--env", "PORT=8090"])
        #expect(try good.environment()?.value("API_KEY") == nil)
        // A plan changed after planning is refused before the name is reserved: nothing is written.
        var forged = good; forged.settings["API_KEY"] = "dummy-value"
        do { _ = try s.m.create(plan: forged, base: s.base); Issue.record("a forged plan was created") }
        catch let e as UTMError { #expect(e.kind == .invalidInput && !e.message.contains("dummy-value")) }
        #expect(!Files.exists(s.m.directory("demo")))
        // A record of an earlier version that kept such a value: it is neither shown, nor handed over, nor carried on.
        let handed = try #require(try forged.environment())
        #expect(forged.publicSettings == ["PORT": "8090"] && !handed.text.contains("dummy-value"))
        let carried = CopyManager.carried(from: forged, to: mise, changes: [:])
        #expect(carried.settings == ["PORT": "8090"] && carried.secrets == ["API_KEY"])
        #expect(CopyManager.carried(from: forged, to: mise, changes: ["API_KEY": nil]).secrets.isEmpty)
    }
    @Test func aMarkedNameIsWithheldFromTheGuestEvenWhenTheRecipeHasADefaultForIt() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try InstancesWithAnApplication.Setup()
        let app = try recipe(.macos, env: "# the token\nTOKEN=recipe-default\nPORT=8080\nUTM_VAR_API={PORT}/v1\n", in: dir).app
        let inputs = try LaunchInputs.prepare(application: app, secrets: ["TOKEN"])
        let plan = try Planner.plan(name: "demo", base: s.base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), application: app, settings: inputs.settings, secrets: inputs.secrets, hostCores: 8, hostMemoryMiB: 16384)
        let handed = try #require(try plan.environment())
        // No line for the name at all: not the default either. Everything else stays as the recipe wrote it.
        #expect(handed.value("TOKEN") == nil && !handed.text.contains("recipe-default") && handed.value("PORT") == "8080" && handed.text.contains("# the token"))
        #expect(inputs.notes[0].contains("not even the recipe's default"))
        // The same recipe without the mark hands its default over as before.
        #expect(try app.workloadEnvironment(overrides: [:]).value("TOKEN") == "recipe-default")
        // A setting that holds an interface's port cannot be marked: its port is shown and forwarded.
        for attempt in [{ _ = try LaunchInputs.prepare(application: app, secrets: ["PORT"]) },
                        { _ = try Planner.plan(name: "demo", base: s.base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), application: app, secrets: ["PORT"], hostCores: 8, hostMemoryMiB: 16384) }] as [() throws -> Void] {
            do { try attempt(); Issue.record("a port setting was marked as secret") }
            catch let e as UTMError { #expect(e.kind == .invalidInput && e.message.contains("PORT") && e.message.contains("API")) }
        }
    }
    @Test func aMalformedSecretMarkerIsRefusedEverywhereAndNeverRepeated() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try InstancesWithAnApplication.Setup()
        let app = try recipe(.macos, env: "PORT=8080\n", in: dir).app
        let dummy = "dummy-value-021"
        func plan(_ secrets: [String], application: ApplicationRecipe? = app) throws -> LaunchPlan {
            try Planner.plan(name: "demo", base: s.base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), application: application, secrets: secrets, hostCores: 8, hostMemoryMiB: 16384)
        }
        // NAME=value, a value alone, a name with a space, an empty marker: through the command line's path, the
        // library's planner with and without an application, and a second marker behind a good one.
        let malformed = ["HF_TOKEN=\(dummy)", "=\(dummy)", "\(dummy)", "HF TOKEN \(dummy)", "1\(dummy)", "HF_TOKEN=\(dummy)=more", ""]
        for marker in malformed {
            let attempts: [(String, () throws -> Void)] = [
                ("prepare", { _ = try LaunchInputs.prepare(application: app, secrets: [marker]) }),
                ("prepare, second marker", { _ = try LaunchInputs.prepare(application: app, secrets: ["API_KEY", marker]) }),
                ("plan", { _ = try plan([marker]) }),
                ("plan, second marker", { _ = try plan(["API_KEY", marker]) }),
                ("plan of a bare guest", { _ = try plan([marker], application: nil) }),
            ]
            for (how, attempt) in attempts {
                do { try attempt(); Issue.record("\(how) took a malformed marker") }
                catch let e as UTMError {
                    #expect(e.kind == .invalidInput && e.code == 2, "\(how)")
                    #expect(!e.message.contains(dummy) && !"\(e)".contains(dummy) && !String(reflecting: e).contains(dummy), "\(how): the value is in the error")
                }
            }
        }
        // The name in front of a value is named, so the user sees what to type instead; the value is not.
        do { _ = try plan(["HF_TOKEN=\(dummy)"]); Issue.record("accepted") }
        catch let e as UTMError { #expect(e.message.contains("--secret HF_TOKEN") && e.message.contains("not repeated") && !e.message.contains(dummy)) }
        // A plan whose markers were changed after planning is refused before the name is reserved: no folder, no record.
        var forged = try plan(["HF_TOKEN"]); forged.secrets = ["HF_TOKEN=\(dummy)"]
        do { _ = try s.m.create(plan: forged, base: s.base); Issue.record("a forged marker was persisted") }
        catch let e as UTMError { #expect(e.kind == .invalidInput && !e.message.contains(dummy)) }
        #expect(!Files.exists(s.m.directory("demo")))
        // Nothing of the value is anywhere under the data root: not in a record, a registry entry or a lock file.
        let root = s.m.directory("demo").deletingLastPathComponent()
        var hits: [String] = []
        if let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let u as URL in e { if let d = try? Data(contentsOf: u), d.range(of: Data(dummy.utf8)) != nil || u.lastPathComponent.contains(dummy) { hits.append(u.path) } }
        }
        #expect(hits.isEmpty, "\(hits)")
        // A well-formed plan as JSON, which is what a record and --json hold: the name, and no value anywhere.
        let good = try plan(["HF_TOKEN"])
        let json = String(decoding: try JSONEncoder().encode(good), as: UTF8.self)
        #expect(json.contains("\"HF_TOKEN\"") && !json.contains(dummy) && good.secrets == ["HF_TOKEN"])
        // The reserved prefix is still said by name: it holds no value.
        #expect(Shared.kind { _ = try plan(["UTM_VAR_API"]) } == .invalidInput)
    }
    @Test func aBareGuestTakesNoSecretMark() throws {
        let s = try InstancesWithAnApplication.Setup()
        #expect(Shared.kind { _ = try Planner.plan(name: "bare", base: s.base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), secrets: ["TOKEN"], hostCores: 8, hostMemoryMiB: 16384) } == .invalidInput)
    }
}

@Suite struct ClientPorts {
    @Test func theGuestsOwnNumberIsPreferredAndAnotherIsTakenWhenItIsInUse() throws {
        #expect(try Forwarding.assign(guestPorts: [8080, 9000], fixed: [:], isFree: { _ in true }, anyFree: { _ in 20000 }) == [8080: 8080, 9000: 9000])
        #expect(try Forwarding.assign(guestPorts: [8080, 9000], fixed: [:], isFree: { $0 != 8080 }, anyFree: { _ in 20000 }) == [8080: 20000, 9000: 9000])
        // A privileged guest port is never asked for on the Mac.
        #expect(try Forwarding.assign(guestPorts: [80], fixed: [:], isFree: { _ in true }, anyFree: { _ in 20000 }) == [80: 20000])
    }
    @Test func aFixedPortIsUsedOrRefusedWithWhatToDo() throws {
        #expect(try Forwarding.assign(guestPorts: [8080], fixed: [8080: 18080], isFree: { _ in true }, anyFree: { _ in nil }) == [8080: 18080])
        do { _ = try Forwarding.assign(guestPorts: [8080], fixed: [8080: 18080], isFree: { _ in false }, anyFree: { _ in 20000 }); Issue.record("a taken fixed port was accepted") }
        catch let e as UTMError { #expect(e.kind == .state && e.message.contains("lsof") && e.message.contains("--port 8080=")) }
        #expect(Shared.kind { _ = try Forwarding.assign(guestPorts: [8080], fixed: [7000: 17000], isFree: { _ in true }, anyFree: { _ in nil }) } == .invalidInput)
        #expect(Shared.kind { _ = try Forwarding.assign(guestPorts: [8080, 9000], fixed: [8080: 18000, 9000: 18000], isFree: { _ in true }, anyFree: { _ in nil }) } == .invalidInput)
        #expect(Shared.kind { _ = try Forwarding.assign(guestPorts: [8080], fixed: [8080: 80], isFree: { _ in true }, anyFree: { _ in nil }) } == .invalidInput)
    }
}

@Suite struct TestedCombinations {
    /// The base of the fixture with inputs a record can name.
    static func pinned(_ base: VerifiedBase, restore: String = String(repeating: "a", count: 64)) -> VerifiedBase {
        var pin = base.pin
        pin.restoreBuild = "26C62"; pin.restoreSHA256 = restore; pin.builderCommit = String(repeating: "b", count: 40); pin.buildConfigSHA256 = String(repeating: "c", count: 64)
        return VerifiedBase(pin: pin, origin: base.origin, bundle: base.bundle, treeSHA256: base.treeSHA256, archiveSHA256: base.archiveSHA256, manifestSHA256: base.manifestSHA256,
                            builderCommit: base.builderCommit, recipeCommit: base.recipeCommit, compared: base.compared, notCompared: base.notCompared)
    }
    static func record(_ base: VerifiedBase, _ app: ApplicationRecipe) -> Compatibility.Tested {
        Compatibility.Tested(base: base.pin.id, baseInputs: ["restore_build": "26C62", "restore_sha256": base.pin.restoreSHA256 ?? "", "builder_commit": base.pin.builderCommit ?? "", "build_config_sha256": base.pin.buildConfigSHA256 ?? ""],
                             application: app.id, applicationFiles: Dictionary(uniqueKeysWithValues: app.files.map { ($0.name, $0.sha256) }), runtime: base.guest.runtime, backend: base.guest.computeBackend, evidence: "https://example.invalid/result")
    }
    @Test func aCombinationIsVerifiedUntestedOrIncompatibleAndNeverGuessed() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try InstancesWithAnApplication.Setup(), base = Self.pinned(s.base)
        let mise = try recipe(.macos, env: "PORT=8080\n", in: dir).app, compose = try recipe(.linux, env: NamedInterfaces.env, in: dir).app
        let evidence = [Self.record(base, mise)]
        let yes = Compatibility.evaluate(base: base, application: mise, tested: evidence)
        #expect(yes.verdict == .verified && yes.reason.contains("example.invalid") && yes.tested.count == 1)
        let unknown = Compatibility.evaluate(base: base, application: mise, tested: [])
        #expect(unknown.verdict == .untested && unknown.remedy == nil)
        let wrong = Compatibility.evaluate(base: base, application: compose, tested: evidence)
        #expect(wrong.verdict == .incompatible && wrong.remedy != nil)
        #expect(Compatibility.evaluate(base: base, application: mise, hostArchitecture: "x86_64").verdict == .incompatible)
        // The plan refuses the incompatible pair before anything is created.
        #expect(Shared.kind { _ = try Planner.plan(name: "demo", base: s.base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), application: compose, hostCores: 8, hostMemoryMiB: 16384) } == .incompatible)
    }
    @Test func theSameNamesWithOtherContentAreUntested() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try InstancesWithAnApplication.Setup(), base = Self.pinned(s.base)
        let tested = try recipe(.macos, env: "PORT=8080\n", in: dir).app
        let evidence = [Self.record(base, tested)]
        // The same application identifier, one default changed: a local recipe of the same name, or a revision edited in place.
        let edited = try recipe(.macos, env: "PORT=8081\n", in: dir).app
        #expect(edited.id == tested.id && edited.files != tested.files)
        let a = Compatibility.evaluate(base: base, application: edited, tested: evidence)
        #expect(a.verdict == .untested && a.reason.contains("files of \(edited.id) are not the tested ones") && a.tested.count == 1)
        // The same base identifier made from another restore image.
        let b = Compatibility.evaluate(base: Self.pinned(s.base, restore: String(repeating: "d", count: 64)), application: tested, tested: evidence)
        #expect(b.verdict == .untested && b.reason.contains("restore_sha256 of the base differs"))
        // A base that does not show an input the record names: what was not compared is not equal.
        let bare = VerifiedBase(pin: try BasePin(id: base.pin.id), origin: base.origin, bundle: base.bundle, treeSHA256: base.treeSHA256, archiveSHA256: nil, manifestSHA256: base.manifestSHA256,
                                builderCommit: nil, recipeCommit: nil, compared: [], notCompared: [])
        let c = Compatibility.evaluate(base: bare, application: tested, tested: evidence)
        #expect(bare.pin.inputs.isEmpty && c.verdict == .untested && c.reason.contains("does not show"))
        // Another runtime or GPU path than the one tested, and a record that names no input of the base at all.
        func changed(runtime: String? = nil, backend: String? = nil, inputs: [String: String]? = nil) -> [Compatibility.Tested] {
            let r = evidence[0]
            return [Compatibility.Tested(base: r.base, baseInputs: inputs ?? r.baseInputs, application: r.application, applicationFiles: r.applicationFiles, runtime: runtime ?? r.runtime, backend: backend ?? r.backend, evidence: r.evidence)]
        }
        #expect(Compatibility.evaluate(base: base, application: tested, tested: changed(runtime: "Docker Compose")).verdict == .untested)
        #expect(Compatibility.evaluate(base: base, application: tested, tested: changed(backend: "vulkan-venus")).verdict == .untested)
        #expect(Compatibility.evaluate(base: base, application: tested, tested: changed(backend: "mps")).verdict == .untested)
        #expect(Compatibility.evaluate(base: base, application: tested, tested: changed(inputs: [:])).verdict == .untested)
        // A run on stock Metal, as PyTorch's MPS makes it, is a tested run of a macOS guest and is reported as such;
        // the same record with other files or another base input is no evidence, and a Linux guest has no such path.
        let stock = Compatibility.evaluate(base: base, application: tested, tested: changed(backend: "metal"))
        #expect(stock.verdict == .verified && stock.reason.contains("with mise on metal:") && !stock.reason.contains("metal-shim"))
        #expect(Compatibility.evaluate(base: base, application: edited, tested: changed(backend: "metal")).verdict == .untested)
        #expect(Compatibility.evaluate(base: Self.pinned(s.base, restore: String(repeating: "d", count: 64)), application: tested, tested: changed(backend: "metal")).verdict == .untested)
        #expect(GuestKind.ubuntu.testedBackends == ["vulkan-venus"] && GuestKind.debian.testedBackends == ["vulkan-venus"] && GuestKind.macos.testedBackends == ["metal-shim", "metal"])
        // A record that names only some inputs matches every base with those: it is not an exact match.
        let partial = Compatibility.evaluate(base: base, application: tested, tested: changed(inputs: ["restore_build": "26C62"]))
        #expect(partial.verdict == .untested && partial.reason.contains("does not name the restore_sha256"))
        #expect(Compatibility.evaluate(base: base, application: tested, tested: evidence).verdict == .verified)
    }
    @Test func theCatalogsRecordsAreReadStrictlyAndAMissingFileIsNoEvidence() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        for sub in ["base-image", "apps", "docs/results"] { try FileManager.default.createDirectory(at: dir.appendingPathComponent(sub), withIntermediateDirectories: true) }
        let catalog = try CatalogSnapshot(root: dir)
        #expect(try catalog.tested().isEmpty)
        let file = dir.appendingPathComponent(CatalogSnapshot.testedPath)
        try "[[tested]]\nbase = \"macos-27-arm64-r1\"\napplication = \"demo/1-r1\"\nruntime = \"mise\"\nbackend = \"metal-shim\"\nevidence = \"docs/results/macos-27-arm64-r1.md\"\n[tested.base_inputs]\nrestore_build = \"26C62\"\n[tested.application_files]\n\"mise.toml\" = \"00\"\n".write(to: file, atomically: true, encoding: .utf8)
        let read = try catalog.tested()
        #expect(read.count == 1 && read[0].baseInputs == ["restore_build": "26C62"] && read[0].applicationFiles == ["mise.toml": "00"] && read[0].runtime == "mise")
        try "[[tested]]\nbase = \"macos-27-arm64-r1\"\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(Shared.kind { _ = try catalog.tested() } == .invalidInput)
    }
}

@Suite struct ForwardsAndReplacement {
    final class World {
        let s: InstancesWithAnApplication.Setup, dir: URL
        var spawned: [[String]] = [], http = "200", listens = true
        var statuses: [String: String] = [:]      // by the end of the address asked; anything else gets `http`
        var asked: [[String]] = []                // every request to an interface, as its arguments
        var onProbe: () -> Void = {}
        var identities: [String: (String, String)] = [:]   // by guest address: the instance that answers there
        init() throws {
            s = try InstancesWithAnApplication.Setup(); dir = try Fixture.temporary()
            let earlier = s.guest.runner.handler
            s.guest.runner.handler = { [unowned self] exe, args in
                if exe == "/usr/bin/curl" {
                    self.asked.append(args); self.onProbe()
                    let url = args.last ?? ""
                    return ProcessResult(status: 0, stdout: self.statuses.first { url.hasSuffix($0.key) }?.value ?? self.http)
                }
                // Whichever machine is asked is the one that answers as itself.
                if exe == "/usr/bin/ssh", let who = self.identities.first(where: { args.contains("vmuser@\($0.key)") })?.value { self.s.guest.instance = who }
                if exe == "/usr/bin/ssh", args.last?.hasPrefix("nc -z") == true { self.s.guest.commands.append(args.last!); return ProcessResult(status: self.listens ? 0 : 1) }
                return earlier(exe, args)
            }
            s.m.spawnForward = { [unowned self] _, args in self.spawned.append(args); return try CopyManager.spawnDetached("/bin/sleep", ["60"]) }
            s.guest.onShutdown = { [vm = s.vm] in vm.machines.keys.forEach { vm.machines[$0]?.status = "stopped" } }
            // A machine made inside an operation is the one the guest then reports to be.
            s.m.checkpoint = { [unowned self] step in
                guard step == "imported" else { return }
                for (name, address) in [("next", "192.0.2.10"), ("third", "192.0.2.11")] {
                    if let r = try? self.s.m.load(name) { self.s.vm.addressesByID[r.id] = [address]; self.identities[address] = (r.instanceID, name); self.s.guest.instance = (r.instanceID, name) }
                }
            }
        }
        deinit { for f in (s.m.all().flatMap { $0.forwards ?? [] }) { _ = kill(f.process.pid, SIGKILL) } }
        func plan(_ name: String, _ app: ApplicationRecipe, _ settings: [String: String] = [:]) throws -> LaunchPlan {
            try Planner.plan(name: name, base: s.base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), application: app, settings: settings, resources: Resources(cpuCores: 2, memoryMiB: 8192), hostCores: 8, hostMemoryMiB: 16384)
        }
        @discardableResult func create(_ name: String, _ r: (app: ApplicationRecipe, folder: URL), _ settings: [String: String] = [:]) throws -> CopyRecord {
            let made = try s.m.create(plan: try plan(name, r.app, settings), base: s.base)
            try s.m.keepApplication(name, from: r.folder)
            s.vm.addressesByID[made.id] = ["192.0.2.9"]; s.guest.instance = (made.instanceID, name); identities["192.0.2.9"] = (made.instanceID, name)
            return made
        }
        func forwardArgument(_ args: [String]) -> String { args[(args.firstIndex(of: "-L") ?? 0) + 1] }
    }
    static let env = "PORT=28080\nADMIN=29000\nUTM_VAR_API={PORT}/v1\nUTM_VAR_UI={PORT}/\nUTM_VAR_ADMIN=tcp://{ADMIN}\n"
    /// The same without the tcp interface, which nothing can verify: a recipe that can be replaced.
    static let web = "PORT=28080\nADMIN=29000\nUTM_VAR_API={PORT}/v1\nUTM_VAR_UI={PORT}/\nUTM_VAR_ADMIN={ADMIN}/admin\n"

    @Test func startForwardsEachDistinctGuestPortOnceAndASecondStartRestoresAMissingOne() throws {
        let w = try World()
        try w.create("demo", try recipe(.macos, env: Self.env, in: w.dir), ["ADMIN": "29001"])
        let started = try w.s.m.start("demo", waitSeconds: 5)
        let c = try #require(started.connections)
        #expect(c.map(\.name) == ["API", "UI", "ADMIN"] && c.map(\.state) == [.verified, .verified, .reachable])
        #expect(w.spawned.count == 2 && w.spawned.map(w.forwardArgument).allSatisfy { $0.hasPrefix("127.0.0.1:") })
        // The tunnel goes to the effective guest port, and the address is built from the port actually forwarded.
        let forwards = try #require(try w.s.m.load("demo").forwards)
        #expect(forwards.map(\.guestPort) == [28080, 29001])
        #expect(w.forwardArgument(w.spawned[1]) == "127.0.0.1:\(forwards[1].clientPort):127.0.0.1:29001")
        #expect(c[0].address == "http://127.0.0.1:\(forwards[0].clientPort)/v1" && c[2].address == "tcp://127.0.0.1:\(forwards[1].clientPort)")
        // Nothing boots again; the forward that ended is the only one opened again.
        _ = kill(forwards[0].process.pid, SIGKILL); usleep(300_000)
        let again = try w.s.m.start("demo", waitSeconds: 5)
        #expect(again.alreadyRunning && w.spawned.count == 3 && again.connections?.allSatisfy(\.reached) == true)
        #expect(try w.s.m.load("demo").forwards?.map(\.guestPort).sorted() == [28080, 29001])
        // A restart ends the forwards and opens them again on the same client ports: their processes are gone before the ports are asked for.
        let before = try #require(try w.s.m.load("demo").forwards)
        let around = try w.s.m.restart("demo", waitSeconds: 5)
        let after = try #require(try w.s.m.load("demo").forwards)
        #expect(!around.start.alreadyRunning && before.allSatisfy { !$0.process.isAlive(runner: SystemRunner()) } && around.start.connections?.count == 3)
        #expect(Set(after.map(\.process.pid)).isDisjoint(with: before.map(\.process.pid)) && after.map(\.guestPort) == [28080, 29001])
        // Stopping the instance ends its forwards.
        _ = try w.s.m.stop("demo")
        #expect(try w.s.m.load("demo").forwards == nil)
    }
    @Test func aClientPortChangeKeepsTheMachineItsDiskAndItsSettings() throws {
        let w = try World()
        let made = try w.create("demo", try recipe(.macos, env: Self.env, in: w.dir))
        _ = try w.s.m.start("demo", waitSeconds: 5)
        let free = try #require(Network.freeLoopbackPort(in: 31000...31999))
        let moved = try w.s.m.start("demo", waitSeconds: 5, ports: [28080: free])
        #expect(moved.alreadyRunning && moved.connections?.first?.address == "http://127.0.0.1:\(free)/v1")
        let after = try w.s.m.load("demo")
        #expect(after.id == made.id && after.plan == made.plan && after.applied != nil && w.s.vm.deleted.isEmpty)
        // A fixed port that something else holds is refused before anything changes. The port is one the system
        // gave this test, so the check cannot be skipped by a port that happens to be taken.
        let held = socket(AF_INET, SOCK_STREAM, 0); defer { close(held) }
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = 0; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        #expect(withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(held, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0 && listen(held, 1) == 0)
        var bound = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        #expect(withUnsafeMutablePointer(to: &bound, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(held, $0, &length) } }) == 0)
        let taken = Int(in_port_t(bigEndian: bound.sin_port))
        #expect(taken >= 1024)
        #expect(Shared.kind { _ = try w.s.m.start("demo", waitSeconds: 5, ports: [28080: taken]) } == .state)
        #expect(try w.s.m.load("demo").forwards?.first { $0.guestPort == 28080 }?.clientPort == free)
    }
    @Test func aForwardThatEndedComesBackOnTheSameClientPort() throws {
        // The guest port's own number is in use, so another was given. Later the number is free again, and the forward ends.
        let first = try Forwarding.assign(guestPorts: [8080], fixed: [:], isFree: { $0 != 8080 }, anyFree: { _ in 20000 })
        #expect(first == [8080: 20000])
        #expect(try Forwarding.assign(guestPorts: [8080], fixed: [:], preferred: first, isFree: { _ in true }, anyFree: { _ in 20001 }) == [8080: 20000])
        // If the earlier port cannot be had, the usual order applies.
        #expect(try Forwarding.assign(guestPorts: [8080], fixed: [:], preferred: first, isFree: { $0 != 20000 }, anyFree: { _ in 20001 }) == [8080: 8080])
        // A port the user fixed is taken before any automatic choice, whatever the order of the interfaces.
        #expect(try Forwarding.assign(guestPorts: [8080, 9000], fixed: [9000: 8080], isFree: { _ in true }, anyFree: { _ in 20000 }) == [9000: 8080, 8080: 20000])
        let w = try World()
        try w.create("demo", try recipe(.macos, env: Self.env, in: w.dir))
        _ = try w.s.m.start("demo", waitSeconds: 5)
        var r = try w.s.m.load("demo")
        let other = try #require(Network.freeLoopbackPort(in: 32000...32999))
        r.forwards = r.forwards.map { $0.map { PortForward(guestPort: $0.guestPort, clientPort: $0.guestPort == 28080 ? other : $0.clientPort, process: $0.process) } }
        try w.s.m.save(r)
        _ = kill(try #require(r.forwards?.first { $0.guestPort == 28080 }).process.pid, SIGKILL); usleep(300_000)
        _ = try w.s.m.start("demo", waitSeconds: 5)
        #expect(try w.s.m.load("demo").forwards?.first { $0.guestPort == 28080 }?.clientPort == other)
        // And across a stop and a start.
        _ = try w.s.m.stop("demo"); _ = try w.s.m.start("demo", waitSeconds: 5)
        #expect(try w.s.m.load("demo").forwards?.first { $0.guestPort == 28080 }?.clientPort == other)
    }
    @Test func aPortThatAnotherProgramServesOnEveryAddressIsNotFree() throws {
        // A listener on 0.0.0.0 leaves 127.0.0.1 bindable with the option ssh uses; the port is in use all the same.
        let held = socket(AF_INET, SOCK_STREAM, 0)
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = 0; a.sin_addr.s_addr = INADDR_ANY
        #expect(withUnsafePointer(to: &a, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(held, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0 && listen(held, 16) == 0)
        var bound = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        #expect(withUnsafeMutablePointer(to: &bound, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(held, $0, &length) } }) == 0)
        let port = Int(in_port_t(bigEndian: bound.sin_port))
        let accepts = Network.loopbackAccepts(port), free = Network.loopbackPortFree(port)
        close(held)
        #expect(accepts)
        #expect(!free)
        // Free again once the listener is gone. A child process that another test starts at that moment holds a
        // copy of the listener until its own program is loaded, so the port is given a moment to be released.
        var released = false
        for _ in 0..<60 where !released { released = Network.loopbackPortFree(port); if !released { usleep(50_000) } }
        #expect(released)
    }
    /// After a start the workspace forward comes back only to JupyterLab itself. Another program on the guest port
    /// gets no forward, and the instance is started all the same.
    @Test func aStartReopensTheWorkspaceForwardOnlyToJupyterLabItself() throws {
        let w = try World()
        try w.create("demo", try recipe(.macos, env: "PORT=28080\nUTM_VAR_API={PORT}/v1\n", in: w.dir))
        w.s.m.sleep = { _ in }
        var owned = false, said: [String] = []
        w.s.m.log = { said.append($0) }
        let earlier = w.s.guest.runner.handler
        w.s.guest.runner.handler = { exe, args in
            let command = exe == "/usr/bin/ssh" ? (args.last ?? "") : ""
            if command.hasSuffix("utm-workspace status") { return ProcessResult(status: 0, stdout: "mode=web service=active port=8888 jupyterlab=4.7.0 files=/Users/vmuser/workspace") }
            if command.contains("org.utm.base.workspace") { return ProcessResult(status: owned ? 0 : 1) }       // who listens on the port
            if command.contains("/api/status") { return ProcessResult(status: 0, stdout: "403") }                // whoever it is answers 403
            return earlier(exe, args)
        }
        _ = try w.s.m.start("demo", waitSeconds: 5)
        var r = try w.s.m.load("demo")
        r.workspace = WorkspaceState(web: true); try w.s.m.save(r)
        let spawnedBefore = w.spawned.count
        // Something else holds the port and answers 403: no forward, a line that says so, and the start succeeds.
        let again = try w.s.m.start("demo", waitSeconds: 5)
        let refused = try w.s.m.load("demo")
        #expect(again.alreadyRunning && w.spawned.count == spawnedBefore && refused.workspace?.forward == nil)
        #expect(said.contains { $0.contains("the workspace forward was not opened: JupyterLab does not listen and answer") })
        // JupyterLab's own process listens: the forward is opened to the workspace port.
        owned = true
        _ = try w.s.m.start("demo", waitSeconds: 5)
        let forward = try #require(try w.s.m.load("demo").workspace?.forward)
        defer { _ = kill(forward.process.pid, SIGKILL) }
        #expect(w.spawned.count == spawnedBefore + 1 && w.forwardArgument(w.spawned.last ?? []).hasSuffix(":127.0.0.1:8888") && forward.guestPort == 8888)
        // It goes again as soon as another program has taken the port: the address is not left as the workspace.
        owned = false
        _ = try w.s.m.start("demo", waitSeconds: 5)
        let taken = try w.s.m.load("demo")
        #expect(taken.workspace?.forward == nil && !forward.process.isAlive(runner: SystemRunner()))
    }
    @Test func aStartThatBootsTheMachineDropsTheForwardsOfTheEarlierRun() throws {
        let w = try World()
        let made = try w.create("demo", try recipe(.macos, env: Self.env, in: w.dir))
        _ = try w.s.m.start("demo", waitSeconds: 5)
        let earlier = try #require(try w.s.m.load("demo").forwards)
        // The machine stops without this program: in UTM's window, or with the host.
        w.s.vm.machines[made.id]?.status = "stopped"
        let again = try w.s.m.start("demo", waitSeconds: 5)
        let now = try #require(try w.s.m.load("demo").forwards)
        #expect(!again.alreadyRunning && earlier.allSatisfy { !$0.process.isAlive(runner: SystemRunner()) })
        #expect(Set(now.map(\.process.pid)).isDisjoint(with: earlier.map(\.process.pid)))
        #expect(now.map(\.clientPort) == earlier.map(\.clientPort), "\(now.map(\.clientPort)) \(earlier.map(\.clientPort))")
    }
    @Test func aFixedPortIsKeptOnlyOnceItsForwardIsOpenAndCanBeGivenUp() throws {
        let w = try World()
        try w.create("demo", try recipe(.macos, env: Self.env, in: w.dir))
        _ = try w.s.m.start("demo", waitSeconds: 5)
        let admin = try #require(try w.s.m.load("demo").forwards?.first { $0.guestPort == 29000 }?.clientPort)
        // The port that this instance's forward of another guest port holds is not free for this one.
        #expect(Shared.kind { _ = try w.s.m.start("demo", waitSeconds: 5, ports: [28080: admin]) } == .state)
        #expect(try w.s.m.load("demo").fixedPorts == nil)
        // A forward that fails to come up leaves the earlier choice in place.
        let free = try #require(Network.freeLoopbackPort(in: 33000...33999))
        w.s.m.spawnForward = { _, _ in throw UTMError("ssh could not be started") }
        #expect(Shared.kind { _ = try w.s.m.start("demo", waitSeconds: 5, ports: [28080: free]) } != nil)
        #expect(try w.s.m.load("demo").fixedPorts == nil)
        w.s.m.spawnForward = { [unowned w] _, args in w.spawned.append(args); return try CopyManager.spawnDetached("/bin/sleep", ["60"]) }
        _ = try w.s.m.start("demo", waitSeconds: 5, ports: [28080: free])
        #expect(try w.s.m.load("demo").fixedPorts == ["28080": free])
        // Its own forward of the same guest port holds the port: the same choice again is no conflict.
        _ = try w.s.m.start("demo", waitSeconds: 5, ports: [28080: free])
        // And the choice can be given up.
        _ = try w.s.m.start("demo", waitSeconds: 5, ports: [:])
        #expect(try w.s.m.load("demo").fixedPorts == nil)
        // Chosen afresh: the guest port's own number again, not the one that was fixed.
        #expect(try w.s.m.load("demo").forwards?.first { $0.guestPort == 28080 }?.clientPort == 28080)
    }
    @Test func withoutAutostartAnUbuntuGuestIsToldNotToRestartAnythingAndNothingIsStoppedByHand() throws {
        let w = try World()
        var r = try w.create("demo", try recipe(.macos, env: Self.env, in: w.dir))
        _ = try w.s.m.start("demo", waitSeconds: 5)
        // The same record as a running Ubuntu instance without autostart, not yet handed its application.
        r = try w.s.m.load("demo")
        var plan = try #require(r.plan); plan.autostart = false
        r.plan = plan; r.guest = .ubuntu; r.sshPort = 2222; r.applied = nil
        try w.s.m.save(r)
        let session = try w.s.m.ssh(r)
        let said = try w.s.m.applyApplication(&r, session: session)
        // The restart policy is switched off for every service before the containers are made, and nothing is started.
        let override = try #require(w.s.guest.commands.firstIndex { $0.contains("compose.override.yaml") && $0.contains("config --services") && $0.contains("restart:") })
        let made = try #require(w.s.guest.commands.firstIndex { $0.contains("docker compose up --no-start") })
        #expect(override < made && !w.s.guest.commands.contains { $0.contains("docker compose up -d") })
        #expect(said.contains("autostart is off") && said.contains("docker compose start") && said.contains("reboot from inside the guest included"))
        // Stopping needs no step in the guest any more.
        _ = try? w.s.m.stop("demo")
        #expect(!w.s.guest.commands.contains { $0.contains("docker compose stop") })
    }
    @Test func aSecretPortValueIsNotRepeatedInTheError() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let app = try recipe(.macos, env: Self.env, in: dir).app
        do { _ = try LaunchInputs.prepare(application: app, overrides: [("PORT", "sentinel-token")], secrets: ["PORT"]); Issue.record("an invalid port was accepted") }
        catch let e as UTMError { #expect(e.kind == .invalidInput && !e.message.contains("sentinel-token") && e.message.contains("PORT")) }
    }
    @Test func aRetryWithOtherSecretMarksOrAutostartIsRefused() throws {
        let w = try World()
        let r = try recipe(.macos, env: Self.env, in: w.dir)
        func plan(secrets: [String] = [], autostart: Bool = true) throws -> LaunchPlan {
            try Planner.plan(name: "demo", base: w.s.base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), application: r.app, settings: ["PORT": "28085"], secrets: secrets, autostart: autostart, hostCores: 8, hostMemoryMiB: 16384)
        }
        _ = try w.s.m.create(plan: try plan(), base: w.s.base)
        #expect(try w.s.m.create(plan: try plan(), base: w.s.base).name == "demo")
        #expect(Shared.kind { _ = try w.s.m.create(plan: try plan(secrets: ["TOKEN"]), base: w.s.base) } == .conflictingInputs)
        #expect(Shared.kind { _ = try w.s.m.create(plan: try plan(autostart: false), base: w.s.base) } == .conflictingInputs)
    }
    @Test func aVerifiedReplacementIsNeverRolledBackWhenTheOldMachineCannotBeRemoved() throws {
        let w = try World()
        let r = try recipe(.macos, env: Self.web, in: w.dir)
        let old = try w.create("demo", r)
        _ = try w.s.m.start("demo", waitSeconds: 5)
        w.s.vm.deleteError = UTMError(.adapter, "UTM refused to delete")
        do { _ = try w.s.m.replace("demo", plan: try w.plan("next", r.app, ["PORT": "28091"]), base: w.s.base, applicationFolder: r.folder, readySeconds: 1); Issue.record("a failed removal was reported as success") }
        catch let e as UTMError { #expect(e.message.contains("next was verified") && e.message.contains("demo was not removed")) }
        let now = try w.s.m.load("next")
        #expect(w.s.vm.machines[now.id]?.status == "started" && w.s.vm.machines[old.id]?.status == "stopped" && Files.exists(w.s.m.directory("demo")))
    }
    @Test func reachingAnInterfaceIsNotSeeingItWork() throws {
        // What a status stands for, whatever the application: only success verifies, and a check that fails is a failure.
        #expect(InterfaceProbe.http(status: 200, path: "/", check: nil).state == .verified)
        for status in [301, 401, 404, 415] { #expect(InterfaceProbe.http(status: status, path: "/v1", check: nil).state == .reachable, "\(status)") }
        #expect(InterfaceProbe.http(status: 404, path: "/v1", check: nil).detail.contains("HTTP 404 at /v1"))
        #expect(InterfaceProbe.http(status: 503, path: "/v1", check: nil).state == .failing && InterfaceProbe.http(status: 0, path: "/v1", check: nil).state == .unreachable)
        #expect(InterfaceProbe.http(status: 404, path: "/v1", check: "/models").state == .failing && InterfaceProbe.http(status: 200, path: "/v1", check: "/models").state == .verified)
        // An ordinary HTTP answer to a WebSocket handshake is not a WebSocket.
        #expect(InterfaceProbe.webSocket(status: 101).state == .verified && InterfaceProbe.webSocket(status: 200).state == .reachable && InterfaceProbe.webSocket(status: 404).state == .reachable)
        #expect(InterfaceProbe.webSocket(status: 502).state == .failing && InterfaceProbe.webSocket(status: 0).state == .unreachable)
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let interfaces = try recipe(.macos, env: "PORT=1\nUTM_VAR_API={PORT}/v1\nUTM_VAR_EVENTS=ws://{PORT}/events\nUTM_VAR_RAW=tcp://{PORT}\n", in: dir).app.interfaces(overrides: [:])
        #expect(interfaces.allSatisfy { $0.check == nil })
        // One separator between the address and the check, whatever the declared path ends with.
        #expect(InterfaceProbe.checked("http://127.0.0.1:8080/", "/health") == "http://127.0.0.1:8080/health")
        #expect(InterfaceProbe.checked("http://127.0.0.1:8080/v1", "/models") == "http://127.0.0.1:8080/v1/models" && InterfaceProbe.checked("http://127.0.0.1:8080/v1/", "/models") == "http://127.0.0.1:8080/v1/models")
        #expect(InterfaceProbe.checked("http://127.0.0.1:8080/", nil) == "http://127.0.0.1:8080/")
    }
    @Test func aRecipeDeclaresTheCheckOfAnInterface() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let base = "PORT=8080\nUTM_VAR_API={PORT}/v1\nUTM_VAR_UI=https://{PORT}/\nUTM_VAR_EVENTS=ws://{PORT}/events\nUTM_VAR_RAW=tcp://{PORT}\n"
        // The check stands beside its interface, before or after it; the other interfaces have none.
        for text in [base + "UTM_CHECK_API=/models\n", "UTM_CHECK_API=/models\n" + base] {
            let app = try recipe(.macos, env: text, in: dir).app
            #expect(try app.interfaceDeclarations().map(\.check) == ["/models", nil, nil, nil])
            // The address a client gets is the interface's own, under an override of the port too; only the request goes to the check.
            let moved = try #require(try app.interfaces(overrides: ["PORT": "8181"]).first)
            #expect(moved.check == "/models" && moved.address(clientPort: 8181) == "http://127.0.0.1:8181/v1")
            #expect(InterfaceProbe.checked(moved.address(clientPort: 8181), moved.check) == "http://127.0.0.1:8181/v1/models")
            // Metadata: no setting, nothing for the workload, nothing a caller may give or mark.
            #expect(try !app.workloadEnvironment(overrides: [:]).text.contains("UTM_CHECK_") && !app.workloadEnvironment(overrides: [:]).text.contains("UTM_VAR_"))
            #expect(Shared.kind { _ = try LaunchInputs.prepare(application: app, overrides: [("UTM_CHECK_API", "/health")]) } == .invalidInput)
            #expect(Shared.kind { _ = try LaunchInputs.prepare(application: app, file: [("UTM_CHECK_UI", "/")]) } == .invalidInput)
            #expect(Shared.kind { _ = try LaunchInputs.prepare(application: app, secrets: ["UTM_CHECK_API"]) } == .invalidInput)
        }
        #expect(try recipe(.macos, env: base + "UTM_CHECK_UI=/index.html?x=1\n", in: dir).app.interfaces(overrides: [:]).map(\.check) == [nil, "/index.html?x=1", nil, nil])
        // Refused: no such interface, an interface that is not HTTP(S), an empty path, a whole address, another host or port, a way out of the path, twice.
        for bad in ["UTM_CHECK_OTHER=/x", "UTM_CHECK_EVENTS=/x", "UTM_CHECK_RAW=/x", "UTM_CHECK_API=", "UTM_CHECK_API=models", "UTM_CHECK_API=http://127.0.0.1:9/models", "UTM_CHECK_API=https://example.org/",
                    "UTM_CHECK_API=//example.org/models", "UTM_CHECK_API=/a b", "UTM_CHECK_API=/@example.org", "UTM_CHECK_API=/../admin", "UTM_CHECK_API=/a/../../b", "UTM_CHECK_API=/x#y", "UTM_CHECK_API=/a\\b",
                    "UTM_CHECK_API=/models\nUTM_CHECK_API=/health", "UTM_CHECK_=/x"] {
            // The recipe of an instance that exists already is not refused for such a line: the line is left out.
            #expect(try recipe(.macos, env: base + bad + "\n", in: dir).app.interfaces(overrides: [:], stored: true).map(\.check).contains("/health") == false, "\(bad)")
            let app = try recipe(.macos, env: base + bad + "\n", in: dir).app
            #expect(Shared.kind { _ = try app.interfaces(overrides: [:]) } == .invalidInput, "\(bad)")
            #expect(Shared.kind { _ = try LaunchInputs.prepare(application: app) } == .invalidInput, "\(bad)")
        }
        // An interface whose address ends in a query or a fragment takes no check: the path would not be asked.
        for address in ["{PORT}/v1?x=1", "{PORT}/v1#top"] {
            let app = try recipe(.macos, env: "PORT=8080\nUTM_VAR_API=\(address)\nUTM_CHECK_API=/models\n", in: dir).app
            #expect(Shared.kind { _ = try app.interfaces(overrides: [:]) } == .invalidInput, "\(address)")
            #expect(try app.interfaces(overrides: [:], stored: true).map(\.check) == [nil], "\(address)")
        }
        // A comment declares nothing.
        #expect(try recipe(.macos, env: base + "# UTM_CHECK_API=/models\n", in: dir).app.interfaces(overrides: [:]).allSatisfy { $0.check == nil })
    }
    @Test func eachInterfaceIsReportedOnItsOwn() throws {
        let w = try World()
        try w.create("demo", try recipe(.macos, env: Self.env, in: w.dir))
        w.http = "503"
        var c = try #require(try w.s.m.start("demo", waitSeconds: 5).connections)
        // The HTTP interfaces respond with a failure; the TCP one accepts a connection, which verifies nothing. The instance stays up.
        #expect(c.map(\.state) == [.failing, .failing, .reachable] && c.allSatisfy { !$0.ready } && c[0].detail.contains("503"))
        #expect(w.s.vm.machines.values.first?.status == "started")
        // The first-boot case: the API's address answers 404 and the web interface 415. Neither is called ready.
        w.statuses = ["/v1": "404", "/": "415"]
        c = try w.s.m.connections("demo")
        #expect(c.map(\.state) == [.reachable, .reachable, .reachable] && c.allSatisfy { !$0.ready } && c[0].detail.contains("not verified") && c[1].detail.contains("415"))
        w.listens = false
        #expect(try w.s.m.connections("demo").allSatisfy { $0.state == .unreachable && !$0.listening })
    }
    @Test func theCheckOfTheSelectedRecipeDecidesOnStartStatusAndRestart() throws {
        let w = try World()
        try w.create("demo", try recipe(.macos, env: Self.env + "UTM_CHECK_API=/models\nUTM_CHECK_UI=/props\n", in: w.dir))
        // The API's own address answers 404 and the page's 415; the checks are what is asked, and they decide each for its interface.
        w.statuses = ["/v1": "404", "/v1/models": "200", ":28080/props": "404", "/": "415"]
        var c = try #require(try w.s.m.start("demo", waitSeconds: 5).connections)
        #expect(c.map(\.state) == [.verified, .failing, .reachable] && c[0].detail.contains("/v1/models") && c[1].detail.contains("did not pass"))
        // The client's address is the interface's own; one separator joins it to the check, whatever it ends with.
        #expect(c[0].address == "http://127.0.0.1:28080/v1" && c[1].address == "http://127.0.0.1:28080/")
        #expect(w.asked.contains { $0.last?.hasSuffix("/v1/models") == true } && w.asked.contains { $0.last?.hasSuffix(":28080/props") == true } && !w.asked.contains { $0.last?.contains("//props") == true })
        // One literal address per check: curl expands no brackets or braces of a path.
        #expect(w.asked.allSatisfy { $0.contains("--globoff") })
        // No request other than a plain GET of the check: no method, header or body of the recipe's.
        #expect(!w.asked.contains { $0.contains("-X") || $0.contains("-H") || $0.contains("-d") })
        // A later look and a restart ask the same, with nothing given by the caller.
        w.statuses = ["/v1": "404", "/v1/models": "200", ":28080/props": "200", "/": "415"]
        #expect(try w.s.m.connections("demo").map(\.state) == [.verified, .verified, .reachable])
        c = try #require(try w.s.m.restart("demo", waitSeconds: 5).start.connections)
        #expect(c.map(\.state) == [.verified, .verified, .reachable])
        w.statuses = ["/v1": "200", "/v1/models": "404", ":28080/props": "200", "/": "200"]
        #expect(try w.s.m.connections("demo").map(\.state) == [.failing, .verified, .reachable])
    }
    @Test func aCheckKeptByAnEarlierVersionIsReadAndNeverUsed() throws {
        let w = try World()
        try w.create("demo", try recipe(.macos, env: Self.env, in: w.dir))
        _ = try w.s.m.start("demo", waitSeconds: 5)
        // The record of an instance that was started with --check by an earlier version: it names a path for the API.
        let file = w.s.m.directory("demo").appendingPathComponent("copy.json")
        var record = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        record["checks"] = ["API": "/models", "GONE": "/x"]
        // The same earlier version took UTM_CHECK_* as a variable of the user's own and kept it with the plan's settings.
        var plan = try #require(record["plan"] as? [String: Any])
        plan["settings"] = ["UTM_CHECK_API": "/models", "UTM_CHECK_OTHER": "http://example.org/"]
        record["plan"] = plan
        try JSONSerialization.data(withJSONObject: record).write(to: file)
        // It loads, and its recipe declares no check: the interface's own address is asked, not the kept path.
        w.asked = []
        w.statuses = ["/v1": "404", "/v1/models": "200", "/": "200"]
        #expect(try w.s.m.load("demo").name == "demo")
        // The recipe kept with the instance may itself hold such a name as a default of that time, for no interface at all.
        var application = try #require(plan["application"] as? [String: Any])
        application["defaults"] = (application["defaults"] as? String ?? "") + "UTM_CHECK_OTHER=custom\n"
        plan["application"] = application
        record["plan"] = plan
        try JSONSerialization.data(withJSONObject: record).write(to: file)
        // The kept names are no settings any more: the plan still gives its interfaces and its environment, without them.
        let kept = try #require(try w.s.m.load("demo").plan)
        #expect(kept.publicSettings.isEmpty && kept.publicArguments.isEmpty)
        #expect(try kept.interfaces().allSatisfy { $0.check == nil })
        #expect(try kept.application?.workloadEnvironment(overrides: kept.publicSettings).text.contains("UTM_CHECK_") == false)
        #expect(try w.s.m.connections("demo").map(\.state) == [.reachable, .verified, .reachable])
        #expect(!w.asked.contains { $0.last?.hasSuffix("/v1/models") == true })
        let c = try #require(try w.s.m.restart("demo", waitSeconds: 5).start.connections)
        #expect(c.map(\.state) == [.reachable, .verified, .reachable] && !w.asked.contains { $0.last?.hasSuffix("/v1/models") == true })

    }
    @Test func aWebSocketInterfaceIsVerifiedOnlyByTheHandshake() throws {
        let w = try World()
        try w.create("demo", try recipe(.macos, env: "PORT=28080\nUTM_VAR_EVENTS=ws://{PORT}/events\n", in: w.dir))
        var c = try #require(try w.s.m.start("demo", waitSeconds: 5).connections)
        #expect(c.map(\.state) == [.reachable] && c[0].detail.contains("plain HTTP 200"))
        #expect(w.asked.last?.contains("Upgrade: websocket") == true && w.asked.last?.last?.hasPrefix("http://127.0.0.1:") == true)
        w.http = "101"
        c = try w.s.m.connections("demo")
        #expect(c.map(\.state) == [.verified])
    }
    @Test func twoGuestPortsOnOneClientPortAreRefusedBeforeAnythingIsBuilt() throws {
        let w = try World()
        try w.create("demo", try recipe(.macos, env: Self.env, in: w.dir))
        // Refused for a stopped instance too: nothing boots.
        do { _ = try w.s.m.start("demo", waitSeconds: 5, ports: [28080: 18090, 29000: 18090]); Issue.record("one client port was taken for two guest ports") }
        catch let e as UTMError { #expect(e.kind == .invalidInput && e.message.contains("18090") && e.message.contains("28080") && e.message.contains("29000") && e.message.contains("--port")) }
        #expect(w.s.vm.machines.values.allSatisfy { $0.status == "stopped" } && w.spawned.isEmpty)
        #expect(try w.s.m.load("demo").fixedPorts == nil)
    }
    @Test func aReplacementIsANewMachineAndTheOldOneGoesOnlyAfterItIsVerified() throws {
        let w = try World()
        let r = try recipe(.macos, env: Self.web, in: w.dir)
        let old = try w.create("demo", r, ["PORT": "28081"])
        _ = try w.s.m.start("demo", waitSeconds: 5)
        var order: [String] = []
        w.s.vm.onList = { [vm = w.s.vm] in
            let running = vm.machines.values.filter { $0.status == "started" }.map(\.name)
            if running.count > 1 { order.append("both ran: \(running)") }
        }
        let carried = CopyManager.carried(from: try #require(old.plan), to: r.app, changes: ["ADMIN": "29005"])
        #expect(carried.settings == ["PORT": "28081", "ADMIN": "29005"] && carried.dropped.isEmpty)
        let done = try w.s.m.replace("demo", plan: try w.plan("next", r.app, carried.settings), base: w.s.base, applicationFolder: r.folder, readySeconds: 1)
        #expect(done.removed == "demo" && order.isEmpty)
        let now = try w.s.m.load("next")
        #expect(now.id != old.id && now.instanceID != old.instanceID && now.mac != old.mac)
        #expect(w.s.vm.deleted == [old.id] && w.s.vm.machines[now.id]?.status == "started" && !Files.exists(w.s.m.directory("demo")))
        #expect(done.start.connections?.map(\.guestPort) == [28081, 28081, 29005] && done.start.connections?.allSatisfy(\.ready) == true)
        // The same name is refused: the old machine exists until the new one is verified.
        #expect(Shared.kind { _ = try w.s.m.replace("next", plan: try w.plan("next", r.app), base: w.s.base, applicationFolder: r.folder) } == .invalidInput)
    }
    @Test func aReplacementThatIsOnlyReachedIsNotKeptAndACheckDecides() throws {
        let w = try World()
        let r = try recipe(.macos, env: Self.web, in: w.dir)
        let old = try w.create("demo", r)
        _ = try w.s.m.start("demo", waitSeconds: 5)
        // The API's own address answers 404, as an API base address does. Everything else works.
        w.statuses = ["/v1": "404"]
        do { _ = try w.s.m.replace("demo", plan: try w.plan("next", r.app, ["PORT": "28092"]), base: w.s.base, applicationFolder: r.folder, readySeconds: 0); Issue.record("a replacement that was only reached was kept") }
        catch let e as UTMError { #expect(e.message.contains("API is not verified") && e.message.contains("declares no check") && e.message.contains("UI verified") && e.message.contains("runs again")) }
        #expect(w.s.vm.machines[old.id]?.status == "started" && w.s.vm.machines.count == 1 && !Files.exists(w.s.m.directory("next")) && !w.s.vm.deleted.contains(old.id))
        // The replacement recipe declares the check, and it decides: one that fails keeps the original, whatever else works.
        let checked = try recipe(.macos, env: Self.web + "UTM_CHECK_API=/models\n", in: w.dir, name: "demo-checked")
        w.statuses = ["/v1": "404", "/v1/models": "500"]
        #expect(Shared.kind { _ = try w.s.m.replace("demo", plan: try w.plan("next", checked.app, ["PORT": "28092"]), base: w.s.base, applicationFolder: checked.folder, readySeconds: 0) } == .guest)
        #expect(w.s.vm.machines[old.id]?.status == "started" && !Files.exists(w.s.m.directory("next")))
        w.statuses = ["/v1": "404", "/v1/models": "200"]
        let done = try w.s.m.replace("demo", plan: try w.plan("next", checked.app, ["PORT": "28092"]), base: w.s.base, applicationFolder: checked.folder, readySeconds: 0)
        #expect(done.removed == "demo" && done.start.connections?.allSatisfy(\.ready) == true && w.s.vm.deleted.last == old.id)
        // The client's address follows the port override; the check went to the same port.
        #expect(done.start.connections?.first?.address?.hasSuffix("/v1") == true && w.asked.contains { $0.last?.hasSuffix("/v1/models") == true })
        // The check is the new recipe's own: a replacement by the recipe without one has nothing to verify its API by and is not kept.
        do { _ = try w.s.m.replace("next", plan: try w.plan("third", r.app, ["PORT": "28093"]), base: w.s.base, applicationFolder: r.folder, readySeconds: 0); Issue.record("the old instance's check went over to another recipe") }
        catch let e as UTMError { #expect(e.message.contains("declares no check")) }
        #expect(try w.s.m.replace("next", plan: try w.plan("third", checked.app, ["PORT": "28093"]), base: w.s.base, applicationFolder: checked.folder, readySeconds: 0).removed == "next")
    }
    @Test func aPlanThatCannotBeVerifiedAndAnInstanceWithAttachedDataAreRefusedBeforeAnythingIsMade() throws {
        let w = try World()
        let r = try recipe(.macos, env: Self.env, in: w.dir), web = try recipe(.macos, env: Self.web, in: w.dir)
        let old = try w.create("demo", web)
        _ = try w.s.m.start("demo", waitSeconds: 5)
        let imports = w.s.vm.imports
        // A tcp interface can be reached and never verified.
        do { _ = try w.s.m.replace("demo", plan: try w.plan("next", r.app), base: w.s.base, applicationFolder: r.folder); Issue.record("a plan with a tcp interface was taken") }
        catch let e as UTMError { #expect(e.kind == .notPermitted && e.message.contains("ADMIN") && e.message.contains("nothing was changed")) }
        // Without autostart nothing would run that could be verified: the original is not given up for that.
        let manual = try Planner.plan(name: "next", base: w.s.base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), application: web.app, settings: ["PORT": "28097"], autostart: false, resources: Resources(cpuCores: 2, memoryMiB: 8192), hostCores: 8, hostMemoryMiB: 16384)
        do { _ = try w.s.m.replace("demo", plan: manual, base: w.s.base, applicationFolder: web.folder); Issue.record("an unverifiable manual-start replacement was taken") }
        catch let e as UTMError { #expect(e.kind == .notPermitted && e.message.contains("autostart off") && e.message.contains("nothing was changed")) }
        #expect(!Files.exists(w.s.m.directory("next")))
        // A drive that is neither the base's nor the first-boot seed: data attached from outside.
        let config = try w.s.vm.registeredBundle(old.id).appendingPathComponent("config.plist")
        var plist = try #require(try PropertyListSerialization.propertyList(from: try Data(contentsOf: config), format: nil) as? [String: Any])
        var drives = try #require(plist["Drive"] as? [[String: Any]])
        drives.append(["Identifier": "E0000000-0000-4000-8000-00000000DA7A", "ImageName": "external-data.img", "ReadOnly": false, "Nvme": false])
        plist["Drive"] = drives
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: config)
        do { _ = try w.s.m.replace("demo", plan: try w.plan("next", web.app, ["PORT": "28094"]), base: w.s.base, applicationFolder: web.folder); Issue.record("an instance with attached data was replaced") }
        catch let e as UTMError { #expect(e.kind == .notPermitted && e.message.contains("external-data.img") && e.message.contains("not supported") && e.message.contains("nothing was changed")) }
        // Nothing was made, stopped or removed either time.
        #expect(w.s.vm.imports == imports && !Files.exists(w.s.m.directory("next")) && w.s.vm.machines[old.id]?.status == "started" && w.s.vm.deleted.isEmpty)
        #expect(try w.s.m.attachedDrives(try w.s.m.load("demo")).map(\.image) == ["external-data.img"])
    }
    @Test func noOtherOperationGetsAtTheReplacementWhileItIsBeingMadeCheckedOrRolledBack() throws {
        let w = try World()
        let r = try recipe(.macos, env: Self.web, in: w.dir)
        let old = try w.create("demo", r)
        _ = try w.s.m.start("demo", waitSeconds: 5)
        // From the moment its machine exists to the end of the replacement, a second operation on the new name is refused.
        var refused: [String] = []
        func attempt(_ step: String) {
            guard (try? w.s.m.load("next")) != nil else { return }
            for (what, call) in [("start", { _ = try w.s.m.start("next", waitSeconds: 1) }), ("stop", { _ = try w.s.m.stop("next") }), ("remove", { try w.s.m.remove("next") })] as [(String, () throws -> Void)] {
                do { try call(); refused.append("\(step): \(what) went through") } catch let e as UTMError { refused.append(e.kind == .state && e.message.contains("another operation") ? "refused" : "\(step): \(what): \(e.message)") } catch { refused.append("\(step): \(error)") }
            }
        }
        let earlier = w.s.m.checkpoint
        w.s.m.checkpoint = { step in try earlier(step); if step == "imported" { attempt("after import") } }
        var probed = false
        w.onProbe = { if !probed { probed = true; attempt("while it is checked") } }
        w.statuses = [":28098/v1": "000", ":28098/": "000"]
        let afterStop = w.s.m.afterStop
        w.s.m.afterStop = { name in afterStop(name); if name == "next" { attempt("in the rollback, between its stop and its removal") } }
        #expect(Shared.kind { _ = try w.s.m.replace("demo", plan: try w.plan("next", r.app, ["PORT": "28098"]), base: w.s.base, applicationFolder: r.folder, readySeconds: 0) } == .guest)
        #expect(refused.count == 9 && refused.allSatisfy { $0 == "refused" }, "\(refused)")
        #expect(w.s.vm.machines[old.id]?.status == "started" && w.s.vm.machines.count == 1 && !Files.exists(w.s.m.directory("next")))
        // Afterwards the name is free again.
        #expect(Shared.kind { try w.s.m.remove("next") } != .state)
    }
    @Test func aForwardThatDoesNotEndStaysRecorded() throws {
        let w = try World()
        try w.create("demo", try recipe(.macos, env: Self.web, in: w.dir))
        // The forwards are processes that ignore the request to end.
        w.s.m.spawnForward = { _, _ in try CopyManager.spawnDetached("/bin/sh", ["-c", "trap '' TERM; while :; do sleep 1; done"]) }
        _ = try w.s.m.start("demo", waitSeconds: 5)
        let open = try #require(try w.s.m.load("demo").forwards)
        do { _ = try w.s.m.stop("demo"); Issue.record("a stop lost the record of forwards that still run") }
        catch let e as UTMError { #expect(e.kind == .state && e.message.contains("did not end") && e.message.contains("still recorded")) }
        #expect(try w.s.m.load("demo").forwards?.map(\.process.pid) == open.map(\.process.pid))
        // Once they are gone, the same stop goes through and the record is cleared.
        for f in open { _ = kill(f.process.pid, SIGKILL) }
        usleep(400_000)
        _ = try w.s.m.stop("demo")
        #expect(try w.s.m.load("demo").forwards == nil)
    }
    @Test func theOriginalIsNotStartedBesideAReplacementThatCannotBeConfirmedStopped() throws {
        let w = try World()
        let r = try recipe(.macos, env: Self.web, in: w.dir)
        let old = try w.create("demo", r)
        _ = try w.s.m.start("demo", waitSeconds: 5)
        // The replacement starts and never answers; from then on no request to stop anything is carried out.
        w.statuses = [":28095/v1": "000", ":28095/": "000"]
        w.onProbe = { [unowned w] in w.s.guest.onShutdown = {}; w.s.vm.stopsHonoured = [] }
        do { _ = try w.s.m.replace("demo", plan: try w.plan("next", r.app, ["PORT": "28095"]), base: w.s.base, applicationFolder: r.folder, readySeconds: 0); Issue.record("an unverified replacement was accepted") }
        catch let e as UTMError { #expect(e.message.contains("was not replaced") && e.message.contains("NOT started beside it") && !e.message.contains("runs again")) }
        let next = try w.s.m.load("next")
        #expect(w.s.vm.machines[next.id]?.status == "started" && w.s.vm.machines[old.id]?.status == "stopped")
        #expect(Files.exists(w.s.m.directory("demo")) && !w.s.vm.deleted.contains(old.id))
    }
    @Test func theOriginalIsKeptWhenWhatIsUnderTheReplacementsNameIsNotWhatWasVerified() throws {
        let w = try World()
        let r = try recipe(.macos, env: Self.web, in: w.dir)
        let old = try w.create("demo", r)
        _ = try w.s.m.start("demo", waitSeconds: 5)
        // While the replacement is being checked, its record comes to name another first-boot identity.
        var swapped = false
        w.onProbe = { [unowned w] in
            guard !swapped, var n = try? w.s.m.load("next") else { return }
            swapped = true; n.instanceID = "00000000-0000-4000-8000-000000000001"; try? w.s.m.save(n)
        }
        do { _ = try w.s.m.replace("demo", plan: try w.plan("next", r.app, ["PORT": "28096"]), base: w.s.base, applicationFolder: r.folder, readySeconds: 0); Issue.record("the original was discarded for another machine") }
        catch let e as UTMError { #expect(e.kind == .identityConflict && e.message.contains("not the machine that was verified") && e.message.contains("demo was not removed")) }
        #expect(swapped && w.s.vm.machines[old.id] != nil && !w.s.vm.deleted.contains(old.id) && Files.exists(w.s.m.directory("demo")))
    }
    @Test func aFailedReplacementKeepsTheOriginalAndLeavesNoSecondMachine() throws {
        let w = try World()
        let r = try recipe(.macos, env: Self.web, in: w.dir)
        let old = try w.create("demo", r)
        _ = try w.s.m.start("demo", waitSeconds: 5)
        // The replacement starts, but its interfaces never answer.
        w.statuses = [":28090/v1": "000", ":28090/": "000"]
        do { _ = try w.s.m.replace("demo", plan: try w.plan("next", r.app, ["PORT": "28090"]), base: w.s.base, applicationFolder: r.folder, readySeconds: 0); Issue.record("an unverified replacement was accepted") }
        catch let e as UTMError { #expect(e.message.contains("was not replaced") && e.message.contains("runs again")) }
        #expect(w.s.vm.machines[old.id]?.status == "started" && w.s.vm.machines.count == 1 && !Files.exists(w.s.m.directory("next")))
        #expect(try w.s.m.load("demo").plan == old.plan && !w.s.vm.deleted.contains(old.id))
    }
    @Test func settingsTheNewRecipeDoesNotTakeAreNamedNotPassedOn() throws {
        let w = try World()
        let old = try w.plan("demo", try recipe(.macos, env: Self.env, in: w.dir).app, ["PORT": "28100", "GONE": "1"])
        let marked = LaunchPlan(name: old.name, guest: old.guest, base: old.base, baseTreeSHA256: old.baseTreeSHA256, computeBackend: old.computeBackend, resources: old.resources,
                                firstBoot: old.firstBoot, application: old.application, settings: old.settings, secrets: ["GONE"])
        // A Compose recipe takes only what its file reads: GONE is dropped and said so, PORT goes back to the default on request.
        let compose = try recipe(.linux, env: NamedInterfaces.env, in: w.dir).app
        let carried = CopyManager.carried(from: marked, to: compose, changes: ["APP_TEXT": "new"])
        // The value an earlier version kept for the marked name is not looked at: only the name goes over.
        #expect(carried.settings == ["APP_TEXT": "new"] && carried.dropped == ["PORT"] && carried.secrets == ["GONE"])
        // The same recipe keeps every public setting, and a key given as nil returns to its default.
        let same = CopyManager.carried(from: marked, to: try #require(old.application), changes: ["PORT": nil])
        #expect(same.settings.isEmpty && same.dropped.isEmpty && same.secrets == ["GONE"])
        let plain = CopyManager.carried(from: old, to: try #require(old.application), changes: ["PORT": nil])
        #expect(plain.settings == ["GONE": "1"] && plain.dropped.isEmpty && plain.secrets.isEmpty)
    }
    @Test func withoutAutostartTheApplicationIsPreparedAndNotStarted() throws {
        let w = try World()
        let r = try recipe(.macos, env: Self.env, in: w.dir)
        let plan = try Planner.plan(name: "demo", base: w.s.base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), application: r.app, autostart: false, hostCores: 8, hostMemoryMiB: 16384)
        let made = try w.s.m.create(plan: plan, base: w.s.base); try w.s.m.keepApplication("demo", from: r.folder)
        w.s.vm.addressesByID[made.id] = ["192.0.2.9"]; w.s.guest.instance = (made.instanceID, "demo")
        let started = try w.s.m.start("demo", waitSeconds: 5)
        #expect(started.application?.contains("autostart is off") == true && started.application?.contains("mise run start") == true)
        // The profile of such an instance says how to start the application, since nothing starts it.
        let g = Grant(fingerprint: "SHA256:A", key: "ssh-ed25519 AAAA", label: "t", instance: "demo", instanceID: made.id, created: "2026-12-28T00:00:00Z", expires: nil, ended: nil, reason: nil, relayPort: 42600)
        let text = AccessPolicy.profile(.init(grant: g, user: "me", route: ("203.0.113.7", 7777), endpointKey: "k", guestKeys: ["k"], guestUser: "vmuser", guest: .macos, interfaces: try plan.interfaces(), autostart: false))["README.txt"]!
        #expect(text.contains("does not start by itself") && text.contains("mise run start") && !text.contains("the guest starts the application"))
        // The base's lock is taken by the manual command too, so a second start is refused while one runs.
        #expect(text.contains("lockf -k -t 0 ~/.local/share/utm-base/app.lock"))
        // A recipe without interfaces has nothing to forward, and its profile still says how to start the application.
        let bare = AccessPolicy.profile(.init(grant: g, user: "me", route: ("203.0.113.7", 7777), endpointKey: "k", guestKeys: ["k"], guestUser: "vmuser", guest: .macos, interfaces: [], autostart: false))
        #expect(bare["README.txt"]!.contains("does not start by itself") && bare["README.txt"]!.contains("mise run start") && !bare["ssh_config"]!.contains("-app"))
        let auto = AccessPolicy.profile(.init(grant: g, user: "me", route: ("203.0.113.7", 7777), endpointKey: "k", guestKeys: ["k"], guestUser: "vmuser", guest: .macos, interfaces: [], autostart: true))
        #expect(!auto["README.txt"]!.contains("does not start by itself"))
        #expect(w.s.guest.commands.contains { $0.contains("utm-app-select") && $0.hasSuffix("--no-start") })
        #expect(Shared.kind { _ = try Planner.plan(name: "bare", base: w.s.base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), autostart: false, hostCores: 8, hostMemoryMiB: 16384) } == .invalidInput)
    }
}
