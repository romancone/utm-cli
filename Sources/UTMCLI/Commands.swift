import Foundation
import UTMCore
import StockUTM

func say(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

/// A result as JSON on standard output, for a caller that is a program.
func printJSON<T: Encodable>(_ value: T) throws {
    let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    print(String(decoding: try e.encode(value), as: UTF8.self))
}

/// Where this executable is, as the system reports it. The first argument is only what the caller typed: started
/// through PATH it is a bare name, which names no file.
func executablePath() -> String {
    var size = UInt32(0)
    _NSGetExecutablePath(nil, &size)
    var buffer = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&buffer, &size) == 0 else { return CommandLine.arguments[0] }
    return URL(fileURLWithPath: String(cString: buffer)).resolvingSymlinksInPath().path
}
func requireUTM() throws {
    guard UTMApplication.installed else { throw UTMError("UTM is not installed in /Applications (https://mac.getutm.app)") }
    #if !arch(arm64)
    throw UTMError("an Apple Silicon Mac is required")
    #endif
}

/// The parts every instance command works with: the runner, stock UTM as the adapter, the data root and the
/// manager that owns the instances.
struct Session {
    let runner = SystemRunner()
    let data = DataRoot()
    let utm: UTMApplication
    let copies: CopyManager
    init() {
        utm = UTMApplication(runner: runner)
        copies = CopyManager(runner: runner, vm: utm, data: data)
        copies.log = say
        // Stock UTM opens a window for a machine it starts; it is put out of the way unless --show was given.
        let utm = self.utm
        copies.afterStart = { name in for _ in 0..<6 { if (try? utm.minimizeWindow(named: name)) == true { break }; Thread.sleep(forTimeInterval: 2) } }
        // And it keeps the window after the machine has stopped; that one is closed.
        copies.afterStop = { name in _ = try? utm.closeWindow(named: name) }
    }
    var published: Published { Published(runner: runner, data: data, progress: say) }
    var verifier: ArtifactVerifier { ArtifactVerifier(runner: runner) }

    /// The catalog a command reads: a local folder, or the published one at an exact commit.
    func catalog(_ a: Arguments) throws -> CatalogSnapshot {
        if let folder = a.value("catalog") {
            guard a.value("catalog-commit") == nil else { throw UTMError("give --catalog or --catalog-commit, not both", code: 2) }
            return try CatalogSnapshot(root: URL(fileURLWithPath: folder))
        }
        return try published.catalog(commit: a.value("catalog-commit") ?? Published.catalogCommit)
    }
}
let catalogOptions: Set<String> = ["catalog", "catalog-commit"]

func one(_ a: Arguments, _ usage: String) throws -> String {
    guard a.positional.count == 1 else { throw UTMError("usage: utm-cli \(usage)", code: 2) }
    return a.positional[0]
}
func guestKind(_ s: String?) throws -> GuestKind? {
    guard let s else { return nil }
    guard let g = GuestKind(rawValue: s) else { throw UTMError("--os is ubuntu, debian or macos", code: 2) }
    return g
}

// MARK: catalog, base

