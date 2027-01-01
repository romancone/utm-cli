import Foundation
import UTMCore
import StockUTM

let version = BuilderIdentity.version

// During a build ssh starts this executable once to be told the build password: started with the variable set,
// it prints the file the variable names and exits. Nothing else is done in that role.
if let file = ProcessInfo.processInfo.environment[Askpass.variable] {
    guard let secret = FileManager.default.contents(atPath: file) else { exit(1) }
    FileHandle.standardOutput.write(secret + Data("\n".utf8))
    exit(0)
}

let usage = """
utm-cli: Ubuntu, Debian and macOS virtual machines for stock UTM on Apple Silicon, from pinned bases and recipes

Instances
  utm-cli catalog list [--os ubuntu|debian|macos]   the bases and applications of the recipe catalog
  utm-cli create <name> --base <base | bundle.utm> [options]
      --base <base>            a base of the catalog, e.g. ubuntu-26.04-arm64-r1 or debian-13-arm64-r1 (downloaded
                               and verified) or macos-27-arm64-r1 (the one built on this Mac); or the path of a
                               local bundle, which needs no catalog
      --app <app>/<revision>   an application of the catalog, e.g. llama.cpp/b13499-r1; without it, a bare guest.
                               Ubuntu and Debian share the Linux applications
      --app-dir <folder>       an application folder of your own: compose.yaml for Linux, mise.toml for macOS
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
      --package-update, --package-upgrade   Linux first boot: refresh the package index, install upgrades (each off)
      run again with the same inputs to finish an interrupted creation
      A new instance's account is vmuser, an administrator of the guest, reached with the instance's key
  utm-cli start <name> [--port <guest>=<local>]... [--show] [--no-app]
                                               boots, waits for SSH, hands the application to the guest, forwards
                                               each of its interfaces to this Mac's loopback and prints the
                                               addresses; run again to reopen a missing forward. --port fixes the
                                               local port of a guest port, --auto-ports lets them be chosen again;
                                               --no-app leaves the application for later.
                                               An interface is reported as reachable when its address answers at
                                               all, and as verified only on a 2xx answer (a WebSocket: on the
                                               switch of protocols). A recipe may declare a check for an
                                               interface (UTM_CHECK_API=/models beside UTM_VAR_API): that path
                                               under the address is then asked by start, status, restart and
                                               replace, and the address given to clients stays the same
  utm-cli status <name> [--service-url <url>]  power, connectivity, SSH, storage, service, acceleration, settings,
                                               interfaces with their addresses, workspace, guide
  utm-cli stop <name> [--force]                asks the guest to shut down; --force may cut its power if it does not
  utm-cli restart <name> [--force]             stops, waits for the confirmed stop, starts
  utm-cli remove <name>                        removes a stopped instance and its disk; never its base
  utm-cli list
  utm-cli replace <name> --as <new name> [--app <app>/<revision>] [--env KEY=VALUE]... [--unset KEY]...
                                               other settings or another recipe revision mean a new VM: it is made,
                                               the old one is stopped, the new one started and checked, and only
                                               then is the old one removed. Settings the new recipe takes are kept.
                                               Every interface of the new VM must be verified, so one whose
                                               address takes no plain request needs a check in its recipe.
                                               A VM with a drive attached from outside is not replaced, and
                                               neither is one whose new plan has autostart off
  utm-cli ssh <name> [command...]
  utm-cli put <name> <file> <path in the guest>
  utm-cli bench <name> --url <url in the guest> --request <file.json> [--warm 5] [--metrics <key>]
                [--evidence <pattern>]... [--artifact <path in the guest>]... [--output <folder>]
                                               an application's HTTP interface, measured; it qualifies no hardware

Hardware qualification (the reference benchmark: llama-bench with Llama 2 7B Q4_0, 512 prompt tokens, 128
generated, 5 repetitions; the tool and the model are yours and are verified, nothing is downloaded for you)
  utm-cli init --llama-bench <path> --model <Llama-2-7B-Q4_0.gguf> [--snapshot <file>]
                                               once: measures native Metal on this Mac and compares it with the
                                               developers' rates for exactly this chip and GPU core count. A path
                                               without a valid reference benchmark is unverified. Creating and
                                               starting instances never runs or needs a benchmark
  utm-cli qualify native --llama-bench <path> --model <gguf> [--cpu]      a voluntary new native run; --cpu is a control
  utm-cli qualify guest <name> (--llama-bench <path in the guest> | --container-image <image>)
                --model <path in the guest> [--no-shim] [--cpu]
                                               the same benchmark in a running instance of at least 8192 MiB,
                                               compared with native Metal measured on this Mac
  utm-cli qualify show [<record>] [--all]      each path's grade, the measurements, the evidence and the reasons
  utm-cli qualify evaluate <record.json>       the result calculated again from a record's inputs
  utm-cli qualify mlx [<name>] --benchmark <mlx_lm.benchmark> --model <folder> [--shim]
                                               the additional MLX measurement, reported apart; qualifies nothing

Workspace (JupyterLab is in every base built with this version, and off)
  utm-cli workspace <name> web [--port <n>]    the Web mode: JupyterLab runs in the guest, on its loopback address,
                                               and an SSH forward brings it to this Mac's loopback (port 8888
                                               when it is free). It asks for the instance's token. SSH and the
                                               application stay as they are; the mode survives restarts
  utm-cli workspace <name> cli                 the CLI mode: JupyterLab is stopped and disabled, the forward closed
  utm-cli workspace <name> status
  utm-cli workspace <name> token               prints the instance's own token, for its owner. It is made in the
                                               guest, differs for every instance and is shown by no other command
  utm-cli workspace <name> kernel <kernel> --python <interpreter in the guest>
  utm-cli workspace <name> kernel <kernel> --service <Compose service>
                                               a notebook kernel in an application's own environment: an
                                               interpreter of the guest, or a one-off container of a Linux
                                               application's service. For applications whose guide says they
                                               support notebooks. The files of ~/workspace are the same over SSH,
                                               in JupyterLab and in such a kernel

Bases
  utm-cli base get <base>                      download, verify and unpack a published Linux base
  utm-cli base verify <base | bundle.utm> [--quick]
  utm-cli build --base <base> --output <folder> [options]
                                               the pins of one base read from the catalog and handed to the
                                               builder; --catalog-commit <sha> or --catalog <folder> names the catalog
  utm-cli build <ubuntu|debian|macos> --source-url <url> --build <id> --sha256 <hex> | --sha512 <hex>
                --input <file> --revision <rN> --output <folder> [options]
                                               the same build from explicit values: no catalog and no checkout
      --source-url <url>     the publisher's image: Canonical's cloud image (.img), Debian's generic ARM64 cloud
                             image (.qcow2), or Apple's restore image (.ipsw)
      --build <id>           the publisher's build: Canonical's serial (20261212), Debian's full build identifier
                             (20261217-2695), or the macOS build (26C62); checked against the installed guest
      --sha256 <hex>         the image's SHA-256, for Ubuntu and macOS; checked before anything boots
      --sha512 <hex>         the image's SHA-512, for Debian, as its publisher lists it
      --input <file>         the one build input: the build-only cloud-init document for Linux, build.toml for macOS
      --revision <rN>        image revision, e.g. r1
      --output <folder>      where the sealed bundle and its records are written. Linux: <tag>.utm, <tag>-utm.zip,
                             <tag>.build.json (the full local report) and, for a build from recorded commits,
                             <tag>.manifest.json (the public manifest). macOS: <tag>.utm and <tag>.manifest.json
      --release <version>    26.04 for Ubuntu, 13 for Debian, 27 for macOS (the defaults, and the ones supported)
      --recipe-commit <sha>  the catalog commit the input comes from, recorded in the manifests
      --work <folder>        build workspace, removed afterwards: a new or empty folder, apart from the output
      --keep-work            keep the workspace after a successful build
      --keep-failed          leave the build machine in UTM when the build fails
      --disk-gib <n>, --memory-mib <n>, --cpu-cores <n>   of the image (Linux 24, 6144, 4; macOS 64, 6144, 4)
      --no-publisher-check   do not compare with the publisher's own list (SHA256SUMS, SHA512SUMS, Apple's catalog)
      --check-source         download and verify the source image, then stop
      --check-inputs         check the arguments, the input and what this version can build, then stop
      macOS only:
      --automate-consent     your authorization to do the one step at the build machine for you: Screen Sharing is
                             switched on in the guest's System Settings through UTM's own input commands. It stops
                             when it is not sure of what it sees, and the step is then yours as without it
      --no-screen-sharing    skip that step: the base then has no Screen Sharing permission
  utm-cli verify linux --archive <tag>-utm.zip --manifest <tag>.manifest.json [--sealed <tag>.utm] [--clones 2]
                [--base <base>] [--work <folder>] [--probe-url <https address>] [--container-image <image>]
                                               the archive before extraction, one template that never starts, UTM
                                               clones with fresh identities and first-boot data, one after another
  utm-cli verify macos --base <base.utm> [--report <folder>] [--keep-failed]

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

  utm-cli version                         the version and the exact builder commit this program was built from

Catalog: romancone/utm-recipes at the commit this version was tested with; --catalog <folder> reads a local
checkout, --catalog-commit <sha> another published commit. A --json flag prints a command's result as JSON.
Local data (cache, bases, workspaces, instances): ~/utm-data, or the folder in UTM_DATA.
"""

