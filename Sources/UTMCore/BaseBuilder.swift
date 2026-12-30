import Foundation

/// Everything one macOS base build is asked to do. All of it comes from the command line; there is no catalog.
public struct BuildRequest {
    /// Apple's restore image, named by the caller.
    public var restore: RestoreSource
    /// build.toml: the builder's pins.
    public var configFile: URL
    public var revision: String
    public var output: URL
    public var work: URL?
    public var keepWork = false
    public var keepFailedMachine = false
    public var diskGiB = 64, memoryMiB = 6144, cpuCores = 4
    public var publisherCheck = true
    public var screenSharing = true
    /// The owner's explicit authorization to do the Screen Sharing step for them: the builder then switches it on
    /// in the guest's System Settings through the adapter's console input. Off unless asked for.
    public var automateConsent = false
    /// The commit of the catalog the configuration comes from, when the caller knows it.
    public var recipeCommit: String?
    /// The calling executable, which ssh starts once to be told the build password (see Askpass).
    public var executable: String
    public init(restore: RestoreSource, configFile: URL, revision: String, output: URL, executable: String) {
        self.restore = restore; self.configFile = configFile; self.revision = revision; self.output = output; self.executable = executable
    }
    public static let release = "27"
    public var name: String { "macos-\(BuildRequest.release)-arm64-\(revision)" }
}

public struct BuildResult { public let bundle: URL, manifest: URL, treeDigest: String }

/// ssh asks an external program for a password when it has no terminal. The build names the calling executable
/// as that program and the password file in this variable; the executable answers (the CLI does, at its start).
/// The password is in no argument list.
public enum Askpass {
    public static let variable = "UTM_CLI_ASKPASS_FILE"
}

/// Builds one sealed macOS base: restore, provisioning, guest preparation, shim, self-test, the one manual step,
/// seal, export and record. Every decision, wait, retry and cleanup is here; the guest scripts only act in the guest.
public final class BaseBuilder {
    public static let login = "vmuser"
    public static let guestLib = "/usr/local/libexec/utm-base"
    static let stage = "/private/tmp/utm-build"

    let runner: CommandRunner
    let vm: BuildAdapter
    let data: DataRoot
    let progress: StepLog
    /// Replaced in tests so that nothing waits in real time.
    public var sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    /// The console of a machine by its name, from the adapter. Without one the Screen Sharing step is a person's.
    public var console: ((String) -> ConsoleInput)?
    public var consentWaitSeconds = 45 * 60
    public var installWaitSeconds = 30 * 60

    public init(runner: CommandRunner, vm: BuildAdapter, data: DataRoot, progress: StepLog) {
        self.runner = runner; self.vm = vm; self.data = data; self.progress = progress
    }

    // MARK: Checks that need no machine

    /// Argument and path checks. Nothing is created, downloaded or started before these pass.
    public func validate(_ request: BuildRequest) throws -> (pins: BuilderPins, configDigest: String, work: URL, output: URL) {
        guard Names.revision(request.revision) else { throw UTMError("--revision must look like r1", code: 2) }
        guard request.diskGiB >= 32, request.memoryMiB >= 4096, request.cpuCores >= 2 else { throw UTMError("a macOS guest needs at least 32 GiB of disk, 4096 MiB of memory and 2 cores", code: 2) }
        let loaded = try BuildConfig.load(request.configFile)
        let output = PathSafety.resolved(request.output.path)
        let work = PathSafety.resolved(request.work?.path ?? data.work.appendingPathComponent("\(request.name)-\(Stamp.compact())").path)
        try PathSafety.checkWorkspace(work: work, output: output)
        for existing in [output.appendingPathComponent("\(request.name).utm"), output.appendingPathComponent("\(request.name).manifest.json"), output.appendingPathComponent("logs")] where Files.exists(existing) {
            throw UTMError("\(existing.path) exists already; choose another --output", code: 2)
        }
        if let c = request.recipeCommit, !Names.commit(c) { throw UTMError("--recipe-commit is a full commit, 40 hexadecimal digits", code: 2) }
        return (loaded.pins, loaded.sha256, work, output)
    }

