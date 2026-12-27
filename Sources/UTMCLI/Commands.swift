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
/// The checkout this executable was built in: the nearest folder above it that holds the guest assets.
func findRepository(_ explicit: String?) throws -> URL {
    if let explicit { return URL(fileURLWithPath: explicit).standardizedFileURL }
    var url = URL(fileURLWithPath: executablePath())
    while url.path != "/" {
        url.deleteLastPathComponent()
        if FileManager.default.fileExists(atPath: url.appendingPathComponent("builder/macos/guest/seal.sh").path) { return url }
    }
    throw UTMError("cannot find the utm-cli checkout with builder/macos/guest; pass --repository <folder>")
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
    guard let g = GuestKind(rawValue: s) else { throw UTMError("--os is ubuntu or macos", code: 2) }
    return g
}

// MARK: catalog, base

func catalogCommand(_ argv: [String]) throws {
    guard argv.first == "list" else { throw UTMError("usage: utm-cli catalog list [--os ubuntu|macos] [--catalog <folder> | --catalog-commit <sha>] [--json]", code: 2) }
    let a = try Arguments(Array(argv.dropFirst()), options: catalogOptions.union(["os"]), flags: ["json"])
    let s = Session(), catalog = try s.catalog(a)
    let wanted = try guestKind(a.value("os")).map { [$0] } ?? GuestKind.allCases
    struct Entry: Encodable { let os: String; let bases: [BasePin]; let applications: [ApplicationRecipe] }
    let entries = try wanted.map { os in Entry(os: os.rawValue, bases: try catalog.bases().filter { $0.os == os }, applications: try catalog.applications(os: os)) }
    if a.flag("json") { struct Listing: Encodable { let commit: String?; let entries: [Entry] }; try printJSON(Listing(commit: catalog.commit, entries: entries)); return }
    print("catalog \(catalog.commit ?? catalog.root.path)")
    for e in entries {
        print("\n\(e.os)")
        for b in e.bases { print("  base         \(b.id)    \(b.os == .ubuntu ? "published archive, downloaded and verified" : "built on this Mac from Apple's restore image")") }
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
        let found = pin.os == .ubuntu ? try s.published.ubuntuBase(pin, verifier: s.verifier) : try s.published.macosBase(pin, verifier: s.verifier)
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

/// `KEY=VALUE` arguments and the assignments of an environment file, later ones winning.
func settings(_ a: Arguments) throws -> [String: String] {
    var out: [String: String] = [:]
    if let file = a.value("env-file") {
        guard let text = Files.text(URL(fileURLWithPath: file)) else { throw UTMError(.missingData, "cannot read \(file)") }
        for e in EnvFile(text: text).entries { out[e.key] = e.value }
    }
    for pair in a.all("set") {
        guard let eq = pair.firstIndex(of: "="), eq != pair.startIndex else { throw UTMError("--set takes KEY=VALUE: \(pair)", code: 2) }
        out[String(pair[..<eq])] = String(pair[pair.index(after: eq)...])
    }
    return out
}

func createCommand(_ argv: [String]) throws {
    let usage = "create <name> --base <base | bundle.utm> [--app <application>/<revision> | --app-dir <folder>] [--set KEY=VALUE]... [--env-file <file>] [--cpu-cores <n>] [--memory-mib <n>] [--key <key.pub>] [--package-update] [--package-upgrade] [--skip-base-check] [--json]"
    let a = try Arguments(argv, options: catalogOptions.union(["base", "app", "app-dir", "env-file", "cpu-cores", "memory-mib", "key"]),
                          flags: ["package-update", "package-upgrade", "skip-base-check", "json"], repeated: ["set"])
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
        base = pin.os == .ubuntu ? try s.published.ubuntuBase(pin, verifier: s.verifier) : try s.published.macosBase(pin, verifier: s.verifier)
    }
    // The application: none, a folder, or an exact revision of the catalog.
    var application: ApplicationRecipe?, applicationFolder: URL?
    if let folder = a.value("app-dir") {
        applicationFolder = URL(fileURLWithPath: folder).standardizedFileURL
        application = try ApplicationRecipe.load(folder: applicationFolder!, os: base.guest)
    } else if let id = a.value("app") {
        if catalog == nil { catalog = try s.catalog(a) }
        application = try catalog!.application(os: base.guest, id: id)
        applicationFolder = catalog!.folder(of: application!)
    }
    let config = try BundleConfig(bundle: base.bundleURL)
    var resources = Resources(cpuCores: config.cpuCores, memoryMiB: config.memoryMiB)
    if let n = try a.number("cpu-cores") { resources.cpuCores = n }
    if let n = try a.number("memory-mib") { resources.memoryMiB = n }
    let plan = try Planner.plan(name: name, base: base, baseResources: Resources(cpuCores: config.cpuCores, memoryMiB: config.memoryMiB), application: application,
                                settings: try settings(a), resources: resources,
                                firstBoot: FirstBootOptions(packageUpdate: a.flag("package-update"), packageUpgrade: a.flag("package-upgrade")))
    var o = CopyManager.CreateOptions()
    o.skipBaseCheck = a.flag("skip-base-check"); o.publicKey = a.value("key").map { URL(fileURLWithPath: $0) }
    let record = try s.copies.create(plan: plan, base: base, options: o)
    if let applicationFolder { try s.copies.keepApplication(name, from: applicationFolder) }
    if a.flag("json") { try printJSON(try s.copies.observe(name)); return }
    say("created \(name) (\(record.id)) from \(base.pin.id): \(plan.resources.cpuCores) cores, \(plan.resources.memoryMiB) MiB, \(application.map { "application \($0.id)" } ?? "no application"); state in \(s.copies.directory(name).path)")
    say("start it with: utm-cli start \(name)")
}

// MARK: lifecycle

func instanceCommand(_ verb: String, _ argv: [String]) throws {
    let s = Session()
    switch verb {
    case "start":
        let a = try Arguments(argv, options: [], flags: ["show", "no-app", "json"])
        let name = try one(a, "start <name> [--show] [--no-app] [--json]")
        try requireUTM()
        let r = try s.copies.start(name, show: a.flag("show"), application: !a.flag("no-app"))
        if a.flag("json") { try printJSON(r); return }
        say("\(name) \(r.alreadyRunning ? "was running already and answers" : "is ready") for SSH at \(r.address):\(r.port) after \(r.seconds) s; host key \(r.hostKey)\(r.firstBoot ? "; first boot confirmed" : "")")
        if let app = r.application { say("\(name): application \(app)") }
    case "stop":
        let a = try Arguments(argv, options: [], flags: ["force", "json"])
        let name = try one(a, "stop <name> [--force] [--json]")
        let how = try s.copies.stop(name, allowForce: a.flag("force"))
        if a.flag("json") { try printJSON(["outcome": how.description, "graceful": how.graceful ? "true" : "false"]); return }
        say("\(name): \(how.description)")
    case "restart":
        let a = try Arguments(argv, options: [], flags: ["force", "show", "json"])
        let name = try one(a, "restart <name> [--force] [--show] [--json]")
        try requireUTM()
        let r = try s.copies.restart(name, allowForce: a.flag("force"), show: a.flag("show"))
        if a.flag("json") { try printJSON(r.start); return }
        say("\(name): \(r.stop.description); started again and ready for SSH at \(r.start.address):\(r.start.port) after \(r.start.seconds) s")
        if let app = r.start.application { say("\(name): application \(app)") }
    case "remove":
        let name = try one(try Arguments(argv, options: [], flags: []), "remove <name>")
        try s.copies.remove(name); say("\(name) removed; its base, and anything outside the instance, is as it was")
    case "status":
        let a = try Arguments(argv, options: ["service-url"], flags: ["json"])
        let name = try one(a, "status <name> [--service-url <url in the guest>] [--json]")
        let observation = try s.copies.observe(name), diagnostics = try s.copies.diagnose(name, serviceURL: a.value("service-url"))
        if a.flag("json") { struct Status: Encodable { let observation: Observation; let diagnostics: Diagnostics }; try printJSON(Status(observation: observation, diagnostics: diagnostics)); return }
        print("\(name)  \(observation.guest.rawValue)  base \(observation.base)  application \(observation.application ?? "none")")
        print("  machine \(observation.id)  \(observation.power)  identity \(observation.identity)")
        for c in diagnostics.results {
            let values = c.values.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            print("  \(c.check.padding(toLength: 13, withPad: " ", startingAt: 0)) \(c.outcome.rawValue.padding(toLength: 9, withPad: " ", startingAt: 0)) \(c.detail)\(values.isEmpty ? "" : "  [\(values)]")")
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
    case "configure":
        let a = try Arguments(argv, options: ["env-file"], flags: ["json"], repeated: ["set", "unset"])
        let name = try one(a, "configure <name> [--set KEY=VALUE]... [--unset KEY]... [--env-file <file>] [--json]")
        var changes: [String: String?] = try settings(a).mapValues { Optional($0) }
        for k in a.all("unset") { changes[k] = .some(nil) }
        guard !changes.isEmpty else { throw UTMError("nothing to change: give --set KEY=VALUE or --unset KEY", code: 2) }
        let r = try s.copies.configure(name, set: changes)
        if a.flag("json") { try printJSON(r.settings); return }
        say("\(name): settings \(r.settings.isEmpty ? "all at the recipe's defaults" : r.settings.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")); every other setting keeps its default; \(r.applied)")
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
