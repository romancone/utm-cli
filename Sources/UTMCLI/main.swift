import Foundation
import UTMCore
import StockUTM

let version = "0.4.0"

// During a build ssh starts this executable once to be told the build password: started with the variable set,
// it prints the file the variable names and exits. Nothing else is done in that role.
if let file = ProcessInfo.processInfo.environment[Askpass.variable] {
    guard let secret = FileManager.default.contents(atPath: file) else { exit(1) }
    FileHandle.standardOutput.write(secret + Data("\n".utf8))
    exit(0)
}

let usage = """
utm-cli: Ubuntu and macOS virtual machines for stock UTM on Apple Silicon, from pinned bases and recipes

Instances
  utm-cli catalog list [--os ubuntu|macos]     the bases and applications of the recipe catalog
  utm-cli create <name> --base <base | bundle.utm> [options]
      --base <base>            a base of the catalog, e.g. ubuntu-26.04-arm64-r1 (downloaded and verified) or
                               macos-27-arm64-r1 (the one built on this Mac); or the path of a local bundle,
                               which needs no catalog
      --app <app>/<revision>   an application of the catalog, e.g. llama.cpp/b13499-r1; without it, a bare guest
      --app-dir <folder>       an application folder of your own: compose.yaml for Ubuntu, mise.toml for macOS
      --env KEY=VALUE          override one setting of the application; every other keeps the recipe's default.
                               Order: the recipe's .env.example, then --env-file, then each --env
      --env-file <file>        overrides read from a file of KEY=VALUE lines
      --secret NAME            mark a variable as secret. No value is taken for it: giving one with --env or
                               --env-file is refused. utm-cli keeps and delivers no secret; you set it in the
                               VM over SSH with the application's own tools, as the application guide says.
                               The VM's environment file gets no line for it, not even the recipe's default.
                               The owner of this Mac can read everything in the VM
      --no-autostart           the guest does not start the application at boot
      --cpu-cores <n>, --memory-mib <n>   resources of this instance (default: the base's)
      --key <key.pub>          use this SSH key instead of a new one
      --package-update, --package-upgrade   Ubuntu first boot: refresh the package index, install upgrades (each off)
      run again with the same inputs to finish an interrupted creation
  utm-cli start <name> [--port <guest>=<local>]... [--check <interface>=<path>]... [--show] [--no-app]
                                               boots, waits for SSH, hands the application to the guest, forwards
                                               each of its interfaces to this Mac's loopback and prints the
                                               addresses; run again to reopen a missing forward. --port fixes the
                                               local port of a guest port, --auto-ports lets them be chosen again;
                                               --no-app leaves the application for later.
                                               An interface is reported as reachable when its address answers at
                                               all, and as verified only on a 2xx answer (a WebSocket: on the
                                               switch of protocols). --check names a path under an interface's
                                               address that answers 2xx only when it works, e.g. API=/models; it
                                               is kept for restart, status and replace until --no-checks
  utm-cli status <name> [--service-url <url>]  power, connectivity, SSH, storage, service, acceleration, settings,
                                               interfaces with their addresses, guide
  utm-cli stop <name> [--force]                asks the guest to shut down; --force may cut its power if it does not
  utm-cli restart <name> [--force]             stops, waits for the confirmed stop, starts
  utm-cli remove <name>                        removes a stopped instance and its disk; never its base
  utm-cli list
  utm-cli replace <name> --as <new name> [--app <app>/<revision>] [--env KEY=VALUE]... [--unset KEY]...
                                               other settings or another recipe revision mean a new VM: it is made,
                                               the old one is stopped, the new one started and checked, and only
                                               then is the old one removed. Settings the new recipe takes are kept.
                                               Every interface of the new VM must be verified, so one whose
                                               address takes no plain request needs --check <interface>=<path>.
                                               A VM with a drive attached from outside is not replaced, and
                                               neither is one whose new plan has autostart off
  utm-cli ssh <name> [command...]
  utm-cli put <name> <file> <path in the guest>
  utm-cli bench <name> --url <url in the guest> --request <file.json> [--warm 5] [--metrics <key>]
                [--evidence <pattern>]... [--artifact <path in the guest>]... [--output <folder>]

Bases
  utm-cli base get <base>                      download, verify and unpack a published Ubuntu base
  utm-cli base verify <base | bundle.utm> [--quick]
  utm-cli build macos --base <base> --output <folder> [options]        pins read from the catalog. The checkout must
                                                                       be at the builder commit the catalog pins; at
                                                                       any other it stops and prints the commands
                                                                       for the pinned builder
  utm-cli build macos --restore-url <url> --build <build> --sha256 <hex> --revision <rN> --output <folder> [options]
      --restore-url <url>    macOS restore image (UniversalMac_*_Restore.ipsw) published by Apple
      --build <build>        macOS build of that image, e.g. 26C62; checked against the installed guest
      --sha256 <hex>         expected SHA-256 of the image; checked before anything is installed
      --config <build.toml>  the builder's pins: mise, uv and the Metal capability shim source
                             (default builder/macos/build.toml of the checkout)
      --revision <rN>        image revision, e.g. r1
      --output <folder>      where the sealed bundle, the manifest and the logs are written
      --work <folder>        build workspace, removed afterwards: a new or empty folder, apart from the output
                             (default <data>/work/<name>-<time>)
      --keep-work            keep the workspace after a successful build
      --keep-failed          leave the build machine in UTM when the build fails
      --disk-gib <n>         virtual disk size (default 64)
      --memory-mib <n>       memory of the image (default 6144)
      --cpu-cores <n>        CPU cores of the image (default 4)
      --source-commit <sha>  commit of the repository the build configuration comes from (default: detected)
      --no-publisher-check   do not require Apple's restore catalog to list the same image for virtual Macs
      --no-screen-sharing    skip the one step a person does at the build machine
      --check-source         download and verify the restore image, then stop
      --check-inputs         check the arguments, the paths and, with --base, the builder commit, then stop:
                             no restore image is downloaded and nothing is installed. With --base the catalog
                             itself is fetched first if it is not in the cache. Not together with --check-source
      --repository <folder>  the utm-cli checkout with the guest assets (default: found from this executable)
  utm-cli verify macos --base <base.utm> [--report <folder>] [--keep-failed]
  An Ubuntu base is rebuilt with builder/ubuntu/build of the checkout (docs/ubuntu-image-builder.md).

macOS copies (the same instances, by their earlier commands)
  utm-cli copy create <base.utm> <name> [--key <key.pub>] [--skip-base-check]
  utm-cli copy start|stop|remove|list|ssh ...  as start, stop, remove, list and ssh above
  utm-cli copy credential <name>          the copy's own password, for its console, Screen Sharing, sudo and System Settings
  utm-cli copy screen <name> [--off]      switch Screen Sharing on in the copy over SSH and open it through an SSH
                                          forward; --off closes the forward and switches it off again
  utm-cli copy drop-seed <name>           detach the first-boot seed disk of a stopped copy

Remote access (utm-cli access help lists the commands)
  utm-cli access init|enable|disable|remove|status|diagnose     the optional control service on this Mac
  utm-cli access grant|revoke|list|profile                      who may start, use and stop which instance

  utm-cli version

Catalog: romancone/utm-recipes at the commit this version was tested with; --catalog <folder> reads a local
checkout, --catalog-commit <sha> another published commit. A --json flag prints a command's result as JSON.
Local data (cache, bases, workspaces, instances): ~/utm-data, or the folder in UTM_DATA.
"""