/// The commit of the catalog a file was read from: the catalog's own, or that of the Git checkout the file is
/// in when it is committed there unchanged. Nil when neither is known; a build then has no public manifest.
func recipeCommit(of file: URL, catalog: CatalogSnapshot?, explicit: String?, runner: CommandRunner) throws -> String? {
    if let explicit { return explicit }
    if let c = catalog?.commit { return c }
    let dir = file.deletingLastPathComponent().path, git = "/usr/bin/git"
    guard runner.run(git, ["-C", dir, "ls-files", "--error-unmatch", "--", file.lastPathComponent]).ok else { return nil }
    guard runner.run(git, ["--no-optional-locks", "-C", dir, "status", "--porcelain", "--", file.lastPathComponent]).out.isEmpty else {
        throw UTMError("\(file.path) has uncommitted changes in its repository; commit them or pass --recipe-commit", code: 2)
    }
    let head = runner.run(git, ["-C", dir, "rev-parse", "HEAD"])
    return head.ok ? head.out : nil
}

func buildCommand(_ argv: [String]) throws {
    let buildUsage = "usage: utm-cli build --base <base> --output <folder> | utm-cli build <ubuntu|debian|macos> --source-url <url> --build <id> --sha256|--sha512 <hex> --input <file> --revision <rN> --output <folder> (utm-cli --help lists the options)"
    var rest = argv
    var named: GuestKind?
    if let first = rest.first, !first.hasPrefix("--") {
        guard let g = GuestKind(rawValue: first) else { throw UTMError(buildUsage, code: 2) }
        named = g; rest.removeFirst()
    }
    let a = try Arguments(rest, options: catalogOptions.union(["base", "source-url", "build", "sha256", "sha512", "input", "revision", "release", "output", "work", "disk-gib", "memory-mib", "cpu-cores", "recipe-commit"]),
                          flags: ["keep-work", "keep-failed", "no-publisher-check", "no-screen-sharing", "automate-consent", "check-source", "check-inputs"])
    guard a.positional.isEmpty else { throw UTMError("unexpected argument: \(a.positional[0])", code: 2) }
    guard !(a.flag("check-inputs") && a.flag("check-source")) else {
        throw UTMError("--check-inputs checks without touching the source image and --check-source downloads and verifies it; give one of them", code: 2)
    }
    // The inputs are explicit values either way: named on the command line, or read from the catalog's pins
    // for one base and then handed to the same builder. The builder itself never reads a catalog.
    let runner = SystemRunner(), data = DataRoot(), progress = StepLog(emit: say)
    var catalog: CatalogSnapshot?, pinned: CatalogSnapshot.PinnedBuild?
    if let id = a.value("base") {
        for k in ["source-url", "build", "sha256", "sha512", "input", "revision", "release"] where a.value(k) != nil { throw UTMError("--base reads \(k) from the catalog; do not give --\(k) as well", code: 2) }
        catalog = try Session().catalog(a)
        pinned = try catalog!.pinnedBuild(id)
        if let named, named != pinned!.base.os { throw UTMError("\(id) is a \(pinned!.base.os.rawValue) base, not \(named.rawValue)", code: 2) }
        say("\(id): \(pinned!.source.url), build \(pinned!.source.build), from the catalog \(catalog!.commit ?? catalog!.root.path)")
    }
    guard let os = pinned?.base.os ?? named else { throw UTMError(buildUsage, code: 2) }
    let release = try pinned?.base.release ?? a.value("release") ?? (os == .ubuntu ? "26.04" : os == .debian ? "13" : BuildRequest.release)
    let url = try pinned?.source.url ?? a.required("source-url"), build = try pinned?.source.build ?? a.required("build")
    let wanted = os.sourceDigest, other = wanted == "sha256" ? "sha512" : "sha256"
    guard a.value(other) == nil else { throw UTMError("a \(os.rawValue) source is pinned by --\(wanted), not --\(other)", code: 2) }
    let digest = try pinned?.source.digest ?? a.required(wanted)
    let needsInputs = !a.flag("check-source")
    let input = try pinned?.input ?? (needsInputs ? URL(fileURLWithPath: try a.required("input")).standardizedFileURL : URL(fileURLWithPath: a.value("input") ?? "/dev/null"))
    let revision = try pinned?.base.revision ?? (needsInputs ? a.required("revision") : a.value("revision") ?? "r1")
    func number(_ k: String, _ d: Int) throws -> Int { try a.number(k) ?? d }

    if os.isLinux {
        for k in ["no-screen-sharing", "automate-consent"] where a.flag(k) { throw UTMError("--\(k) belongs to a macOS build", code: 2) }
        let source = try LinuxSource(os: os, release: release, url: url, build: build, digest: digest)
        let builder = LinuxBuilder(runner: runner, vm: UTMApplication(runner: runner), data: data, progress: progress)
        if a.flag("check-source") {
            let image = try builder.verifiedSource(source, publisherCheck: !a.flag("no-publisher-check"))
            say("source image: \(image.check)")
            print("source ok  \(source.digest)  \(image.file.path)")
            return
        }
        var request = LinuxBuildRequest(source: source, input: input, revision: revision, output: URL(fileURLWithPath: try a.required("output")))
        request.work = a.value("work").map { URL(fileURLWithPath: $0) }
        request.keepWork = a.flag("keep-work"); request.keepFailedMachine = a.flag("keep-failed")
        request.diskGiB = try number("disk-gib", 24); request.memoryMiB = try number("memory-mib", 6144); request.cpuCores = try number("cpu-cores", 4)
        request.publisherCheck = !a.flag("no-publisher-check")
        request.recipeCommit = try recipeCommit(of: input, catalog: catalog, explicit: a.value("recipe-commit"), runner: runner)
        _ = try builder.validate(request)
        if a.flag("check-inputs") {
            _ = try LinuxBuilder.qemuImg()
            print("inputs ok  \(request.name)  source \(source.build)  input \(input.path)  \(BuilderIdentity.current.summary)")
            return
        }
        try requireUTM()
        let result = try builder.build(request)
        print("bundle    \(result.bundle.path)  (tree sha256 \(result.treeDigest))")
        print("archive   \(result.archive.path)")
        print("sha256    \(result.archiveDigest)")
        print("report    \(result.report.path)")
        print("manifest  \(result.manifest?.path ?? "none: see the report")")
        print("use it    utm-cli create <name> --base \(result.bundle.path)")
        return
    }

    guard release == BuildRequest.release else { throw UTMError(.incompatible, "this version builds macOS \(BuildRequest.release); it has no macOS \(release)", code: 2) }
    let restore = try RestoreSource(url: url, build: build, sha256: digest)
    let builder = BaseBuilder(runner: runner, vm: UTMApplication(runner: runner), data: data, progress: progress)
    builder.console = { UTMConsole(machine: $0, runner: runner) }
    // The source check reads only the restore image.
    if a.flag("check-source") {
        let image = try builder.verifiedRestoreImage(restore, publisherCheck: !a.flag("no-publisher-check"))
        say("restore image: \(image.check)")
        print("source ok  \(restore.sha256)  \(image.file.path)")
        return
    }
    var request = BuildRequest(restore: restore, configFile: input, revision: revision, output: URL(fileURLWithPath: try a.required("output")), executable: executablePath())
    request.work = a.value("work").map { URL(fileURLWithPath: $0) }
    request.keepWork = a.flag("keep-work"); request.keepFailedMachine = a.flag("keep-failed")
    request.diskGiB = try number("disk-gib", 64); request.memoryMiB = try number("memory-mib", 6144); request.cpuCores = try number("cpu-cores", 4)
    request.publisherCheck = !a.flag("no-publisher-check"); request.screenSharing = !a.flag("no-screen-sharing")
    guard !(a.flag("automate-consent") && a.flag("no-screen-sharing")) else { throw UTMError("--automate-consent does the Screen Sharing step and --no-screen-sharing skips it; give one of them", code: 2) }
    request.automateConsent = a.flag("automate-consent")
    request.recipeCommit = try recipeCommit(of: input, catalog: catalog, explicit: a.value("recipe-commit"), runner: runner)
    _ = try builder.validate(request)      // arguments, the input and paths, before UTM is even looked for
    if a.flag("check-inputs") {
        print("inputs ok  \(request.name)  restore \(restore.build)  input \(input.path)  \(BuilderIdentity.current.summary)")
        return
    }
    try requireUTM()
    let result = try builder.build(request)
    print("bundle    \(result.bundle.path)  (tree sha256 \(result.treeDigest))")
    print("manifest  \(result.manifest.path)")
    print("use it    utm-cli create <name> --base \(result.bundle.path)")
}

