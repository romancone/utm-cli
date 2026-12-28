import Foundation
import Testing
@testable import UTMCore

/// A recipe written for one test: a folder with the guest's file and an example environment.
func recipe(_ os: GuestKind, env: String, in dir: URL, name: String = "demo-app") throws -> (app: ApplicationRecipe, folder: URL) {
    let folder = dir.appendingPathComponent("recipes/\(UUID().uuidString)/\(name)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let body = os == .ubuntu ? "services:\n  a:\n    image: x@sha256:\(String(repeating: "0", count: 64))\n    ports: [\"127.0.0.1:${APP_PORT:-8080}:80\", \"127.0.0.1:${ADMIN_PORT:-9000}:90\"]\n    environment:\n      TEXT: ${APP_TEXT:-hi}\n"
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
        let app = try recipe(.ubuntu, env: Self.env, in: dir).app
        #expect(try app.interfaces(overrides: [:]).map(\.guestPort) == [8080, 8080, 9000, 9000])
        let moved = try app.interfaces(overrides: ["APP_PORT": "8181"])
        #expect(moved.map(\.guestPort) == [8181, 8181, 9000, 9000])
        #expect(moved[0].address(clientPort: 20001) == "http://127.0.0.1:20001/v1" && moved[3].address(clientPort: 9000) == "tcp://127.0.0.1:9000")
        // Shared ports need one forward each, distinct ports one each; a recipe without interfaces needs none.
        #expect(Set(moved.map(\.guestPort)).count == 2)
        #expect(try recipe(.ubuntu, env: "APP_PORT=8080\n", in: dir).app.interfaces(overrides: [:]).isEmpty)
    }
    @Test func aMissingReferenceOrAnInvalidPortIsRefused() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let missing = try recipe(.macos, env: "PORT=1\nUTM_VAR_API={OTHER}/\n", in: dir).app
        #expect(Shared.kind { _ = try missing.interfaces(overrides: [:]) } == .invalidInput)
        let app = try recipe(.ubuntu, env: Self.env, in: dir).app
        for bad in ["0", "65536", "http", "", "080", " 80"] { #expect(Shared.kind { _ = try app.interfaces(overrides: ["APP_PORT": bad]) } == .invalidInput, "\(bad)") }
    }
    @Test func metadataIsNeitherASettingNorPartOfTheWorkloadEnvironment() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let app = try recipe(.ubuntu, env: Self.env, in: dir).app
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
        let app = try recipe(.ubuntu, env: NamedInterfaces.env, in: dir).app
        let inputs = try LaunchInputs.prepare(application: app, file: [("APP_TEXT", "file"), ("APP_PORT", "8100")], overrides: [("APP_TEXT", "first"), ("APP_TEXT", "last")])
        #expect(inputs.settings == ["APP_TEXT": "last", "APP_PORT": "8100"])
        let env = try app.workloadEnvironment(overrides: inputs.settings)
        #expect(env.value("APP_TEXT") == "last" && env.value("APP_PORT") == "8100" && env.value("ADMIN_PORT") == "9000")
    }
    @Test func anExtraVariableIsTakenOnlyWhereTheRuntimeDeliversIt() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let compose = try recipe(.ubuntu, env: NamedInterfaces.env, in: dir).app, mise = try recipe(.macos, env: "PORT=8080\n", in: dir).app
        #expect(Shared.kind { _ = try LaunchInputs.prepare(application: compose, overrides: [("HF_TOKEN_FILE", "x")]) } == .invalidInput)
        #expect(try LaunchInputs.prepare(application: mise, overrides: [("OMP_NUM_THREADS", "2")]).settings == ["OMP_NUM_THREADS": "2"])
        #expect(try mise.workloadEnvironment(overrides: ["OMP_NUM_THREADS": "2"]).value("OMP_NUM_THREADS") == "2")
        #expect(Shared.kind { _ = try LaunchInputs.prepare(application: mise, overrides: [("1BAD", "x")]) } == .invalidInput)
    }
    @Test func aSecretIsMarkedExplicitlyWarnedAboutAndNeverShown() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try InstancesWithAnApplication.Setup()
        let mise = try recipe(.macos, env: "PORT=8080\n", in: dir).app
        let inputs = try LaunchInputs.prepare(application: mise, overrides: [("API_KEY", "dummy-value"), ("PORT", "8090")], secrets: ["API_KEY"])
        #expect(inputs.secrets == ["API_KEY"] && inputs.notes.count == 1 && inputs.notes[0].contains("plain text") && !inputs.notes[0].contains("dummy-value"))
        #expect(Shared.kind { _ = try LaunchInputs.prepare(application: mise, overrides: [("PORT", "8090")], secrets: ["API_KEY"]) } == .invalidInput)
        let plan = try Planner.plan(name: "demo", base: s.base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), application: mise, settings: inputs.settings, secrets: inputs.secrets, hostCores: 8, hostMemoryMiB: 16384)
        #expect(plan.publicSettings == ["PORT": "8090"] && plan.publicArguments == ["--env", "PORT=8090"])
        // The workload still gets it: the mark changes what is shown, not what is delivered.
        #expect(try plan.environment()?.value("API_KEY") == "dummy-value")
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
    @Test func aPairIsVerifiedUntestedOrIncompatibleAndNeverGuessed() throws {
        let dir = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: dir) }
        let s = try InstancesWithAnApplication.Setup()
        let mise = try recipe(.macos, env: "PORT=8080\n", in: dir).app, compose = try recipe(.ubuntu, env: NamedInterfaces.env, in: dir).app
        let evidence = [Compatibility.Tested(base: s.base.pin.id, application: mise.id, evidence: "https://example.invalid/result"), Compatibility.Tested(base: "macos-28-arm64-r1", application: "other", evidence: "x")]
        let yes = Compatibility.evaluate(base: s.base, application: mise, tested: evidence)
        #expect(yes.verdict == .verified && yes.reason.contains("example.invalid") && yes.tested.count == 1)
        let unknown = Compatibility.evaluate(base: s.base, application: mise, tested: [])
        #expect(unknown.verdict == .untested && unknown.remedy == nil)
        let wrong = Compatibility.evaluate(base: s.base, application: compose, tested: evidence)
        #expect(wrong.verdict == .incompatible && wrong.remedy != nil)
        #expect(Compatibility.evaluate(base: s.base, application: mise, hostArchitecture: "x86_64").verdict == .incompatible)
        // The plan refuses the incompatible pair before anything is created.
        #expect(Shared.kind { _ = try Planner.plan(name: "demo", base: s.base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), application: compose, hostCores: 8, hostMemoryMiB: 16384) } == .incompatible)
    }
}