    /// The restore image in the cache: downloaded once, then equal to --sha256 and, unless told otherwise, to
    /// Apple's own list. Nothing is installed before this returns.
    public func verifiedRestoreImage(_ source: RestoreSource, publisherCheck: Bool, catalog: Data? = nil) throws -> (file: URL, check: String) {
        try Files.makeDirectory(data.cache)
        let file = data.cache.appendingPathComponent(source.fileName)
        let got: String = try cacheEntry(file) {
            if !Files.exists(file) {
                progress.step("downloading \(source.url)")
                let part = file.appendingPathExtension("part")
                try runner.require("downloading the restore image (run again to resume)", "/usr/bin/curl", ["-fL", "--proto", "=https,file", "--retry", "3", "-C", "-", "-o", part.path, source.url], timeout: 6 * 3600)
                try FileManager.default.moveItem(at: part, to: file)
            }
            progress.step("verifying the restore image against --sha256")
            return try Digest.sha256(file)
        }
        guard got == source.sha256 else { throw UTMError(.digestMismatch, "restore image digest \(got) does not match --sha256 \(source.sha256) (\(file.path)); nothing was installed") }
        guard publisherCheck else { return (file, "equal to --sha256; Apple's restore catalog was not compared (--no-publisher-check)") }
        let list: Data
        if let catalog { list = catalog } else {
            let r = try runner.require("reading Apple's restore catalog (use --no-publisher-check for an image Apple no longer lists)", "/usr/bin/curl", ["-fsS", "--proto", "=https", AppleRestoreCatalog.address], timeout: 120)
            list = Data(r.stdout.utf8)
        }
        guard let listed = AppleRestoreCatalog.listedSHA1(catalog: list, build: source.build, url: source.url) else {
            throw UTMError("Apple's restore catalog does not list build \(source.build) at this address for virtual Macs (use --no-publisher-check for an image Apple no longer lists)")
        }
        guard try Digest.sha1(file) == listed else { throw UTMError("the restore image does not have the SHA-1 Apple's catalog lists for build \(source.build)") }
        return (file, "equal to --sha256; build, address and SHA-1 equal to Apple's restore catalog for \(AppleRestoreCatalog.virtualMac) at \(AppleRestoreCatalog.address), fetched at build time")
    }

    /// One build at a time looks at, downloads, moves and reads a file of the cache. Builds with different
    /// workspaces share the cache and so the partial file of a download; the lock is a file beside the entry, held
    /// until the entry was read, and a second build waits for it and then finds the finished file.
    func cacheEntry<T>(_ file: URL, _ body: () throws -> T) throws -> T {
        let fd = open(file.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw UTMError("cannot lock \(file.path): \(String(cString: strerror(errno)))") }
        defer { flock(fd, LOCK_UN); close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            progress.step("waiting for another build that is using \(file.lastPathComponent)")
            guard flock(fd, LOCK_EX) == 0 else { throw UTMError("cannot lock \(file.path): \(String(cString: strerror(errno)))") }
        }
        return try body()
    }

    func cachedTool(_ name: String, _ tool: BuilderPins.Tool) throws -> URL {
        try Files.makeDirectory(data.cache)
        let file = data.cache.appendingPathComponent("\(name)-\(tool.version).tar.gz")
        try cacheEntry(file) {
            if !Files.exists(file) {
                let part = file.appendingPathExtension("part")
                try runner.require("downloading \(name)", "/usr/bin/curl", ["-fsSL", "--proto", "=https", "--retry", "3", "-o", part.path, tool.url], timeout: 900)
                try FileManager.default.moveItem(at: part, to: file)
            }
            guard try Digest.sha256(file) == tool.sha256 else { throw UTMError("\(file.path) does not match the pinned SHA-256 of \(name)") }
        }
        return file
    }

    // MARK: The build