func workspaceCommand(_ argv: [String]) throws {
    let wsUsage = "usage: utm-cli workspace <name> web [--port <n>] | cli | status | token | kernel <kernel> --python <interpreter> | kernel <kernel> --service <Compose service>   [--json]"
    let a = try Arguments(argv, options: ["port", "python", "service"], flags: ["json"])
    guard a.positional.count >= 2 else { throw UTMError(wsUsage, code: 2) }
    let name = a.positional[0], verb = a.positional[1]
    let s = Session()
    func show(_ w: WorkspaceStatus) throws {
        if a.flag("json") { try printJSON(w); return }
        say("\(name): workspace mode \(w.mode), JupyterLab \(w.jupyterlab) \(w.service) in the guest; files in \(w.files), the same over SSH and in JupyterLab")
        if let address = w.address {
            say("  open      \(address)   on this Mac only, through SSH\(w.access.map { "; it \($0)" } ?? "")")
            say("  token     utm-cli workspace \(name) token   (this instance's own; paste it into the page)")
            say("  back      utm-cli workspace \(name) cli     (SSH and the application stay as they are)")
        } else if w.mode == "web" { say("  the workspace is enabled in the guest, but no forward is open on this Mac: utm-cli workspace \(name) web opens it") }
    }
    switch verb {
    case "web":
        guard a.positional.count == 2 else { throw UTMError(wsUsage, code: 2) }
        try show(try s.copies.workspace(name, web: true, port: try a.number("port")))
    case "cli":
        guard a.positional.count == 2, a.value("port") == nil else { throw UTMError(wsUsage, code: 2) }
        try show(try s.copies.workspace(name, web: false))
    case "status":
        guard a.positional.count == 2 else { throw UTMError(wsUsage, code: 2) }
        try show(try s.copies.workspaceStatus(name))
    case "token":
        guard a.positional.count == 2 else { throw UTMError(wsUsage, code: 2) }
        // Standard output only, on the owner's own request; nothing else of this program prints or keeps it.
        print(try s.copies.workspaceToken(name))
    case "kernel":
        guard a.positional.count == 3 else { throw UTMError(wsUsage, code: 2) }
        say("\(name): \(try s.copies.workspaceKernel(name, kernel: a.positional[2], python: a.value("python"), service: a.value("service")))")
    default: throw UTMError(wsUsage, code: 2)
    }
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

func verifyLinuxCommand(_ argv: [String]) throws {
    let a = try Arguments(argv, options: catalogOptions.union(["archive", "manifest", "sealed", "clones", "work", "probe-url", "container-image", "base"]), flags: [])
    guard a.positional.isEmpty else { throw UTMError("unexpected argument: \(a.positional[0])", code: 2) }
    var request = LinuxVerifier.Request(archive: URL(fileURLWithPath: try a.required("archive")).standardizedFileURL, manifest: URL(fileURLWithPath: try a.required("manifest")).standardizedFileURL)
    request.sealed = a.value("sealed").map { URL(fileURLWithPath: $0).standardizedFileURL }
    request.work = a.value("work").map { URL(fileURLWithPath: $0) }
    if let n = try a.number("clones") { request.clones = n }
    if let u = a.value("probe-url") { request.probeURL = u }
    if let i = a.value("container-image") { request.containerImage = i }
    // With --base the archive is also compared with the catalog's pins for that base.
    if let id = a.value("base") { request.pin = try Session().catalog(a).base(id) }
    try requireUTM()
    let runner = SystemRunner()
    let verifier = LinuxVerifier(runner: runner, vm: UTMApplication(runner: runner), data: DataRoot(), progress: StepLog(emit: say))
    let passed = try verifier.verify(request)
    print("\(passed ? "PASS" : "FAIL")  \(verifier.lines.filter { $0.outcome == "ok" }.count) checks passed, \(verifier.lines.filter { $0.outcome == "FAIL" }.count) failed")
    if !passed { exit(1) }
}

func verifyCommand(_ argv: [String]) throws {
    if argv.first == "linux" { return try verifyLinuxCommand(Array(argv.dropFirst())) }
    guard argv.first == "macos" else { throw UTMError("usage: utm-cli verify linux --archive <zip> --manifest <json> [options] | utm-cli verify macos --base <base.utm> [options]", code: 2) }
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
    case "init": try initCommand(rest)
    case "qualify": try qualifyCommand(rest)
    case "build": try buildCommand(rest)
    case "copy": try copyCommand(rest)
    case "verify": try verifyCommand(rest)
    case "workspace": try workspaceCommand(rest)
    case "access": try Access().run(rest)
    case "version", "--version": print(BuilderIdentity.current.summary)
    case "-h", "--help", "help": print(usage)
    default: say(usage); exit(2)
    }
} catch let e as UTMError {
    say("error: \(e.message)"); exit(e.code)
} catch {
    say("error: \(error)"); exit(1)
}