@Suite struct ForwardsAndReplacement {
    final class World {
        let s: InstancesWithAnApplication.Setup, dir: URL
        var spawned: [[String]] = [], http = "200", listens = true
        init() throws {
            s = try InstancesWithAnApplication.Setup(); dir = try Fixture.temporary()
            let earlier = s.guest.runner.handler
            s.guest.runner.handler = { [unowned self] exe, args in
                if exe == "/usr/bin/curl" { return ProcessResult(status: 0, stdout: self.http) }
                if exe == "/usr/bin/ssh", args.last?.hasPrefix("nc -z") == true { self.s.guest.commands.append(args.last!); return ProcessResult(status: self.listens ? 0 : 1) }
                return earlier(exe, args)
            }
            s.m.spawnForward = { [unowned self] _, args in self.spawned.append(args); return try CopyManager.spawnDetached("/bin/sleep", ["60"]) }
            s.guest.onShutdown = { [vm = s.vm] in vm.machines.keys.forEach { vm.machines[$0]?.status = "stopped" } }
            // A machine made inside an operation is the one the guest then reports to be.
            s.m.checkpoint = { [unowned self] step in
                guard step == "imported" else { return }
                for name in ["next"] { if let r = try? self.s.m.load(name) { self.s.vm.addressesByID[r.id] = ["192.0.2.10"]; self.s.guest.instance = (r.instanceID, name) } }
            }
        }
        deinit { for f in (s.m.all().flatMap { $0.forwards ?? [] }) { _ = kill(f.process.pid, SIGKILL) } }
        func plan(_ name: String, _ app: ApplicationRecipe, _ settings: [String: String] = [:]) throws -> LaunchPlan {
            try Planner.plan(name: name, base: s.base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), application: app, settings: settings, resources: Resources(cpuCores: 2, memoryMiB: 8192), hostCores: 8, hostMemoryMiB: 16384)
        }
        @discardableResult func create(_ name: String, _ r: (app: ApplicationRecipe, folder: URL), _ settings: [String: String] = [:]) throws -> CopyRecord {
            let made = try s.m.create(plan: try plan(name, r.app, settings), base: s.base)
            try s.m.keepApplication(name, from: r.folder)
            s.vm.addressesByID[made.id] = ["192.0.2.9"]; s.guest.instance = (made.instanceID, name)
            return made
        }
        func forwardArgument(_ args: [String]) -> String { args[(args.firstIndex(of: "-L") ?? 0) + 1] }
    }
    static let env = "PORT=28080\nADMIN=29000\nUTM_VAR_API={PORT}/v1\nUTM_VAR_UI={PORT}/\nUTM_VAR_ADMIN=tcp://{ADMIN}\n"

    @Test func startForwardsEachDistinctGuestPortOnceAndASecondStartRestoresAMissingOne() throws {
        let w = try World()
        try w.create("demo", try recipe(.macos, env: Self.env, in: w.dir), ["ADMIN": "29001"])
        let started = try w.s.m.start("demo", waitSeconds: 5)
        let c = try #require(started.connections)
        #expect(c.map(\.name) == ["API", "UI", "ADMIN"] && c.allSatisfy(\.ready))
        #expect(w.spawned.count == 2 && w.spawned.map(w.forwardArgument).allSatisfy { $0.hasPrefix("127.0.0.1:") })
        // The tunnel goes to the effective guest port, and the address is built from the port actually forwarded.
        let forwards = try #require(try w.s.m.load("demo").forwards)
        #expect(forwards.map(\.guestPort) == [28080, 29001])
        #expect(w.forwardArgument(w.spawned[1]) == "127.0.0.1:\(forwards[1].clientPort):127.0.0.1:29001")
        #expect(c[0].address == "http://127.0.0.1:\(forwards[0].clientPort)/v1" && c[2].address == "tcp://127.0.0.1:\(forwards[1].clientPort)")
        // Nothing boots again; the forward that ended is the only one opened again.
        _ = kill(forwards[0].process.pid, SIGKILL); usleep(300_000)
        let again = try w.s.m.start("demo", waitSeconds: 5)
        #expect(again.alreadyRunning && w.spawned.count == 3 && again.connections?.allSatisfy(\.ready) == true)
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
        #expect(Network.loopbackPortFree(port))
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
    @Test func withoutAutostartAnUbuntuGuestsContainersAreStoppedBeforeItGoesDown() throws {
        let w = try World()
        var r = try w.create("demo", try recipe(.macos, env: Self.env, in: w.dir))
        _ = try w.s.m.start("demo", waitSeconds: 5)
        _ = try w.s.m.stop("demo")
        #expect(!w.s.guest.commands.contains { $0.contains("docker compose stop") })
        // The same record as an Ubuntu instance without autostart.
        r = try w.s.m.load("demo")
        var plan = try #require(r.plan); plan.autostart = false
        r.plan = plan; r.guest = .ubuntu; r.sshPort = 2222
        #expect(r.kind == .ubuntu && r.plan?.startsAtBoot == false)
        w.s.vm.machines[r.id]?.status = "started"
        try w.s.m.save(r)
        _ = try? w.s.m.stop("demo")
        // Stopped by name first; whatever asks the guest to go down comes after it.
        let stop = try #require(w.s.guest.commands.firstIndex { $0.contains("docker compose stop") })
        #expect(stop < w.s.guest.commands.count - 1 && w.s.guest.commands[(stop + 1)...].contains { $0 == "sync" })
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
            try Planner.plan(name: "demo", base: w.s.base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), application: r.app, settings: ["TOKEN": "x"], secrets: secrets, autostart: autostart, hostCores: 8, hostMemoryMiB: 16384)
        }
        _ = try w.s.m.create(plan: try plan(), base: w.s.base)
        #expect(try w.s.m.create(plan: try plan(), base: w.s.base).name == "demo")
        #expect(Shared.kind { _ = try w.s.m.create(plan: try plan(secrets: ["TOKEN"]), base: w.s.base) } == .conflictingInputs)
        #expect(Shared.kind { _ = try w.s.m.create(plan: try plan(autostart: false), base: w.s.base) } == .conflictingInputs)
    }
    @Test func aVerifiedReplacementIsNeverRolledBackWhenTheOldMachineCannotBeRemoved() throws {
        let w = try World()
        let r = try recipe(.macos, env: Self.env, in: w.dir)
        let old = try w.create("demo", r)
        _ = try w.s.m.start("demo", waitSeconds: 5)
        w.s.vm.deleteError = UTMError(.adapter, "UTM refused to delete")
        do { _ = try w.s.m.replace("demo", plan: try w.plan("next", r.app, ["PORT": "28091"]), base: w.s.base, applicationFolder: r.folder, readySeconds: 1); Issue.record("a failed removal was reported as success") }
        catch let e as UTMError { #expect(e.message.contains("next is verified and stays") && e.message.contains("demo was not removed")) }
        let now = try w.s.m.load("next")
        #expect(w.s.vm.machines[now.id]?.status == "started" && w.s.vm.machines[old.id]?.status == "stopped" && Files.exists(w.s.m.directory("demo")))
    }
    @Test func eachInterfaceIsReportedOnItsOwn() throws {
        let w = try World()
        try w.create("demo", try recipe(.macos, env: Self.env, in: w.dir))
        w.http = "503"
        let c = try #require(try w.s.m.start("demo", waitSeconds: 5).connections)
        // The HTTP interfaces cannot serve yet; the TCP one accepts a connection. The instance stays up.
        #expect(c.map(\.ready) == [false, false, true] && c[0].detail.contains("503"))
        #expect(w.s.vm.machines.values.first?.status == "started")
        w.listens = false
        #expect(try w.s.m.connections("demo").allSatisfy { !$0.ready && !$0.listening })
    }
    @Test func aReplacementIsANewMachineAndTheOldOneGoesOnlyAfterItIsVerified() throws {
        let w = try World()
        let r = try recipe(.macos, env: Self.env, in: w.dir)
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
        #expect(done.start.connections?.map(\.guestPort) == [28081, 28081, 29005])
        // The same name is refused: the old machine exists until the new one is verified.
        #expect(Shared.kind { _ = try w.s.m.replace("next", plan: try w.plan("next", r.app), base: w.s.base, applicationFolder: r.folder) } == .invalidInput)
    }
    @Test func aFailedReplacementKeepsTheOriginalAndLeavesNoSecondMachine() throws {
        let w = try World()
        let r = try recipe(.macos, env: Self.env, in: w.dir)
        let old = try w.create("demo", r)
        _ = try w.s.m.start("demo", waitSeconds: 5)
        // The replacement starts, but its interfaces never answer.
        w.s.m.checkpoint = { [unowned w] step in
            guard step == "imported", let n = try? w.s.m.load("next") else { return }
            w.s.vm.addressesByID[n.id] = ["192.0.2.10"]; w.s.guest.instance = (n.instanceID, "next"); w.http = "000"
        }
        let earlier = w.s.guest.runner.handler
        w.s.guest.runner.handler = { [unowned w] exe, args in
            // Once the old instance is asked for its first-boot record again, it is the one that answers.
            if exe == "/usr/bin/ssh", args.contains("vmuser@192.0.2.9") { w.s.guest.instance = (old.instanceID, "demo"); w.http = "200" }
            return earlier(exe, args)
        }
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
        let compose = try recipe(.ubuntu, env: NamedInterfaces.env, in: w.dir).app
        let carried = CopyManager.carried(from: marked, to: compose, changes: ["APP_TEXT": "new"])
        #expect(carried.settings == ["APP_TEXT": "new"] && carried.dropped == ["GONE", "PORT"] && carried.secrets.isEmpty)
        // The same recipe keeps everything, and a key given as nil returns to its default.
        let same = CopyManager.carried(from: marked, to: try #require(old.application), changes: ["PORT": nil])
        #expect(same.settings == ["GONE": "1"] && same.dropped.isEmpty && same.secrets == ["GONE"])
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
        #expect(w.s.guest.commands.contains { $0.contains("utm-app-select") && $0.hasSuffix("--no-start") })
        #expect(Shared.kind { _ = try Planner.plan(name: "bare", base: w.s.base, baseResources: Resources(cpuCores: 4, memoryMiB: 6144), autostart: false, hostCores: 8, hostMemoryMiB: 16384) } == .invalidInput)
    }
}