    public func build(_ request: BuildRequest) throws -> BuildResult {
        let checked = try validate(request)
        let inputs = checked.pins, restore = request.restore, output = checked.output
        guard runner.run("/usr/bin/sw_vers", ["-productVersion"]).out.split(separator: ".").first.flatMap({ Int($0) }) ?? 0 >= 27 else {
            throw UTMError("macOS guests with Guest Provisioning need macOS 27 or later on this Mac")
        }
        // The workspace is this build's own folder: created here, or adopted while empty, and the only thing
        // removed. It is taken now, before the long download and verification, so nothing else can fill or adopt
        // the folder in between.
        let fm = FileManager.default
        try Files.makeDirectory(checked.work.deletingLastPathComponent())
        let workspace = try Workspace.acquire(checked.work)
        let work = workspace.directory
        var timings: [String: Int] = [:]
        var mark = Date()
        func lap(_ phase: String) { timings[phase] = Int(Date().timeIntervalSince(mark)); mark = Date() }
        let image: (file: URL, check: String)
        do { image = try verifiedRestoreImage(restore, publisherCheck: request.publisherCheck) }
        catch { workspace.release(); throw error }
        lap("source")
        progress.step("restore image: \(image.check)")
        let logs = work.url.appendingPathComponent("logs"); try Files.makeDirectory(logs)
        progress.logFile = work.url.appendingPathComponent("build.log")
        let identity = BuilderIdentity.current
        if identity.clean != true { progress.note("warning: \(identity.summary); the manifest records that") }
        progress.step("\(identity.summary), image \(request.name), workspace \(work.url.path)")

        let miseArchive = try cachedTool("mise", inputs.tools.mise), uvArchive = try cachedTool("uv", inputs.tools.uv)
        progress.step("guest tools: mise \(inputs.tools.mise.version), uv \(inputs.tools.uv.version), digests equal to the configuration")

        // What goes to the guest: the guest assets, the inputs, the two archives and the shim built here.
        let staged = work.url.appendingPathComponent("utm-build"); try Files.makeDirectory(staged, mode: 0o755)
        progress.step("Metal capability shim: fetching \(inputs.metal_shim.repository) at \(inputs.metal_shim.commit)")
        let shim = try ShimBuilder(runner: runner).build(inputs.metal_shim, source: work.url.appendingPathComponent("shim-source"), output: staged.appendingPathComponent("metal-shim"), logs: logs)
        progress.step("Metal capability shim: built with \(shim.compiler), SDK \(shim.sdk); library sha256 \(shim.libraryDigest); artifact verification passed")
        try GuestAssets.stage(GuestAssets.macos, into: staged.appendingPathComponent("macos"))
        // The guest reads the builder's pins as JSON, which macOS can read without added tools.
        try Files.writeJSON(inputs, to: staged.appendingPathComponent("pins.json"), mode: 0o644)
        try fm.copyItem(at: miseArchive, to: staged.appendingPathComponent("mise.tar.gz"))
        try fm.copyItem(at: uvArchive, to: staged.appendingPathComponent("uv.tar.gz"))
        let assets = GuestAssets.digest(GuestAssets.macos)
        let sealItems = try SealRecord.items(inSealScript: String(decoding: GuestAssets.named("seal.sh", in: GuestAssets.macos).bytes, as: UTF8.self))
        lap("shim and tools")

        // From here on a machine exists. It is this build's own: by default it is removed when the build fails.
        let machineName = "build-\(request.name)-\(Stamp.compact())"
        let passwordFile = work.url.appendingPathComponent("build-password"), key = work.url.appendingPathComponent("build_key")
        var machine: String?
        var finished = false
        defer {
            for secret in [passwordFile, key, key.appendingPathExtension("pub")] { try? fm.removeItem(at: secret) }
            if !finished {
                // A listing that fails does not mean the machine is gone: removal is tried then as well, and a
                // machine that could not be removed is reported, not passed over.
                if let id = machine, (try? vm.exists(id)) != false {
                    if request.keepFailedMachine { progress.note("build failed; the build machine \(machineName) is left in UTM for inspection") }
                    else {
                        try? vm.stop(id, by: .kill); _ = vm.wait(id, status: "stopped", seconds: 30, sleep: sleep)
                        do {
                            try vm.delete(id)
                            progress.note("build failed; the build machine \(machineName) was removed (keep it with --keep-failed)")
                        } catch {
                            progress.note("build failed, and the build machine \(machineName) (\(id)) could not be removed from UTM: \(error). Remove it in UTM")
                        }
                    }
                }
                progress.note("nothing was written to \(output.path); workspace kept: \(work.url.path)")
            }
        }

        progress.step("creating the build machine in UTM (\(request.cpuCores) cores, \(request.memoryMiB) MiB, \(request.diskGiB) GiB) and installing macOS; this takes several minutes")
        let id = try vm.createMacOS(name: machineName, restoreImage: image.file, memoryMiB: request.memoryMiB, cpuCores: request.cpuCores, diskMiB: request.diskGiB * 1024)
        machine = id
        var installing = true
        let installEnd = Date().addingTimeInterval(TimeInterval(installWaitSeconds))
        while installing && Date() < installEnd { installing = try vm.installProgress(id).installing; if installing { sleep(5) } }
        guard !installing else { throw UTMError("macOS installation did not finish in \(installWaitSeconds / 60) minutes") }
        progress.step("macOS installed")
        lap("restore")

        // Guest Provisioning: the console account with a throwaway password of 12 hexadecimal characters (short
        // enough to type at the build machine if ever needed), automatic login and Remote Login.
        let password = (0..<6).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        try Files.write(password, to: passwordFile, mode: 0o600)
        try vm.startProvisioning(id, account: ProvisioningAccount(username: BaseBuilder.login, fullName: "UTM guest", passwordFile: passwordFile))
        progress.step("waiting for the provisioned guest to answer on SSH")
        var address: String?
        for _ in 0..<600 {
            if let ip = vm.ipv4(id), Network.portOpen(ip, 22, timeout: 2, runner: runner) { address = ip; break }
            sleep(2)
        }
        guard let ip = address else { throw UTMError("provisioning failed: the build machine got no address or never opened SSH. It is not ready and nothing was sealed") }
        try runner.require("making the build key", "/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", machineName, "-f", key.path])
        let knownHosts = work.url.appendingPathComponent("known_hosts")
        let ssh = GuestSSH(user: BaseBuilder.login, host: ip, key: key, knownHosts: knownHosts, runner: runner)
        try installBuildKey(ssh: ssh, passwordFile: passwordFile, executable: request.executable)
        guard ssh.waitUntilReachable(seconds: 120, sleep: sleep) else { throw UTMError("provisioning failed: the build machine does not accept the build key") }
        let guestVersion = try ssh.require("reading the guest version", "sw_vers -productVersion")
        let guestBuild = try ssh.require("reading the guest build", "sw_vers -buildVersion")
        let guestModel = try ssh.require("reading the guest model", "sysctl -n hw.model")
        guard guestBuild == restore.build else { throw UTMError("the installed guest reports build '\(guestBuild)', not --build \(restore.build)") }
        guard guestVersion.split(separator: ".").first.map(String.init) == BuildRequest.release else { throw UTMError("the installed guest reports macOS \(guestVersion), not release \(BuildRequest.release)") }
        progress.step("guest: macOS \(guestVersion) (\(guestBuild)), \(guestModel), at \(ip)")
        lap("provisioning")

