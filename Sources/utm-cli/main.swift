import Foundation
import CLICore
import Recipes
import StockUTM
import GuestAccess
import AccessControl

let version = "0.1.0"
var home = Home()

func out(_ s: String = "") { print(s); fflush(stdout) }
func row(_ k: String, _ v: String) { out(k.padding(toLength: 22, withPad: " ", startingAt: 0) + v) }
func expand(_ p: String) -> URL { URL(fileURLWithPath: (p as NSString).expandingTildeInPath).standardizedFileURL }

func catalog(_ a: Args) throws -> Catalog {
    guard let p = a.option("catalog") ?? ProcessInfo.processInfo.environment["UTM_RECIPES"] else {
        throw CLIError("give the recipe source tree with --catalog <folder> or the environment variable UTM_RECIPES", code: 2)
    }
    return try Catalog(root: expand(p))
}
func manager() -> InstanceManager { let m = InstanceManager(home: home, host: UTMApp()); m.log = { out($0) }; return m }

let usage = """
utm-cli \(version): build, run and share llama.cpp virtual machines with stock UTM on an Apple Silicon Mac.
An independent tool for UTM; not part of UTM and not endorsed by its authors.

Owner, on the Mac that runs the VM:
  utm-cli doctor                                   check what this Mac needs
  utm-cli recipe list|resolve <id> [--guest G] [--version V]      (--catalog <folder> or UTM_RECIPES)
  utm-cli image build <id> --guest G [--version V] [--output <folder>] [--allow-unverified]
  utm-cli image register <package.utm> [--allow-unverified]       verify a package and remember it
  utm-cli image list | verify <image>
  utm-cli instance create <name> --image <image> [--desktop] [--network isolated|outbound] [--memory <MiB>]
  utm-cli instance memory <name> <MiB>             change the memory of a stopped instance
  utm-cli instance list | status <name> | start <name> [--no-wait] [--overcommit] | stop <name> [--force] | restart <name>
  utm-cli instance attach <name> <disk-image> [--read-only]      add a data disk (a copy) to a stopped instance
  utm-cli instance remove <name> --confirm <identifier>
  utm-cli ssh <name> [command]                     owner shell in the guest
  utm-cli model add <name> <file.gguf>             copy a model into the guest
  utm-cli verify <name>                            one real completion; GPU device and layer offload
  utm-cli bench <name> [--runs N] [--max-tokens N] [--cold] [--json]    reproducible benchmark
  utm-cli desktop enable [--new-credential]|disable|status [--print] <name>    guest desktop through SSH
  utm-cli access ...                               remote control and grants: see utm-cli access help

Remote client (optional shortcuts; plain OpenSSH is enough):
  utm-cli remote <profile-folder> status|start|stop|restart|ssh|desktop|api

  utm-cli version | help
State is kept in ~/.utm-cli (or UTM_CLI_HOME). To uninstall: remove instances first, then delete the utm-cli
binary and that folder. utm-cli never installs anything else.
"""