func buildCommand(_ argv: [String]) throws {
    guard argv.first == "macos" else { throw UTMError("usage: utm-cli build macos ... (utm-cli --help lists the options)", code: 2) }
    let a = try Arguments(Array(argv.dropFirst()), options: catalogOptions.union(["base", "restore-url", "build", "sha256", "config", "revision", "output", "work", "disk-gib", "memory-mib", "cpu-cores", "source-commit", "repository"]),
                          flags: ["keep-work", "keep-failed", "no-publisher-check", "no-screen-sharing", "check-source", "check-inputs"])
    guard a.positional.isEmpty else { throw UTMError("unexpected argument: \(a.positional[0])", code: 2) }
    guard !(a.flag("check-inputs") && a.flag("check-source")) else {
        throw UTMError("--check-inputs checks without touching the restore image and --check-source downloads and verifies it; give one of them", code: 2)
    }
    // The inputs are explicit values either way: named on the command line, or read from the catalog's pins
    // for one base and then handed to the same builder. The builder itself never reads a catalog.
    let runner = SystemRunner(), data = DataRoot(), progress = StepLog(emit: say)
    var pinned: CatalogSnapshot.PinnedBuild?
    var repository: URL?
    if let id = a.value("base") {
        for k in ["restore-url", "build", "sha256", "config", "revision"] where a.value(k) != nil { throw UTMError("--base reads \(k) from the catalog; do not give --\(k) as well", code: 2) }
        let build = try Session().catalog(a).pinnedBuild(id)
        say("\(id): restore image \(build.source.build), builder pinned at \(build.source.builder_commit)")
        // A base of the catalog is the product of one exact builder. This is checked first, before the source
        // check and before anything is downloaded or installed.
        repository = try findRepository(a.value("repository"))
        try build.require(checkout: BuilderRevision.read(repository: repository!, runner: runner))
        pinned = build
    }
    let restore = try pinned.map { try RestoreSource(url: $0.source.url, build: $0.source.build, sha256: $0.source.sha256) }
        ?? RestoreSource(url: try a.required("restore-url"), build: try a.required("build"), sha256: try a.required("sha256"))
    let builder = BaseBuilder(runner: runner, vm: UTMApplication(runner: runner), data: data, progress: progress)
    // The source check reads only the restore image: it needs no checkout of its own.
    if a.flag("check-source") {
        let image = try builder.verifiedRestoreImage(restore, publisherCheck: !a.flag("no-publisher-check"))
        say("restore image: \(image.check)")
        print("source ok  \(restore.sha256)  \(image.file.path)")
        return
    }
    let checkout = try repository ?? findRepository(a.value("repository"))
    let configFile = pinned?.config ?? a.value("config").map { URL(fileURLWithPath: $0).standardizedFileURL } ?? checkout.appendingPathComponent("builder/macos/build.toml")
    func number(_ k: String, _ d: Int) throws -> Int {
        guard let v = a.value(k) else { return d }
        guard let n = Int(v), n > 0 else { throw UTMError("--\(k) must be a number", code: 2) }
        return n
    }
    var request = BuildRequest(restore: restore, configFile: configFile, revision: try pinned?.revision ?? a.required("revision"),
                               output: URL(fileURLWithPath: try a.required("output")), repository: checkout, executable: executablePath())
    request.work = a.value("work").map { URL(fileURLWithPath: $0) }
    request.keepWork = a.flag("keep-work"); request.keepFailedMachine = a.flag("keep-failed")
    request.diskGiB = try number("disk-gib", 64); request.memoryMiB = try number("memory-mib", 6144); request.cpuCores = try number("cpu-cores", 4)
    request.publisherCheck = !a.flag("no-publisher-check"); request.screenSharing = !a.flag("no-screen-sharing")
    request.sourceCommit = a.value("source-commit")
    _ = try builder.validate(request)      // arguments and paths, before UTM is even looked for
    if a.flag("check-inputs") {
        print("inputs ok  \(request.name)  restore \(restore.build)  config \(configFile.path)  builder \(BuilderRevision.read(repository: checkout, runner: runner).commit ?? "no commit")")
        return
    }
    try requireUTM()
    let result = try builder.build(request)
    print("bundle    \(result.bundle.path)  (tree sha256 \(result.treeDigest))")
    print("manifest  \(result.manifest.path)")
}