        // Prepare: the copy service and its helpers, the firewall, the pinned tools and the shim.
        progress.step("preparing the guest")
        try ssh.require("clearing the staging folder", "rm -rf \(BaseBuilder.stage)")
        try ssh.copy(staged, to: BaseBuilder.stage, recursive: true)
        // sudo reads the first line; prepare.sh reads the second to move the secure token. Loading the firewall at the
        // end cuts this session, so prepare.sh writes its result to a file in the guest and goes on without the
        // session; the result is read from that file over a new connection, once it holds its last line.
        let report = "\(BaseBuilder.stage)/prepare.out"
        let first = ssh.run("sudo -S -p '' /bin/bash -c " + ShellQuote.quote("/bin/bash \(BaseBuilder.stage)/macos/prepare.sh \(BaseBuilder.stage) > \(report) 2>&1"),
                            input: Data((password + "\n" + password + "\n").utf8), timeout: 1800)
        var prepared = ""
        let prepareEnd = Date().addingTimeInterval(180)
        repeat {
            if case .exited(0, let text, _) = ssh.run("cat \(report)", timeout: 20) { prepared = text.trimmingCharacters(in: .whitespacesAndNewlines) }
            if prepared.hasSuffix("prepare=complete") { break }
            // A script that ended with a status of its own has failed; one whose session was cut is still to finish.
            if case .exited(let status, _, _) = first, status != 0 { break }
            sleep(3)
        } while Date() < prepareEnd
        try? Files.write(prepared, to: logs.appendingPathComponent("prepare.txt"), mode: 0o644)
        guard prepared.contains("prepared: "), prepared.hasSuffix("prepare=complete") else { throw UTMError("preparing the guest failed: \(prepared.isEmpty ? first.output : prepared)") }
        guard ssh.waitUntilReachable(seconds: 60, sleep: sleep) else { throw UTMError("the build machine stopped answering after prepare") }
        let installedShim = try ssh.require("reading the shim in the guest", "shasum -a 256 \(ShimBuild.guestDirectory)/\(ShimBuild.library)").split(separator: " ").first.map(String.init)
        guard installedShim == shim.libraryDigest else { throw UTMError("the shim in the guest is not the one built here") }
        // The workspace as prepare.sh reports it: the pinned JupyterLab on its own Python, its LaunchAgent disabled.
        var ws: [String: String] = [:]
        for field in prepared.split(separator: "\n").first(where: { $0.hasPrefix("workspace: ") })?.dropFirst("workspace: ".count).split(separator: " ") ?? [] {
            let f = field.split(separator: "=", maxSplits: 1).map(String.init); if f.count == 2 { ws[f[0]] = f[1] }
        }
        guard ws["jupyterlab"] == inputs.workspace.jupyterlab, ws["python"] == inputs.workspace.python, ws["agent"] == "disabled" else {
            throw UTMError("the workspace in the guest is not JupyterLab \(inputs.workspace.jupyterlab) on Python \(inputs.workspace.python) with its LaunchAgent disabled: \(ws)")
        }
        progress.step("workspace: JupyterLab \(ws["jupyterlab"] ?? "") on Python \(ws["python"] ?? ""), \((Int(ws["disk_kib"] ?? "") ?? 0) / 1024) MiB, LaunchAgent disabled")
        lap("prepare")