func cmdDoctor() -> Int32 {
    var bad = 0
    func check(_ name: String, _ ok: Bool, _ detail: String) { out("\(ok ? "ok  " : "MISSING") \(name): \(detail)"); if !ok { bad += 1 } }
    var u = utsname(); uname(&u)
    let machine = withUnsafeBytes(of: &u.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    check("Apple Silicon", machine == "arm64", machine)
    check("UTM", UTMApp.installedVersion != nil, UTMApp.installedVersion.map { "stock UTM \($0) in /Applications" } ?? "install UTM from https://mac.getutm.app")
    for t in ["ssh", "ssh-keygen", "ssh-keyscan", "scp", "hdiutil", "osascript"] { check(t, Shell.which(t) != nil, Shell.which(t) ?? "not found") }
    check("sshd (for remote control)", FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd"), "/usr/sbin/sshd, run without root on a port you choose; Remote Login stays as it is")
    if UTMApp.installedVersion != nil {
        do { let n = try UTMApp().list().count; check("UTM automation", true, "allowed; UTM lists \(n) VM(s)") }
        catch { check("UTM automation", false, "\(error)") }
    }
    let free = (try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? 0
    check("free disk space", free > 20 << 30, "\(free >> 30) GiB (an image build needs 60 to 90 GiB, an instance a few)")
    row("state folder", home.root.path)
    return bad == 0 ? 0 : 1
}

func cmdRecipe(_ a: Args) throws -> Int32 {
    let c = try catalog(a)
    switch try a.arg(0, "list or resolve") {
    case "list":
        for v in c.versions {
            var marks: [String] = [v.status]
            if c.recommended["\(v.id)/\(v.guest)"] == v.version { marks.append("recommended") }
            if c.latest["\(v.id)/\(v.guest)"] == v.version { marks.append("latest") }
            out("\(v.id)\t\(v.guest)\t\(v.compute)\t\(v.version)\t\(marks.joined(separator: ","))")
        }
        return 0
    case "resolve":
        switch c.resolve(id: try a.arg(1, "recipe id"), guest: a.option("guest"), version: a.option("version"), channel: a.option("channel") ?? "recommended", allowUnverified: a.flag("allow-unverified")) {
        case .ok(let v): row("recipe", v.ref); row("status", v.status); row("compute", v.compute); row("path", c.root.appendingPathComponent(v.path).path); row("artifact", v.artifact); return 0
        case .needGuest(let g): out("choose a guest with --guest: \(g.joined(separator: ", "))"); return 2
        case .unknown(let m): out(m); return 2
        case .withdrawn(let v): out("\(v.ref) is withdrawn: \(v.withdrawnReason ?? "")"); return 3
        case .unverified(let v): out("\(v.ref) is an unverified candidate and cannot be selected. To build it for testing, name the version and pass --allow-unverified"); return 4
        }
    default: throw CLIError("utm-cli recipe list|resolve", code: 2)
    }
}

func imageSource(_ name: String) throws -> ImageSource {
    guard let i = ImageRegistry(home).find(name) else { throw CLIError("no registered image named \(name). See: utm-cli image list") }
    return ImageSource(name: i.name, package: URL(fileURLWithPath: i.package), recipe: i.recipe, guest: i.guest, digest: i.digest)
}

func cmdImage(_ a: Args) throws -> Int32 {
    let reg = ImageRegistry(home)
    switch try a.arg(0, "build, register, list, verify or forget") {
    case "list":
        for i in reg.all() { out("\(i.name)\t\(i.guest)\t\(i.recipe)\tsha256:\(i.digest)\t\(i.package)") }
        return 0
    case "verify":
        let i = try imageSource(try a.arg(1, "image"))
        let v = ImageRegistry.verify(package: i.package, expectDigest: i.digest)
        row("image", i.name); row("digest", v.digest); row("result", v.ok ? "verified: \(v.detail)" : "FAILED: \(v.detail)")
        return v.ok ? 0 : 1
    case "register":
        let i = try reg.register(package: expand(try a.arg(1, "package")), catalog: try? catalog(a), allowUnverified: a.flag("allow-unverified"))
        row("registered", i.name); row("recipe", i.recipe); row("digest", "sha256:\(i.digest)"); row("package", i.package)
        out("The package stays where it is and is only read. Instances are copies.")
        return 0
    case "forget":
        let n = try a.arg(1, "image"); guard reg.find(n) != nil else { throw CLIError("no registered image named \(n)") }
        try reg.forget(n); out("forgotten: \(n) (the package itself was not touched)"); return 0
    case "build":
        let c = try catalog(a)
        guard case .ok(let v) = c.resolve(id: try a.arg(1, "recipe id"), guest: a.option("guest"), version: a.option("version"), allowUnverified: a.flag("allow-unverified")) else {
            _ = try cmdRecipe(try Args(["resolve"] + Array(CommandLine.arguments.dropFirst(3)), flags: ["allow-unverified"])); return 2
        }
        let output = expand(a.option("output") ?? "~/utm-images"), work = expand(a.option("work") ?? "~/utm-build/\(v.artifact.replacingOccurrences(of: ".utm", with: ""))")
        let script = c.root.appendingPathComponent(v.path).appendingPathComponent("build.sh")
        guard FileManager.default.fileExists(atPath: script.path) else { throw CLIError("the recipe has no build.sh: \(script.path)") }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        out("building \(v.ref) with the recipe's own build.sh\n  work folder: \(work.path)\n  output:      \(output.path)")
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = [script.path, work.path, output.path]
        try p.run(); p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw CLIError("the build failed (exit \(p.terminationStatus)); nothing was registered") }
        let i = try reg.register(package: output.appendingPathComponent(v.artifact), catalog: c, allowUnverified: a.flag("allow-unverified"))
        row("registered", i.name); row("digest", "sha256:\(i.digest)")
        return 0
    default: throw CLIError("utm-cli image build|register|list|verify|forget", code: 2)
    }
}

func printStatus(_ m: InstanceManager, _ i: Instance) {
    row("instance", i.name); row("identifier", i.id); row("guest", i.guest); row("recipe", i.recipe)
    row("image", "\(i.image) sha256:\(i.imageDigest.prefix(16))…"); if let c = try? NativeConfig.read(m.paths(i.name).package), let mm = NativeConfig.memoryMiB(c) { row("memory", "\(mm) MiB") }; row("network", i.network + (i.sshPort.map { ", guest SSH on 127.0.0.1:\($0)" } ?? ""))
    let s = m.status(i); row("power", s)
    if s == "started", let c = try? m.ssh(i), c.hasPinnedKey, let p = try? m.profile(i) {
        let r = m.readiness(c, p); row("guest", r.ready ? "ready (\(r.line))" : "not ready: \(r.line)")
        row("guest host key", c.hostKeyFingerprint())
    }
}

func cmdInstance(_ a: Args) throws -> Int32 {
    let m = manager()
    let sub = try a.arg(0, "create, list, status, start, stop, restart or remove")
    if sub == "list" { for i in m.all() { out("\(i.name)\t\(i.guest)\t\(m.status(i))\t\(i.id)\t\(i.image)") }; return 0 }
    let name = try a.arg(1, "instance name")
    switch sub {
    case "create":
        let img = try imageSource(try a.require("image"))
        let i = try m.create(name: name, from: img, desktop: a.flag("desktop"), network: a.option("network") ?? "isolated", memoryMiB: a.option("memory").flatMap { Int($0) }) { p in
            let v = ImageRegistry.verify(package: p, expectDigest: img.digest); return (v.ok, v.digest, v.detail) }
        printStatus(m, i); return 0
    case "status": printStatus(m, try m.get(name)); return 0
    case "start":
        let i = try m.get(name); let t0 = try m.start(i, overcommit: a.flag("overcommit"))
        out("started in UTM after \(String(format: "%.1f", Date().timeIntervalSince(t0))) s; waiting for the guest's readiness marker")
        if a.flag("no-wait") { return 0 }
        let (c, r) = try m.waitReady(i)
        row("ready", "\(String(format: "%.1f", Date().timeIntervalSince(t0))) s after start; \(r.line)"); row("guest host key", c.hostKeyFingerprint())
        return 0
    case "stop": out("stopped: \(try m.stop(try m.get(name), force: a.flag("force")))"); return 0
    case "restart":
        let i = try m.get(name); out("stopped: \(try m.stop(i, force: a.flag("force")))")
        let t0 = try m.start(i); let (_, r) = try m.waitReady(i)
        row("ready", "\(String(format: "%.1f", Date().timeIntervalSince(t0))) s after start; \(r.line)"); return 0
    case "memory":
        guard let mib = Int(try a.arg(2, "memory in MiB")) else { throw CLIError("memory is a number of MiB", code: 2) }
        try m.setMemory(try m.get(name), miB: mib); out("memory of \(name): \(mib) MiB from its next start"); return 0
    case "attach":
        let n = try m.attachDisk(try m.get(name), image: expand(try a.arg(2, "disk image file")), readOnly: a.flag("read-only"))
        out("attached: \(n) as a \(a.flag("read-only") ? "read-only" : "writable") data disk (a copy inside the instance)"); return 0
    case "remove":
        let i = try m.get(name)
        guard let c = a.option("confirm") else { out("To remove instance \(i.name) and its disk for good, repeat with: --confirm \(i.id)"); return 2 }
        try m.remove(i, confirm: c, protected: ImageRegistry(home).all().map(\.package))
        out("removed: \(i.name) (\(i.id)). Its image was not touched."); return 0
    default: throw CLIError("utm-cli instance create|list|status|start|stop|restart|memory|attach|remove", code: 2)
    }
}

func cmdSSH(_ a: Args) throws -> Int32 {
    let m = manager(); let i = try m.get(try a.arg(0, "instance name")); let c = try m.ssh(i)
    guard c.pinHostKeyIfAbsent() else { throw CLIError("the guest's SSH does not answer") }
    let rest = Array(a.positional.dropFirst())
    var argv = ["/usr/bin/ssh"] + c.sshArguments; if rest.isEmpty { argv.insert("-t", at: 1) } else { argv.append(rest.joined(separator: " ")) }
    let cargs = argv.map { strdup($0) } + [nil]
    execv("/usr/bin/ssh", cargs); throw CLIError("cannot run ssh")
}

func cmdModel(_ a: Args) throws -> Int32 {
    guard try a.arg(0, "add") == "add" else { throw CLIError("utm-cli model add <instance> <file.gguf>", code: 2) }
    let m = manager(); let i = try m.get(try a.arg(1, "instance name")); let p = try m.profile(i); let c = try m.ssh(i)
    let file = expand(try a.arg(2, "model file")); let name = file.lastPathComponent
    guard name.range(of: "^[A-Za-z0-9._-]+\\.gguf$", options: .regularExpression) != nil else { throw CLIError("the model file name must be plain letters, digits, dot, underscore or hyphen and end in .gguf") }
    let sha = try PackageDigest.sha256(of: file); row("model", name); row("sha256", sha)
    let r = c.copy(local: file, remote: "\(p.modelDirectory)/\(name).part"); guard r.ok else { throw CLIError("copy failed: \(r.stderr)") }
    let v = c.run("cd \(p.modelDirectory) && [ \"$(\(p.sha256) \(name).part | cut -d' ' -f1)\" = \(sha) ] && mv \(name).part \(name) && echo ok", timeout: 120)
    guard v.out == "ok" else { throw CLIError("the copy in the guest does not have the same digest; it was left as \(name).part") }
    out("copied and verified in the guest; llama-server picks it up by itself"); return 0
}

func cmdVerify(_ a: Args) throws -> Int32 {
    let m = manager(); let i = try m.get(try a.arg(0, "instance name")); let p = try m.profile(i); let c = try m.ssh(i)
    let (w, raw) = WorkloadResult.check(c, p)
    if a.flag("raw") { out(raw) }
    row("http", w.http); row("answer", w.answer); row("device", w.device); row("offload", w.offload); row("tokens per second", w.tokensPerSecond.map { String(format: "%.1f", $0) } ?? "not reported")
    if !w.failure.isEmpty { row("guest check", w.failure) }
    let ok = w.passed(p); row("result", ok ? "pass: GPU device and full layer offload" : "FAIL (a CPU fallback or a missing model is a failure)")
    return ok ? 0 : 1
}

do {
    let argv = Array(CommandLine.arguments.dropFirst())
    guard let cmd = argv.first else { out(usage); exit(0) }
    if let x = argv.firstIndex(of: "--home"), x + 1 < argv.count { home = Home(URL(fileURLWithPath: argv[x + 1])) }
    let a = try Args(Array(argv.dropFirst()), flags: ["allow-unverified", "desktop", "force", "json", "raw", "print", "no-wait", "cold", "read-only", "new-credential", "overcommit"])
    let code: Int32
    switch cmd {
    case "help", "--help", "-h": out(usage); code = 0
    case "version", "--version": out("utm-cli \(version)"); code = 0
    case "doctor": code = cmdDoctor()
    case "recipe": code = try cmdRecipe(a)
    case "image": code = try cmdImage(a)
    case "instance": code = try cmdInstance(a)
    case "ssh": code = try cmdSSH(a)
    case "model": code = try cmdModel(a)
    case "verify": code = try cmdVerify(a)
    case "bench": code = try cmdBench(a)
    case "access": code = try cmdAccess(a)
    case "desktop": code = try cmdDesktop(a)
    case "remote": code = try cmdRemote(a)
    case "gate": code = cmdGate(a)
    default: FileHandle.standardError.write(Data("utm-cli: unknown command \(cmd). See: utm-cli help\n".utf8)); code = 2
    }
    exit(code)
} catch let e as CLIError {
    FileHandle.standardError.write(Data("utm-cli: \(e.message)\n".utf8)); exit(e.code)
} catch {
    FileHandle.standardError.write(Data("utm-cli: \(error)\n".utf8)); exit(1)
}