func copyCommand(_ argv: [String]) throws {
    guard let verb = argv.first else { throw UTMError("usage: utm-cli copy create|start|ssh|credential|screen|stop|drop-seed|remove|list", code: 2) }
    let rest = Array(argv.dropFirst())
    // The lifecycle verbs are the top-level commands; `copy` keeps their earlier spelling.
    if ["start", "stop", "remove", "list", "ssh"].contains(verb) { return try instanceCommand(verb, rest) }
    let session = Session(), runner = session.runner, copies = session.copies
    func one(_ a: Arguments) throws -> String {
        guard a.positional.count == 1 else { throw UTMError("usage: utm-cli copy \(verb) <name>", code: 2) }
        return a.positional[0]
    }
    switch verb {
    case "create":
        let a = try Arguments(rest, options: ["key"], flags: ["skip-base-check"])
        guard a.positional.count == 2 else { throw UTMError("usage: utm-cli copy create <base.utm> <name> [--key <key.pub>] [--skip-base-check]", code: 2) }
        try requireUTM()
        var o = CopyManager.CreateOptions()
        o.skipBaseCheck = a.flag("skip-base-check"); o.publicKey = a.value("key").map { URL(fileURLWithPath: $0) }
        let r = try copies.create(base: URL(fileURLWithPath: a.positional[0]), name: a.positional[1], options: o)
        say("created \(r.name) (\(r.id)), with its own UTM identifier, hardware address and Apple machine identifier; state in \(copies.directory(r.name).path)")
    case "credential": print(try copies.credential(try one(try Arguments(rest, options: [], flags: []))))
    case "screen":
        let a = try Arguments(rest, options: [], flags: ["off"])
        let name = try one(a)
        if a.flag("off") {
            let off = try copies.setScreenSharing(name, on: false)
            say("\(name): \(off.line)")
            say("\(name): Screen Sharing is off in the copy; \(off.forward.description)")
            break
        }
        // Four things, reported apart: the service listens in the guest; macOS's own permission for it is there;
        // it answers through the forward; the viewer was started. What the viewer then shows is the viewer's to say.
        let on = try copies.setScreenSharing(name, on: true)
        say("\(name): \(on.line)")
        if !on.consented {
            say("\(name): Screen Sharing listens, but its macOS permission is not granted in this copy (permission=\(on.permission)): a viewer connects and shows no desktop until a person allows it once at the copy's window (docs/macos-image-builder.md, Screen Sharing)")
        }
        let port = try copies.openScreenTunnel(name)
        let greeting = copies.screenGreeting(port: port)
        guard greeting == "RFB" else { throw UTMError("the forward on 127.0.0.1:\(port) is open, but Screen Sharing in \(name) does not answer through it (got \"\(greeting)\")") }
        say("\(name): Screen Sharing answers on 127.0.0.1:\(port) through SSH (user \(CopyManager.login); password: utm-cli copy credential \(name))")
        let address = "vnc://\(CopyManager.login)@127.0.0.1:\(port)"
        let viewer = runner.run("/usr/bin/open", [address])
        guard viewer.ok else { throw UTMError("the viewer could not be started (\(viewer.err)); the forward stays open: open \(address) yourself") }
        say("\(name): viewer started for \(address)")
    case "drop-seed":
        let name = try one(try Arguments(rest, options: [], flags: []))
        try copies.dropSeed(name); say("\(name): the seed disk is detached; its other drives are as they were")
    default: throw UTMError("unknown copy command: \(verb)", code: 2)
    }
}

