import Foundation
import UTMCore
import StockUTM

// ssh asks this executable for the build password once; see Askpass.
Askpass.answerIfAsked()

let usage = """
utm-cli: a local macOS base for stock UTM on Apple Silicon, its copies and their verification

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
      --repository <folder>  the utm-cli checkout with the guest assets (default: found from this executable)

  utm-cli copy create <base.utm> <name> [--key <key.pub>] [--skip-base-check]
                                          its owner is an administrator of the guest, on a native desktop; run again to finish an
                                          interrupted creation
  utm-cli copy start <name> [--show]
  utm-cli copy ssh <name> [command...]
  utm-cli copy credential <name>          the copy's own password, for its console, Screen Sharing, sudo and System Settings
  utm-cli copy screen <name> [--off]      switch Screen Sharing on in the copy over SSH and open it through an SSH
                                          forward; --off closes the forward and switches it off again
  utm-cli copy stop <name>
  utm-cli copy drop-seed <name>           detach the first-boot seed disk of a stopped copy
  utm-cli copy remove <name>
  utm-cli copy list

  utm-cli verify macos --base <base.utm> [--report <folder>] [--keep-failed]

  utm-cli version

Local data (cache, workspaces, copies): ~/utm-data, or the folder in UTM_DATA.
"""

func say(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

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

func buildCommand(_ argv: [String]) throws {
    guard argv.first == "macos" else { throw UTMError("usage: utm-cli build macos ... (utm-cli --help lists the options)", code: 2) }
    let a = try Arguments(Array(argv.dropFirst()), options: ["restore-url", "build", "sha256", "config", "revision", "output", "work", "disk-gib", "memory-mib", "cpu-cores", "source-commit", "repository"],
                          flags: ["keep-work", "keep-failed", "no-publisher-check", "no-screen-sharing", "check-source"])
    guard a.positional.isEmpty else { throw UTMError("unexpected argument: \(a.positional[0])", code: 2) }
    let restore = try RestoreSource(url: try a.required("restore-url"), build: try a.required("build"), sha256: try a.required("sha256"))
    let runner = SystemRunner(), data = DataRoot(), progress = StepLog()
    let builder = BaseBuilder(runner: runner, vm: UTMApplication(runner: runner), data: data, progress: progress)
    // The source check reads only the restore image named on the command line: it needs no checkout.
    if a.flag("check-source") {
        let image = try builder.verifiedRestoreImage(restore, publisherCheck: !a.flag("no-publisher-check"))
        say("restore image: \(image.check)")
        print("source ok  \(restore.sha256)  \(image.file.path)")
        return
    }
    let repository = try findRepository(a.value("repository"))
    let configFile = a.value("config").map { URL(fileURLWithPath: $0).standardizedFileURL } ?? repository.appendingPathComponent("builder/macos/build.toml")
    func number(_ k: String, _ d: Int) throws -> Int {
        guard let v = a.value(k) else { return d }
        guard let n = Int(v), n > 0 else { throw UTMError("--\(k) must be a number", code: 2) }
        return n
    }
    var request = BuildRequest(restore: restore, configFile: configFile, revision: try a.required("revision"),
                               output: URL(fileURLWithPath: try a.required("output")), repository: repository, executable: executablePath())
    request.work = a.value("work").map { URL(fileURLWithPath: $0) }
    request.keepWork = a.flag("keep-work"); request.keepFailedMachine = a.flag("keep-failed")
    request.diskGiB = try number("disk-gib", 64); request.memoryMiB = try number("memory-mib", 6144); request.cpuCores = try number("cpu-cores", 4)
    request.publisherCheck = !a.flag("no-publisher-check"); request.screenSharing = !a.flag("no-screen-sharing")
    request.sourceCommit = a.value("source-commit")
    _ = try builder.validate(request)      // arguments and paths, before UTM is even looked for
    try requireUTM()
    let result = try builder.build(request)
    print("bundle    \(result.bundle.path)  (tree sha256 \(result.treeDigest))")
    print("manifest  \(result.manifest.path)")
}

func copyCommand(_ argv: [String]) throws {
    guard let verb = argv.first else { throw UTMError("usage: utm-cli copy create|start|ssh|credential|screen|stop|drop-seed|remove|list", code: 2) }
    let rest = Array(argv.dropFirst())
    let runner = SystemRunner()
    let copies = CopyManager(runner: runner, vm: UTMApplication(runner: runner), data: DataRoot())
    copies.log = say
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
    case "start":
        let a = try Arguments(rest, options: [], flags: ["show"])
        let name = try one(a)
        let s = try copies.start(name, show: a.flag("show"))
        say("\(name) ready for SSH at \(s.address) after \(s.seconds) s; host key \(s.hostKey)")
    case "ssh":
        guard let name = rest.first else { throw UTMError("usage: utm-cli copy ssh <name> [command...]", code: 2) }
        let session = try copies.ssh(try copies.load(name))
        // The terminal goes to ssh itself: this process is replaced by it.
        let args = ["/usr/bin/ssh"] + session.options + [session.destination] + rest.dropFirst()
        let c = args.map { strdup($0) } + [nil]
        execv("/usr/bin/ssh", c)
        throw UTMError("cannot run ssh: \(String(cString: strerror(errno)))")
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
    case "stop":
        let name = try one(try Arguments(rest, options: [], flags: []))
        say("\(name): \(try copies.stop(name).description)")
    case "drop-seed":
        let name = try one(try Arguments(rest, options: [], flags: []))
        try copies.dropSeed(name); say("\(name): the seed disk is detached; its other drives are as they were")
    case "remove":
        let name = try one(try Arguments(rest, options: [], flags: []))
        try copies.remove(name); say("\(name) removed")
    case "list":
        for r in copies.all() { print("\(r.name)\t\(r.state == .ready ? "ready" : "creation interrupted")\tscreen-sharing=\(r.screenSharing ? "on" : "off")\t\(r.id)\t\(r.address ?? "-")") }
        _ = try copies.entries()       // a folder that cannot be listed is an error, not an empty list
        for name in copies.unreadable() { say("\(copies.directory(name).path): its identity record cannot be read; no copy is created or started until it is repaired or removed") }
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
    let progress = StepLog(file: report.appendingPathComponent("verify.log"))
    let vm = UTMApplication(runner: runner)
    let verifier = Verifier(runner: runner, vm: vm, copies: CopyManager(runner: runner, vm: vm, data: data), progress: progress)
    verifier.keepFailed = a.flag("keep-failed")
    if !(try verifier.verify(base: base, report: report)) { exit(1) }
}

let argv = Array(CommandLine.arguments.dropFirst())
do {
    switch argv.first {
    case "build": try buildCommand(Array(argv.dropFirst()))
    case "copy": try copyCommand(Array(argv.dropFirst()))
    case "verify": try verifyCommand(Array(argv.dropFirst()))
    case "version", "--version": print("utm-cli 0.1.0")
    case "-h", "--help", "help": print(usage)
    default: say(usage); exit(2)
    }
} catch let e as UTMError {
    say("error: \(e.message)"); exit(e.code)
} catch {
    say("error: \(error)"); exit(1)
}