        // The firewall as loaded: the installed ruleset is the reviewed file, and pf holds its rules.
        let rulesetDigest = GuestAssets.named("guard.pf.conf", in: GuestAssets.macos).sha256
        let installedRules = try ssh.require("reading the guest ruleset", "shasum -a 256 \(BaseBuilder.guestLib)/guard.pf.conf").split(separator: " ").first.map(String.init)
        guard installedRules == rulesetDigest else { throw UTMError("the firewall ruleset in the guest is not the builder's") }
        let loaded = ssh.sudo(["/sbin/pfctl", "-s", "rules"], password: password)
        let rules = loaded.stdout.split(separator: "\n").filter { !$0.isEmpty }
        guard loaded.succeeded, rules.contains(where: { $0.hasPrefix("block drop in quick proto tcp ") }), rules.contains(where: { $0.hasPrefix("block return out inet6 ") }) else {
            throw UTMError("the guest firewall is not in effect after prepare: \(loaded.output)")
        }
        try? Files.write(loaded.stdout, to: logs.appendingPathComponent("firewall-rules.txt"), mode: 0o644)
        progress.step("guest firewall: the installed ruleset is the builder's and \(rules.count) rules are loaded")

        // The shim in the guest: the probe without it, then through the launcher every application uses.
        let stock = ssh.run("\(ShimBuild.guestDirectory)/metal-capabilities 1009")
        let probeRun = ssh.run("\(ShimBuild.launcher) probe")
        let probe = ProbeOutcome.from(probeRun)
        try? Files.write(stock.output, to: logs.appendingPathComponent("probe-stock.txt"), mode: 0o644)
        try? Files.write(probeRun.output, to: logs.appendingPathComponent("probe-shim.txt"), mode: 0o644)
        let override = runner.run("/usr/bin/defaults", ["read", "com.apple.gpusw.ParavirtualizedGraphics", "ForceUnrestrictedDeviceFeatureLevel"])
        switch probe {
        case .passed: progress.step("capability probe in the guest: passed with the shim")
        case .failed: progress.step("warning: the capability probe failed in the guest. The base is built, but applications that require the shim will refuse to start on this Mac")
        default: throw UTMError("the capability probe could not be run in the guest: \(probe.label)")
        }