func verifyCommand(_ argv: [String]) throws {
    guard argv.first == "macos" else { throw UTMError("usage: utm-cli verify macos --base <base.utm> [options]", code: 2) }
    let a = try Arguments(Array(argv.dropFirst()), options: ["base", "report"], flags: ["keep-failed"])
    let base = URL(fileURLWithPath: try a.required("base")).standardizedFileURL
    try requireUTM()
    let runner = SystemRunner(), data = DataRoot()
    let report = a.value("report").map { URL(fileURLWithPath: $0) } ?? data.work.appendingPathComponent("verify-\(base.deletingPathExtension().lastPathComponent)-\(Stamp.compact())")
    try Files.makeDirectory(report, mode: 0o755)
    let progress = StepLog(file: report.appendingPathComponent("verify.log"), emit: say)
    let vm = UTMApplication(runner: runner)
    let verifier = Verifier(runner: runner, vm: vm, copies: CopyManager(runner: runner, vm: vm, data: data), progress: progress)
    verifier.keepFailed = a.flag("keep-failed")
    if !(try verifier.verify(base: base, report: report)) { exit(1) }
}

let argv = Array(CommandLine.arguments.dropFirst())
do {
    let rest = Array(argv.dropFirst())
    switch argv.first {
    case "catalog": try catalogCommand(rest)
    case "base": try baseCommand(rest)
    case "create": try createCommand(rest)
    case "start", "stop", "restart", "remove", "status", "list", "ssh", "put": try instanceCommand(argv[0], rest)
    case "replace": try replaceCommand(rest)
    case "bench": try benchCommand(rest)
    case "build": try buildCommand(rest)
    case "copy": try copyCommand(rest)
    case "verify": try verifyCommand(rest)
    case "access": try Access().run(rest)
    case "version", "--version": print("utm-cli \(version)")
    case "-h", "--help", "help": print(usage)
    default: say(usage); exit(2)
    }
} catch let e as UTMError {
    say("error: \(e.message)"); exit(e.code)
} catch {
    say("error: \(error)"); exit(1)
}