func catalogCommand(_ argv: [String]) throws {
    guard argv.first == "list" else { throw UTMError("usage: utm-cli catalog list [--os ubuntu|debian|macos] [--catalog <folder> | --catalog-commit <sha>] [--json]", code: 2) }
    let a = try Arguments(Array(argv.dropFirst()), options: catalogOptions.union(["os"]), flags: ["json"])
    let s = Session(), catalog = try s.catalog(a)
    let wanted = try guestKind(a.value("os")).map { [$0] } ?? GuestKind.allCases
    struct Entry: Encodable { let os: String; let bases: [BasePin]; let applications: [ApplicationRecipe] }
    let entries = try wanted.map { os in Entry(os: os.rawValue, bases: try catalog.bases().filter { $0.os == os }, applications: try catalog.applications(os: os.platform)) }
    if a.flag("json") { struct Listing: Encodable { let commit: String?; let entries: [Entry] }; try printJSON(Listing(commit: catalog.commit, entries: entries)); return }
    print("catalog \(catalog.commit ?? catalog.root.path)")
    for e in entries {
        print("\n\(e.os)")
        for b in e.bases { print("  base         \(b.id)    \(b.os.isLinux ? "published archive, downloaded and verified, or built on this Mac" : "built on this Mac from Apple's restore image")") }
        for app in e.applications { print("  application  \(app.id)    settings: \(app.declared.isEmpty ? "none declared" : app.declared.joined(separator: ", "))") }
    }
}

func baseCommand(_ argv: [String]) throws {
    guard let verb = argv.first, ["get", "verify"].contains(verb) else {
        throw UTMError("usage: utm-cli base get <base> | utm-cli base verify <base | bundle.utm>   (a base is named like ubuntu-26.04-arm64-r1)", code: 2)
    }
    let a = try Arguments(Array(argv.dropFirst()), options: catalogOptions, flags: ["json", "quick"])
    let target = try one(a, "base \(verb) <base>")
    let s = Session()
    let base: VerifiedBase
    if target.hasSuffix(".utm") || target.contains("/") {
        guard verb == "verify" else { throw UTMError("base get takes the name of a published base, not a path", code: 2) }
        base = try s.verifier.verifyLocal(bundle: URL(fileURLWithPath: target), deep: !a.flag("quick"))
    } else {
        let pin = try s.catalog(a).base(target)
        let found = pin.os.isLinux ? try s.published.linuxBase(pin, verifier: s.verifier) : try s.published.macosBase(pin, verifier: s.verifier)
        base = verb == "verify" ? try s.verifier.verifyLocal(bundle: found.bundleURL, pin: pin, deep: !a.flag("quick")) : found
    }
    if a.flag("json") { try printJSON(base); return }
    print("base      \(base.pin.id)  (\(base.origin.rawValue))")
    print("bundle    \(base.bundle)  (tree sha256 \(base.treeSHA256))")
    if let z = base.archiveSHA256 { print("archive   sha256 \(z)") }
    print("compared  \(base.compared.isEmpty ? "nothing" : base.compared.joined(separator: "; "))")
    if !base.notCompared.isEmpty { print("not compared, no pin given: \(base.notCompared.joined(separator: "; "))") }
}

// MARK: create

let launchOptions: Set<String> = ["env-file"], launchRepeated: Set<String> = ["env", "secret"]
let launchUsage = "[--env KEY=VALUE]... [--env-file <file>] [--secret NAME]..."

/// The assignments of `--env-file` and the `--env KEY=VALUE` arguments, each in the order given.
func launchArguments(_ a: Arguments) throws -> (file: [(key: String, value: String)], overrides: [(key: String, value: String)], secrets: [String]) {
    var file: [(key: String, value: String)] = []
    if let path = a.value("env-file") {
        guard let text = Files.text(URL(fileURLWithPath: path)) else { throw UTMError(.missingData, "cannot read \(path)") }
        file = EnvFile(text: text).entries
    }
    let overrides = try a.all("env").map { pair -> (key: String, value: String) in
        guard let eq = pair.firstIndex(of: "="), eq != pair.startIndex else { throw UTMError("--env takes KEY=VALUE: \(pair)", code: 2) }
        return (String(pair[..<eq]), String(pair[pair.index(after: eq)...]))
    }
    return (file, overrides, a.all("secret"))
}
/// `GUEST=CLIENT` pairs: the client port to use for a guest port. Nil when none was given.
func portArguments(_ a: Arguments) throws -> [Int: Int]? {
    let pairs = a.all("port")
    guard !pairs.isEmpty else { return nil }
    var out: [Int: Int] = [:]
    for p in pairs {
        let f = p.split(separator: "=").map(String.init)
        guard f.count == 2, let g = Int(f[0]), let c = Int(f[1]) else { throw UTMError("--port takes <guest port>=<port on this Mac>: \(p)", code: 2) }
        if let before = out[g], before != c { throw UTMError("--port was given twice for the guest port \(g), with \(before) and \(c); give it once", code: 2) }
        out[g] = c
    }
    return out
}
/// `NAME=PATH` pairs: for an interface, a path under its address that answers 2xx only when the interface works.
/// Nil when none was given.
func checkArguments(_ a: Arguments) throws -> [String: String]? {
    let pairs = a.all("check")
    guard !pairs.isEmpty else { return nil }
    var out: [String: String] = [:]
    for p in pairs {
        guard let eq = p.firstIndex(of: "="), eq != p.startIndex else { throw UTMError("--check takes <interface>=<path>, for example API=/models: \(p)", code: 2) }
        let name = String(p[..<eq]), path = String(p[p.index(after: eq)...])
        if let before = out[name], before != path { throw UTMError("--check was given twice for \(name); give it once", code: 2) }
        out[name] = path
    }
    return out
}
/// What a start came to for the exit status: an autostarted application with an interface that was not reached,
/// that failed, or whose check did not pass.
func startFailed(_ connections: [Connection]?, autostart: Bool) -> Bool { autostart && connections?.contains(where: { !$0.reached }) == true }
/// What the user is told before an instance with an application is made: the effective public overrides, what
/// is known about the pair, and what becomes of its data.
func announce(_ plan: LaunchPlan, base: VerifiedBase, inputs: LaunchInputs?, tested: [Compatibility.Tested], replacing: String? = nil) {
    guard let app = plan.application else { return }
    // The evidence is the catalog's, read with the recipe; this program holds none of its own.
    let c = Compatibility.evaluate(base: base, application: app, tested: tested)
    say("\(app.id) on \(base.pin.id): \(c.verdict == .verified ? c.reason : "warning: \(c.reason)")")
    if c.verdict == .untested, !c.tested.isEmpty { say("  recorded tests of \(app.id): \(c.tested.map { "on \($0.base), \($0.evidence)" }.joined(separator: "; "))") }
    let shown = plan.publicSettings.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
    say("settings: \(shown.isEmpty ? "all at the recipe's defaults" : shown.joined(separator: " "))\((plan.secrets ?? []).isEmpty ? "" : "; secret, to be set in the VM: \((plan.secrets ?? []).joined(separator: ", "))")")
    for n in inputs?.notes ?? (plan.secrets.map { $0.isEmpty ? [] : [LaunchInputs.secretNote($0)] } ?? []) { say("warning: \(n)") }
    if !plan.startsAtBoot { say("autostart is off: the guest does not start the application at boot") }
    say("warning: the disk of \(plan.name) is disposable: it exists only with this VM, and removing or replacing the VM deletes what is on it, downloaded models included")
    if let replacing { say("warning: \(replacing) is removed once \(plan.name) is verified; a model the application downloads is downloaded again in the new VM") }
}
/// Where the guide of a catalog application is published, for the commit the catalog was read at.
func guideURL(_ app: ApplicationRecipe?, catalog: CatalogSnapshot?) -> String? {
    guard let app, let catalog, let commit = catalog.commit, app.catalogPath != nil,
          Files.exists(catalog.root.appendingPathComponent("apps/\(app.os.rawValue)/\(app.name)/README.md")) else { return nil }
    return "https://github.com/\(Published.repository)/blob/\(commit)/apps/\(app.os.rawValue)/\(app.name)/README.md"
}
func interfaceWord(_ c: Connection) -> String {
    switch c.state { case .verified: return "verified"; case .reachable: return "reachable"; case .failing: return "failing"; case .unreachable: return "not reachable" }
}
func showConnections(_ name: String, _ connections: [Connection]?, guide: String?) {
    guard let connections, !connections.isEmpty else { return }
    for c in connections { say("  \(c.name.padding(toLength: 10, withPad: " ", startingAt: 0)) \(c.address ?? "no address")  \(interfaceWord(c)): \(c.detail)") }
    let bad = connections.filter { !$0.reached }.map(\.name), unverified = connections.filter { $0.state == .reachable }.map(\.name)
    if !bad.isEmpty { say("\(name): \(bad.joined(separator: ", ")) not ready. The VM and SSH stay up: utm-cli status \(name) shows the state again, utm-cli ssh \(name) opens a shell in the guest, utm-cli start \(name) reopens missing forwards") }
    if !unverified.isEmpty { say("\(name): \(unverified.joined(separator: ", ")) reached on this Mac, but not seen to work: an answer from the address alone does not show it. Make the guide's first request\(guide == nil ? "" : " (below)"), or let start verify it with --check <interface>=<path>") }
    if bad.isEmpty, unverified.isEmpty { say("\(name): every interface is verified on this Mac.") }
    if bad.isEmpty { say("The addresses are on this Mac's loopback only; they stay until: utm-cli stop \(name)") }
    if let guide { say("guide: \(guide)") }
}

func createCommand(_ argv: [String]) throws {
    let usage = "create <name> --base <base | bundle.utm> [--app <application>/<revision> | --app-dir <folder>] \(launchUsage) [--no-autostart] [--cpu-cores <n>] [--memory-mib <n>] [--key <key.pub>] [--package-update] [--package-upgrade] [--skip-base-check] [--json]"
    let a = try Arguments(argv, options: catalogOptions.union(launchOptions).union(["base", "app", "app-dir", "cpu-cores", "memory-mib", "key"]),
                          flags: ["package-update", "package-upgrade", "skip-base-check", "no-autostart", "json"], repeated: launchRepeated)
    let name = try one(a, usage)
    guard Names.valid(name) else { throw UTMError(.invalidInput, "use a host name of 1 to 63 lower-case letters, digits or hyphens: \(name)", code: 2) }
    let target = try a.required("base")
    guard a.value("app") == nil || a.value("app-dir") == nil else { throw UTMError("give --app or --app-dir, not both", code: 2) }
    try requireUTM()
    let s = Session()

    // The base: a bundle named by its path needs no catalog; a base named by its identifier is resolved in one.
    let explicit = target.hasSuffix(".utm") || target.contains("/")
    var catalog: CatalogSnapshot?
    let base: VerifiedBase
    if explicit { base = try s.verifier.verifyLocal(bundle: URL(fileURLWithPath: target), deep: false) }
    else {
        catalog = try s.catalog(a)
        let pin = try catalog!.base(target)
        base = pin.os.isLinux ? try s.published.linuxBase(pin, verifier: s.verifier) : try s.published.macosBase(pin, verifier: s.verifier)
    }
    // The application: none, a folder, or an exact revision of the catalog.
    var application: ApplicationRecipe?, applicationFolder: URL?
    if let folder = a.value("app-dir") {
        applicationFolder = URL(fileURLWithPath: folder).standardizedFileURL
        application = try ApplicationRecipe.load(folder: applicationFolder!, os: base.guest.platform)
    } else if let id = a.value("app") {
        if catalog == nil { catalog = try s.catalog(a) }
        application = try catalog!.application(os: base.guest.platform, id: id)
        applicationFolder = catalog!.folder(of: application!)
    }
    let given = try launchArguments(a)
    var inputs: LaunchInputs?
    if let application { inputs = try LaunchInputs.prepare(application: application, file: given.file, overrides: given.overrides, secrets: given.secrets) }
    else if !(given.file.isEmpty && given.overrides.isEmpty && given.secrets.isEmpty) { throw UTMError(.invalidInput, "settings were given but no application: a bare guest has none", code: 2) }
    let config = try BundleConfig(bundle: base.bundleURL)
    var resources = Resources(cpuCores: config.cpuCores, memoryMiB: config.memoryMiB)
    if let n = try a.number("cpu-cores") { resources.cpuCores = n }
    if let n = try a.number("memory-mib") { resources.memoryMiB = n }
    let plan = try Planner.plan(name: name, base: base, baseResources: Resources(cpuCores: config.cpuCores, memoryMiB: config.memoryMiB), application: application,
                                settings: inputs?.settings ?? [:], secrets: inputs?.secrets ?? [], autostart: !a.flag("no-autostart"), resources: resources,
                                firstBoot: FirstBootOptions(packageUpdate: a.flag("package-update"), packageUpgrade: a.flag("package-upgrade")))
    announce(plan, base: base, inputs: inputs, tested: try catalog?.tested() ?? [])
    var o = CopyManager.CreateOptions()
    o.skipBaseCheck = a.flag("skip-base-check"); o.publicKey = a.value("key").map { URL(fileURLWithPath: $0) }
    o.guide = guideURL(application, catalog: catalog)
    let record = try s.copies.create(plan: plan, base: base, options: o)
    if let applicationFolder { try s.copies.keepApplication(name, from: applicationFolder) }
    if a.flag("json") { try printJSON(try s.copies.observe(name)); return }
    say("created \(name) (\(record.id)) from \(base.pin.id): \(plan.resources.cpuCores) cores, \(plan.resources.memoryMiB) MiB, \(application.map { "application \($0.id)" } ?? "no application"); state in \(s.copies.directory(name).path)")
    say("start it with: utm-cli start \(name)")
}

/// `replace <name> --as <new name>`: a new VM with other settings or another recipe revision, in place of an
/// existing one. Whatever is not named stays: the base, the resources, the recipe and the settings it accepts.
func replaceCommand(_ argv: [String]) throws {
    let usage = "replace <name> --as <new name> [--app <application>/<revision> | --app-dir <folder>] \(launchUsage) [--unset KEY]... [--no-autostart | --autostart] [--cpu-cores <n>] [--memory-mib <n>] [--check <interface>=<path>]... [--ready-seconds <n>] [--show] [--json]"
    let a = try Arguments(argv, options: catalogOptions.union(launchOptions).union(["as", "app", "app-dir", "cpu-cores", "memory-mib", "ready-seconds"]),
                          flags: ["no-autostart", "autostart", "show", "json"], repeated: launchRepeated.union(["unset", "check"]))
    let old = try one(a, usage), name = try a.required("as")
    guard a.value("app") == nil || a.value("app-dir") == nil else { throw UTMError("give --app or --app-dir, not both", code: 2) }
    guard !(a.flag("no-autostart") && a.flag("autostart")) else { throw UTMError("give --autostart or --no-autostart, not both", code: 2) }
    try requireUTM()
    let s = Session()
    let earlier = try s.copies.load(old)
    guard earlier.state == .ready, let before = earlier.plan else { throw UTMError(.state, "\(old) is not a finished instance with a plan; there is nothing to replace") }
    let base = try s.verifier.verifyLocal(bundle: URL(fileURLWithPath: earlier.base), deep: false)
    var catalog: CatalogSnapshot?
    var application = before.application, applicationFolder: URL? = before.application == nil ? nil : s.copies.directory(old).appendingPathComponent("application")
    var guide = earlier.guide
    if let folder = a.value("app-dir") {
        applicationFolder = URL(fileURLWithPath: folder).standardizedFileURL
        application = try ApplicationRecipe.load(folder: applicationFolder!, os: base.guest.platform); guide = nil
    } else if let id = a.value("app") {
        catalog = try s.catalog(a)
        application = try catalog!.application(os: base.guest.platform, id: id)
        applicationFolder = catalog!.folder(of: application!); guide = guideURL(application, catalog: catalog)
    }
    guard let application else { throw UTMError(.state, "\(old) has no application and none was named with --app: there is nothing to change by replacing it") }
    let given = try launchArguments(a)
    var changes: [String: String?] = [:]
    for e in given.file + given.overrides { changes[e.key] = .some(e.value) }
    for k in a.all("unset") {
        guard changes[k] == nil else { throw UTMError("\(k) is both set and unset", code: 2) }
        changes[k] = .some(nil)
    }
    let carried = CopyManager.carried(from: before, to: application, changes: changes)
    // The marks of the old VM go over as names. A value for a marked name is refused here as anywhere, whether it
    // was typed now or is a setting the old VM had before the name was marked.
    let inputs = try LaunchInputs.prepare(application: application, overrides: carried.settings.sorted { $0.key < $1.key }.map { (key: $0.key, value: $0.value) },
                                          secrets: Array(Set(carried.secrets + given.secrets)))
    var resources = before.resources
    if let n = try a.number("cpu-cores") { resources.cpuCores = n }
    if let n = try a.number("memory-mib") { resources.memoryMiB = n }
    let config = try BundleConfig(bundle: base.bundleURL)
    let autostart = a.flag("no-autostart") ? false : a.flag("autostart") ? true : before.startsAtBoot
    let plan = try Planner.plan(name: name, base: base, baseResources: Resources(cpuCores: config.cpuCores, memoryMiB: config.memoryMiB), application: application,
                                settings: inputs.settings, secrets: inputs.secrets, autostart: autostart, resources: resources, firstBoot: before.firstBoot)
    guard plan.application != before.application || plan.settings != before.settings || plan.secrets != before.secrets || plan.autostart != before.autostart || plan.resources != before.resources else {
        throw UTMError(.invalidInput, "the replacement would be the same as \(old): same recipe, settings and resources. Nothing was changed", code: 2)
    }
    if !carried.dropped.isEmpty { say("warning: \(application.id) does not take \(carried.dropped.joined(separator: ", ")); \(carried.dropped.count == 1 ? "it is" : "they are") not carried over from \(old)") }
    // The evidence of the catalog the recipe comes from; a recipe kept with the old VM is compared with the catalog it named.
    let evidence = try catalog?.tested() ?? ((try? application.catalogCommit.map { try s.published.catalog(commit: $0).tested() }) ?? nil) ?? []
    announce(plan, base: base, inputs: inputs, tested: evidence, replacing: old)
    var o = CopyManager.CreateOptions(); o.guide = guide
    // The key the user supplied for the old VM is the key of the new one; a VM that made its own key gets a new one.
    if let supplied = earlier.suppliedKey {
        guard Files.exists(URL(fileURLWithPath: supplied)) else { throw UTMError(.missingData, "\(old) was created with the public key \(supplied), which is no longer there. Put it back, so the replacement takes the same key; nothing was changed") }
        o.publicKey = URL(fileURLWithPath: supplied)
        say("\(name) takes the same SSH public key as \(old): \(supplied)")
    }
    let r = try s.copies.replace(old, plan: plan, base: base, applicationFolder: applicationFolder, options: o, show: a.flag("show"), checks: try checkArguments(a), readySeconds: try a.number("ready-seconds") ?? 900)
    if a.flag("json") { try printJSON(r.start); return }
    say("\(name) replaces \(r.removed): ready for SSH at \(r.start.address):\(r.start.port) after \(r.start.seconds) s; \(r.removed) was removed after \(name) was verified")
    showConnections(name, r.start.connections, guide: guide)
}

// MARK: lifecycle

func instanceCommand(_ verb: String, _ argv: [String]) throws {
    let s = Session()
    switch verb {
    case "start":
        let a = try Arguments(argv, options: ["ready-seconds"], flags: ["show", "no-app", "auto-ports", "no-checks", "json"], repeated: ["port", "check"])
        let name = try one(a, "start <name> [--port <guest port>=<port on this Mac>]... [--auto-ports] [--check <interface>=<path>]... [--no-checks] [--ready-seconds <n>] [--show] [--no-app] [--json]")
        try requireUTM()
        var ports = try portArguments(a)
        if a.flag("auto-ports") {
            guard ports == nil else { throw UTMError("give --port or --auto-ports, not both", code: 2) }
            ports = [:]         // no port is fixed any more
        }
        if ports != nil, a.flag("no-app") { throw UTMError("--port and --auto-ports choose the ports of the application's forwards; with --no-app none is opened", code: 2) }
        var checks = try checkArguments(a)
        if a.flag("no-checks") {
            guard checks == nil else { throw UTMError("give --check or --no-checks, not both", code: 2) }
            checks = [:]        // no check is kept any more
        }
        let r = try s.copies.start(name, show: a.flag("show"), application: !a.flag("no-app"), ports: ports, checks: checks, readySeconds: try a.number("ready-seconds") ?? 900)
        // The exit status says the same with and without --json: an autostarted application with an interface that was not reached, failed, or did not pass its check is a failure.
        let unready = startFailed(r.connections, autostart: try s.copies.load(name).plan?.startsAtBoot == true)
        if a.flag("json") { try printJSON(r); if unready { exit(1) }; return }
        say("\(name) \(r.alreadyRunning ? "was running already and answers" : "is ready") for SSH at \(r.address):\(r.port) after \(r.seconds) s; host key \(r.hostKey)\(r.firstBoot ? "; first boot confirmed" : "")")
        if let app = r.application { say("\(name): application \(app)") }
        showConnections(name, r.connections, guide: try s.copies.load(name).guide)
        if let w = try s.copies.load(name).workspace, w.web {
            say(w.forward.flatMap { $0.process.isAlive(runner: s.runner) ? "\(name): workspace (web mode) at http://127.0.0.1:\($0.clientPort)/lab on this Mac; token: utm-cli workspace \(name) token" : nil } ?? "\(name): the workspace is in web mode, but its forward is not open: utm-cli workspace \(name) web")
        }
        if unready { exit(1) }
    case "stop":
        let a = try Arguments(argv, options: [], flags: ["force", "json"])
        let name = try one(a, "stop <name> [--force] [--json]")
        let how = try s.copies.stop(name, allowForce: a.flag("force"))
        if a.flag("json") { try printJSON(["outcome": how.description, "graceful": how.graceful ? "true" : "false"]); return }
        say("\(name): \(how.description)")
    case "restart":
        let a = try Arguments(argv, options: ["ready-seconds"], flags: ["force", "show", "json"], repeated: ["check"])
        let name = try one(a, "restart <name> [--force] [--show] [--check <interface>=<path>]... [--ready-seconds <n>] [--json]")
        try requireUTM()
        let r = try s.copies.restart(name, allowForce: a.flag("force"), show: a.flag("show"), checks: try checkArguments(a), readySeconds: try a.number("ready-seconds") ?? 900)
        let unready = startFailed(r.start.connections, autostart: try s.copies.load(name).plan?.startsAtBoot == true)
        if a.flag("json") { try printJSON(r.start); if unready { exit(1) }; return }
        say("\(name): \(r.stop.description); started again and ready for SSH at \(r.start.address):\(r.start.port) after \(r.start.seconds) s")
        if let app = r.start.application { say("\(name): application \(app)") }
        showConnections(name, r.start.connections, guide: try s.copies.load(name).guide)
        if unready { exit(1) }
    case "remove":
        let name = try one(try Arguments(argv, options: [], flags: []), "remove <name>")
        try s.copies.remove(name); say("\(name) removed; its base, and anything outside the instance, is as it was")
    case "status":
        let a = try Arguments(argv, options: ["service-url"], flags: ["json"])
        let name = try one(a, "status <name> [--service-url <url in the guest>] [--json]")
        let observation = try s.copies.observe(name), diagnostics = try s.copies.diagnose(name, serviceURL: a.value("service-url"))
        if a.flag("json") {
            struct Status: Encodable { let observation: Observation; let diagnostics: Diagnostics; let settings: [String: String]; let secrets: [String]; let connections: [Connection]; let guide: String? }
            let record = try s.copies.load(name)
            try printJSON(Status(observation: observation, diagnostics: diagnostics, settings: record.plan?.publicSettings ?? [:], secrets: record.plan?.secrets ?? [],
                                 connections: record.plan?.application == nil || record.state != .ready ? [] : try s.copies.connections(name), guide: record.guide)); return
        }
        print("\(name)  \(observation.guest.rawValue)  base \(observation.base)  application \(observation.application ?? "none")")
        print("  machine \(observation.id)  \(observation.power)  identity \(observation.identity)")
        for c in diagnostics.results {
            let values = c.values.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            print("  \(c.check.padding(toLength: 13, withPad: " ", startingAt: 0)) \(c.outcome.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)) \(c.detail)\(values.isEmpty ? "" : "  [\(values)]")")
        }
        let record = try s.copies.load(name)
        if let plan = record.plan, plan.application != nil {
            let shown = plan.publicSettings.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            print("  settings      \(shown.isEmpty ? "all at the recipe's defaults" : shown.joined(separator: " "))\((plan.secrets ?? []).isEmpty ? "" : "; secret, set in the VM: \((plan.secrets ?? []).joined(separator: ", "))")\(plan.startsAtBoot ? "" : "; autostart off")")
            if record.state != .ready { print("  interface     not asked: the creation of \(name) was interrupted") }
            else { for c in try s.copies.connections(name) { print("  interface     \(c.name)  \(c.address ?? "no address")  \(interfaceWord(c)): \(c.detail)") } }
            if let guide = record.guide { print("  guide         \(guide)") }
        }
        if let w = record.workspace {
            let forward = w.forward.flatMap { $0.process.isAlive(runner: s.runner) ? "http://127.0.0.1:\($0.clientPort)/lab (asks for the token: utm-cli workspace \(name) token)" : nil }
            print("  workspace     \(w.web ? "web" : "cli")\(w.web ? ": \(forward ?? "no forward open on this Mac; utm-cli workspace \(name) web opens it")" : ": JupyterLab is off; utm-cli workspace \(name) web switches it on")")
        }
    case "list":
        let a = try Arguments(argv, options: [], flags: ["json"])
        guard a.positional.isEmpty else { throw UTMError("usage: utm-cli list [--json]", code: 2) }
        // The records are listed whatever UTM says: if it cannot be asked, the power of each is unknown and the
        // reason is reported once, apart from the list.
        var unasked: String?
        let seen: [Observation] = try s.copies.all().map { r in
            if unasked == nil { do { return try s.copies.observe(r.name) } catch { unasked = "\(error)" } }
            return try s.copies.recorded(r.name)
        }
        if a.flag("json") { try printJSON(seen) }
        else { for o in seen { print("\(o.name)\t\(o.guest.rawValue)\t\(o.recorded == "ready" ? o.power : "creation interrupted")\t\(o.base)\t\(o.application ?? "-")\t\(o.id)") } }
        if let unasked { say("UTM could not be asked, so the power of the instances is unknown: \(unasked)") }
        _ = try s.copies.entries()       // a folder that cannot be listed is an error, not an empty list
        for name in s.copies.unreadable() { say("\(s.copies.directory(name).path): its record cannot be read; nothing is created or started until it is repaired or removed") }
    case "ssh":
        guard let name = argv.first else { throw UTMError("usage: utm-cli ssh <name> [command...]", code: 2) }
        let session = try s.copies.ssh(try s.copies.load(name))
        // The terminal goes to ssh itself: this process is replaced by it.
        let args = ["/usr/bin/ssh"] + session.options + [session.destination] + argv.dropFirst()
        let c = args.map { strdup($0) } + [nil]
        execv("/usr/bin/ssh", c)
        throw UTMError("cannot run ssh: \(String(cString: strerror(errno)))")
    case "put":
        let a = try Arguments(argv, options: [], flags: [])
        guard a.positional.count == 3 else { throw UTMError("usage: utm-cli put <name> <file on this Mac> <path in the guest>", code: 2) }
        try s.copies.ssh(try s.copies.load(a.positional[0])).copy(URL(fileURLWithPath: a.positional[1]), to: a.positional[2])
        say("\(a.positional[0]): \(a.positional[1]) copied to \(a.positional[2])")
    default: throw UTMError("unknown command: \(verb)", code: 2)
    }
}

// MARK: bench

func benchCommand(_ argv: [String]) throws {
    let usage = "bench <name> --url <url in the guest> --request <file.json> [--warm <n>] [--metrics <key>] [--evidence <pattern>]... [--artifact <path in the guest>]... [--output <folder>] [--timeout <seconds>] [--json]"
    let a = try Arguments(argv, options: ["url", "request", "warm", "metrics", "output", "timeout"], flags: ["json"], repeated: ["evidence", "artifact"])
    let name = try one(a, usage)
    guard let body = FileManager.default.contents(atPath: try a.required("request")) else { throw UTMError(.missingData, "cannot read the request file") }
    var request = BenchmarkRequest(url: try a.required("url"), body: body)
    if let n = try a.number("warm") { request.warmRuns = n }
    if let n = try a.number("timeout") { request.timeoutSeconds = n }
    request.metrics = a.value("metrics"); request.evidence = a.all("evidence"); request.artifacts = a.all("artifact")
    let s = Session()
    let output = a.value("output").map { URL(fileURLWithPath: $0) } ?? s.data.work.appendingPathComponent("bench-\(name)-\(Stamp.compact())")
    let report = try s.copies.benchmark(name, request: request, responses: output)
    if a.flag("json") { try printJSON(report) }
    else {
        print("\(name)  \(report.workload.base)  \(report.workload.application ?? "no application")  backend \(report.backend.observed) (guest offers \(report.workload.offeredBackend))  \(report.workload.guestSystem)")
        for r in report.runs { print("  \(r.phase) \(r.index)  HTTP \(r.httpStatus)  \(String(format: "%.2f", r.seconds)) s  \(r.metrics.sorted { $0.key < $1.key }.map { "\($0.key)=\(String(format: "%.2f", $0.value))" }.joined(separator: " "))") }
        if let m = report.warmMedianSeconds { print("  warm median  \(String(format: "%.2f", m)) s  \(report.warmMedians.sorted { $0.key < $1.key }.map { "\($0.key)=\(String(format: "%.2f", $0.value))" }.joined(separator: " "))") }
        print("  guest offers: \(report.acceleration.outcome.rawValue): \(report.acceleration.detail)")
        print("  workload ran on: \(report.backend.observed)")
        for b in report.backend.basis { print("    \(b)") }
        if let g = report.gpu { print("  Mac GPU during the warm runs: mean \(String(format: "%.0f", g.mean))%, median \(String(format: "%.0f", g.median))%, max \(String(format: "%.0f", g.max))% of \(g.samples) samples") }
        for (pattern, lines) in report.evidence.sorted(by: { $0.key < $1.key }) { print("  evidence /\(pattern)/: \(lines.last ?? "no line")") }
        print("  answers and report in \(output.path)")
    }
    if !report.failures.isEmpty { for f in report.failures { say("failed: \(f)") }; exit(1) }
}