        // Self-test: the real first-boot service with a test seed, a key login and a refused password login.
        do {
            let folder = work.url.appendingPathComponent("utm-selftest")
            try? fm.removeItem(at: folder); try Files.makeDirectory(folder, mode: 0o755)
            let testKey = folder.appendingPathComponent("key")
            try runner.require("making the self-test key", "/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "selftest", "-f", testKey.path])
            let seed = try Seed(hostname: "selftest", publicKey: Files.text(testKey.appendingPathExtension("pub")) ?? "")
            try seed.writeImage(to: folder.appendingPathComponent("seed.iso"), scratch: work.url, runner: runner)
            try Files.write(GuestAssets.named("selftest.sh", in: GuestAssets.macos).bytes, to: folder.appendingPathComponent("selftest.sh"), mode: 0o755)
            try ssh.require("clearing the self-test folder", "rm -rf /private/tmp/utm-selftest")
            try ssh.copy(folder, to: "/private/tmp/utm-selftest", recursive: true)
            let r = ssh.sudo(["/bin/bash", "/private/tmp/utm-selftest/selftest.sh", "/private/tmp/utm-selftest"], password: password)
            try? Files.write(r.output, to: logs.appendingPathComponent("selftest.txt"), mode: 0o644)
            guard r.succeeded, r.output.contains("selftest=passed") else { throw UTMError("the first-boot self-test failed: \(r.output)") }
            try? fm.removeItem(at: folder)
        }
        progress.step("first-boot self-test passed")
        lap("self-test")

        // The one step for a person: macOS grants Screen Sharing its permissions only to someone at the machine.
        var manual: [BaseManifest.ManualAction] = []
        var consent: [String] = []
        func permission() -> String {
            let s = ssh.sudo(["\(BaseBuilder.guestLib)/utm-base-desktop", "status"], password: password).stdout
            return s.split(separator: " ").first { $0.hasPrefix("permission=") }.map { String($0.dropFirst("permission=".count)) } ?? "unknown"
        }
        func clipboard(_ text: String) {
            _ = ssh.run("sudo -S -p '' launchctl asuser $(id -u \(BaseBuilder.login)) sudo -u \(BaseBuilder.login) /usr/bin/pbcopy", input: Data((password + "\n" + text).utf8))
        }
        if request.screenSharing {
            var consentNote = "manual"
            if permission() != "granted", request.automateConsent, let console {
                // The owner asked for it: the same switch and the same dialog of macOS, through the console input of
                // the adapter. The driver looks before every input and stops when it is not sure; the step is then
                // a person's, as without it.
                clipboard(password)
                let began = Date()
                var driver = ScreenSharingConsent(guest: BuildConsentGuest(ssh: ssh, password: password), console: console(machineName))
                driver.log = { self.progress.step("Screen Sharing consent: \($0)") }; driver.sleep = sleep
                switch driver.run() {
                case .granted, .alreadyGranted:
                    clipboard("")
                    consentNote = "automated through stock UTM's console input with the owner's authorization, \(Int(Date().timeIntervalSince(began))) s"
                case .stopped(let reason, let inputs):
                    // A stop after the permission is there means something else is not as expected, another
                    // service changed for example. Nobody is left to finish the step, and such a guest is not sealed.
                    if permission() == "granted" {
                        clipboard("")
                        throw UTMError("the automated Screen Sharing step stopped after macOS had granted the permission: \(reason). The guest is not in the expected state and was not sealed; build again, or without --automate-consent")
                    }
                    consentNote = "automation stopped after \(inputs) inputs (\(reason)); left to a person"
                    progress.note("the automated Screen Sharing step stopped: \(reason). It is now a person's step")
                }
                consent.append(consentNote)
            }
            if permission() != "granted" {
                clipboard(password)
                let began = Date()
                progress.note("""

                    ACTION NEEDED in the UTM window of \(machineName) (logged in as "UTM guest"):
                      1. Open System Settings > General > Sharing and switch Screen Sharing on.
                      2. If it asks for a password: click the password field, press Cmd-V, then Return.
                         (Or type it: it is the 12 characters in \(passwordFile.path))
                    The build continues by itself when the guest reports the permission (it waits up to \(consentWaitSeconds / 60) minutes).

                    """)
                let end = began.addingTimeInterval(TimeInterval(consentWaitSeconds))
                var granted = false
                while Date() < end { if permission() == "granted" { granted = true; break }; sleep(10) }
                clipboard("")
                guard granted else { throw UTMError("Screen Sharing was not switched on at the build machine within \(consentWaitSeconds / 60) minutes; run the build again, or pass --no-screen-sharing") }
                manual.append(.init(action: "Screen Sharing switched on by a person in the build machine window, so macOS granted its screen and input permissions", waited_seconds: Int(Date().timeIntervalSince(began))))
            }
            progress.step("Screen Sharing permission: granted at the build machine")
        } else { progress.step("Screen Sharing permission: skipped (--no-screen-sharing)") }
        lap("guest consent")

        // Seal: checks first, then a detached phase that replaces both passwords, removes build access and shuts down.
        progress.step("sealing")
        try ssh.require("staging the seal", "rm -rf /private/tmp/utm-seal && mkdir -m 700 /private/tmp/utm-seal")
        try ssh.copy(staged.appendingPathComponent("macos/seal.sh"), to: "/private/tmp/utm-seal/seal.sh")
        let phase1 = ssh.sudo(["/bin/bash", "/private/tmp/utm-seal/seal.sh"], password: password, moreInput: password + "\n")
        try? Files.write(phase1.output, to: logs.appendingPathComponent("seal.txt"), mode: 0o644)
        guard phase1.succeeded, phase1.output.contains("seal=phase1-done") else { throw UTMError("sealing failed; nothing was exported: \(phase1.output)") }
        guard vm.wait(id, status: "stopped", seconds: 360, sleep: sleep) else { throw UTMError("the build machine did not shut down after the seal") }
        for secret in [passwordFile, key, key.appendingPathExtension("pub")] { try? fm.removeItem(at: secret) }
        progress.step("powered off; the build password and key are deleted")
        lap("seal")

        // Export, then the proof: a stopped machine says nothing, the guest's own record on the exported disk does.
        progress.step("exporting the bundle from UTM")
        let exported = work.url.appendingPathComponent("export.utm")
        try vm.export(id, to: exported)
        for _ in 0..<600 where !Files.exists(exported.appendingPathComponent("config.plist")) { sleep(1) }
        guard Files.exists(exported.appendingPathComponent("config.plist")) else { throw UTMError("UTM did not export the bundle") }
        let recordText = try GuestDisk(runner: runner).read(bundle: exported, path: "var/db/utm-base/seal.txt")
        try? Files.write(recordText, to: logs.appendingPathComponent("seal-record.txt"), mode: 0o644)
        let record = try BaseBuilder.confirmedSeal(recordText, items: sealItems)
        progress.step("seal confirmed by the guest's record: \(sealItems.count) items and the completion line")
        try vm.delete(id); machine = nil

        // The bundle: final name, no screenshot. It moves to the output folder while it is still writable (a
        // read-only folder cannot be renamed), is made read-only there and then inventoried. Until the manifest is
        // written, a failure takes the bundle out of the output folder again.
        var config = try BundleConfig(bundle: exported)
        config.setName(request.name); try config.write(to: exported)
        try? fm.removeItem(at: exported.appendingPathComponent("screenshot.png"))
        runner.run("/usr/bin/xattr", ["-cr", exported.path])
        let createdOutput = !Files.exists(output)
        try Files.makeDirectory(output, mode: 0o755)
        let bundle = output.appendingPathComponent("\(request.name).utm"), manifestFile = output.appendingPathComponent("\(request.name).manifest.json")
        try fm.moveItem(at: exported, to: bundle)
        var recorded = false
        defer {
            if !recorded {
                OwnedDirectory(url: bundle).remove()
                try? fm.removeItem(at: manifestFile)
                if createdOutput { _ = rmdir(output.path) }                 // rmdir removes it only when it is empty
            }
        }
        Files.setWritable(bundle, false)
        progress.step("computing the bundle digest")
        let tree = try Digest.tree(bundle)
        let bytes = try tree.files.reduce(0) { $0 + ((try fm.attributesOfItem(atPath: bundle.appendingPathComponent($1.path).path)[.size] as? Int) ?? 0) }
        lap("export")

        var manifest = BaseManifest(
            name: request.name, os: "macos", release: BuildRequest.release, arch: "arm64", revision: request.revision,
            built_utc: Stamp.iso(), build_seconds: progress.seconds,
            source: .init(url: restore.url, build: restore.build, version: guestVersion, sha256: restore.sha256,
                          bytes: (try fm.attributesOfItem(atPath: image.file.path)[.size] as? Int) ?? 0, checksum_check: image.check),
            config: .init(file: request.configFile.lastPathComponent, sha256: checked.configDigest, source_repository_commit: request.recipeCommit, tools: inputs.tools),
            builder: .init(version: identity.version, commit: identity.commit, clean: identity.clean, uncommitted_files: nil, guest_assets_sha256: assets.digest, guest_assets: assets.files),
            host: .init(macos: "\(runner.run("/usr/bin/sw_vers", ["-productVersion"]).out) (\(runner.run("/usr/bin/sw_vers", ["-buildVersion"]).out))",
                        utm: (try? vm.version()) ?? "unknown", model: runner.run("/usr/sbin/sysctl", ["-n", "hw.model"]).out,
                        memory_gib: Int(ProcessInfo.processInfo.physicalMemory >> 30), compiler: shim.compiler, macos_sdk: shim.sdk),
            guest: .init(version: guestVersion, build: guestBuild, model: guestModel, login_user: BaseBuilder.login, seal_record: record.lines,
                         screen_sharing: request.screenSharing ? "permission granted at the build; switched off in the base" : "no permission in the base (--no-screen-sharing)"),
            metal_shim: .init(repository: inputs.metal_shim.repository, commit: inputs.metal_shim.commit, path: inputs.metal_shim.path,
                              source_files: shim.sourceFiles, install_dir: ShimBuild.guestDirectory, launcher: ShimBuild.launcher, files: shim.files,
                              verification: .init(artifacts: "Scripts/verify.sh of the source passed; the library in the guest has the digest in files",
                                                  probe_without_shim: stock.output.split(separator: "\n").map(String.init),
                                                  probe_with_shim: probeRun.output.split(separator: "\n").map(String.init), probe: probe.label,
                                                  host_ForceUnrestrictedDeviceFeatureLevel: override.ok ? override.out : "not set")),
            firewall: .init(ruleset_sha256: rulesetDigest, loaded_rules: rules.count, verified: "the installed ruleset has this digest and pf held its rules in the build machine"),
            copies: ["account": "administrator of the guest with the copy's own password; sudo asks for it, except for the Screen Sharing switch", "desktop": "automatic login to an unlocked native desktop", "screen_sharing": "off; switched on and off over SSH by the copy's owner, reached through SSH only",
                     "metal_shim": "installed in every copy; utm-metal-shim refuses to start a program without it or when its probe fails"],
            manual_actions: manual,
            hardware: .init(architecture: "aarch64", cpu_cores: request.cpuCores, memory_mib: request.memoryMiB, disk_gib: request.diskGiB, backend: "Apple", network: "shared"),
            bundle: .init(name: "\(request.name).utm", tree_sha256: tree.digest, bytes: bytes,
                          digest_method: "SHA-256 over the lines \"<sha256>  ./<path>\" of every file in the bundle, sorted by path", files: tree.files))

        manifest.workspace = .init(jupyterlab: ws["jupyterlab"] ?? "", python: ws["python"] ?? "", disk_kib: Int(ws["disk_kib"] ?? "") ?? 0,
                                   agent: "org.utm.base.workspace, installed and disabled", location: "/usr/local/lib/utm-base/workspace")
        manifest.timings = timings
        manifest.interventions = .init(
            host_authorization: ["none during this build; macOS asks once, on the first use, whether this program may control UTM"],
            restore: ["none: UTM installed macOS from the verified restore image"],
            guest_consent: consent + (manual.isEmpty ? (consent.isEmpty ? [request.screenSharing ? "none: the permission was there already" : "skipped (--no-screen-sharing)"] : []) : manual.map { "manual, by a person at the build machine's window, \($0.waited_seconds) s: \($0.action)" }),
            sign_in: ["none: Guest Provisioning made the account; no Apple Account is signed in"])
        progress.step("writing the manifest")
        try Files.writeJSON(manifest, to: manifestFile, mode: 0o444)
        // The proof that what was written is what was built: the bundle is read again and compared with its record.
        guard try Digest.tree(bundle).digest == BaseManifest.load(forBundle: bundle).bundle.tree_sha256 else { throw UTMError(.digestMismatch, "the written bundle does not match its manifest") }
        progress.step("done")
        if let log = progress.logFile { try? fm.copyItem(at: log, to: logs.appendingPathComponent("build.log")) }
        try fm.copyItem(at: logs, to: output.appendingPathComponent("logs"))
        recorded = true
        finished = true
        if !request.keepWork { work.remove() }
        return BuildResult(bundle: bundle, manifest: manifestFile, treeDigest: tree.digest)
    }

    /// The seal record of a stopped build machine, accepted only when the guest confirmed every item and the
    /// completion. An interrupted or failed seal is an error, and the caller packages nothing.
    public static func confirmedSeal(_ text: String, items: [String]) throws -> SealRecord {
        let record = SealRecord(text: text)
        switch record.verdict(expecting: items) {
        case .complete: return record
        case .failed(let why): throw UTMError("sealing did not complete; the guest reports: \(why). Nothing was packaged")
        case .incomplete(let why): throw UTMError("sealing did not complete (\(why)); the machine stopped before the seal finished. Nothing was packaged")
        }
    }

    /// The first login with the throwaway password, only to install the build key. ssh asks this executable for it.
    func installBuildKey(ssh: GuestSSH, passwordFile: URL, executable: String) throws {
        var env = ProcessInfo.processInfo.environment
        env["SSH_ASKPASS"] = executable; env["SSH_ASKPASS_REQUIRE"] = "force"; env[Askpass.variable] = passwordFile.path
        let publicKey = try Data(contentsOf: ssh.key.appendingPathExtension("pub"))
        var last = ProcessResult(status: 1)
        for _ in 0..<30 {
            last = runner.run("/usr/bin/ssh", ["-o", GuestSSH.knownHostsOption(ssh.knownHosts), "-o", "StrictHostKeyChecking=accept-new", "-o", "PubkeyAuthentication=no",
                                               "-o", "ConnectTimeout=10", "-o", "LogLevel=ERROR", "-o", "PreferredAuthentications=password,keyboard-interactive",
                                               ssh.destination, "umask 077; mkdir -p .ssh; cat > .ssh/authorized_keys"],
                              input: publicKey, timeout: 60, environment: env, directory: nil)
            if last.ok { return }
            sleep(5)
        }
        throw UTMError("provisioning failed: the build machine did not accept the provisioned account's password over SSH: \(last.err)")
    }
}
