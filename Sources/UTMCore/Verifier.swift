import Foundation

public struct CheckResult: Equatable {
    public let passed: Bool
    public let subject, what, expected, observed: String
    public var line: String { "\(passed ? "PASS" : "FAIL")\t\(subject)\t\(what)\t\(expected)\t\(observed)" }
}

/// Verifies a sealed macOS base the way an owner uses it: disposable copies, one at a time, each started, checked,
/// restarted and removed, the last of them a replacement under a name used before. It stops and removes only the copies it created itself.
public final class Verifier {
    let runner: CommandRunner
    let vm: VMAdapter
    let copies: CopyManager
    let progress: StepLog
    public private(set) var results: [CheckResult] = []
    public var keepFailed = false
    public var sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }

    public init(runner: CommandRunner, vm: VMAdapter, copies: CopyManager, progress: StepLog) {
        self.runner = runner; self.vm = vm; self.copies = copies; self.progress = progress
        copies.log = { [progress] in progress.note("       \($0)") }
    }

    /// One line of the result. An empty expectation never passes.
    @discardableResult
    func check(_ subject: String, _ what: String, expected: String, observed: String) -> Bool {
        let ok = !expected.isEmpty && expected == observed
        results.append(CheckResult(passed: ok, subject: subject, what: what, expected: expected, observed: observed))
        progress.note("  \(ok ? "PASS" : "FAIL")  \(subject): \(what)\(observed.isEmpty ? "" : " (\(observed))")")
        return ok
    }
    public var failures: Int { results.filter { !$0.passed }.count }

    /// What an earlier copy of this run was, kept to show that a later one shares none of it.
    struct Earlier { let name: String, key: URL, hostKey: String, instance: String, credential: String, uuid: String, mac: [String], marker: String, machineIdentifier: String, platformUUID: String, serial: String }

    /// Three copies, one at a time: two for isolation, and then a replacement: a new copy under the name of the
    /// first, after that one was removed. Each must share nothing with any before it. On the second, Screen
    /// Sharing is switched on over SSH, kept across the restart and switched off again.
    public func verify(base: URL, report: URL) throws -> Bool {
        let manifest = try BaseManifest.load(forBundle: base)
        try Files.makeDirectory(report, mode: 0o755)
        let baseConfig = try BundleConfig(bundle: base)
        progress.step("base \(base.path)")
        var earlier: [Earlier] = []
        var stops: [String] = []
        var created: Set<String> = []      // UTM identifiers of the copies this run made: the only ones it answers for
        var retained: Set<String> = []     // names of copies left in UTM for inspection
        // The results and the shutdown record are written however the run ends, so a run that stops on an error
        // still leaves the checks it completed.
        func writeReports() throws {
            try Files.write(results.map(\.line).joined(separator: "\n") + "\n", to: report.appendingPathComponent("results.tsv"), mode: 0o644)
            try Files.write(stops.joined(separator: "\n") + "\n", to: report.appendingPathComponent("shutdowns.txt"), mode: 0o644)
        }
        // The copies are made without comparing the base again, so the comparison here is the one that counts:
        // a base that is not what its manifest describes is never cloned or booted.
        let intact = check("base", "bundle digest equals the manifest, before the copies", expected: manifest.bundle.tree_sha256, observed: try Digest.tree(base).digest)
        let sealed = check("base", "no file of the base is writable", expected: "0", observed: String(try Verifier.writableEntries(base)))
        guard intact && sealed else {
            try writeReports()
            progress.step("FAIL: the base is not what its manifest describes; no copy was created. \(results.count) checks, \(failures) failed; results in \(report.appendingPathComponent("results.tsv").path)")
            return false
        }
        // A base whose own build did not pass the probe is not qualified for GPU work, whatever its copies answer.
        check("base", "GPU qualification: the capability probe passed at the build", expected: "passed", observed: manifest.metal_shim.verification.probe == "passed" ? "passed" : "unqualified: the manifest records \(manifest.metal_shim.verification.probe)")
        let run = UUID().uuidString.prefix(6).lowercased()
        let first = "verify-\(run)-a", second = "verify-\(run)-b"
        let plan: [(name: String, screenSharing: Bool, what: String)] = [
            (first, false, "copy 1"), (second, true, "copy 2, with Screen Sharing switched on demand"), (first, false, "copy 3, the replacement of copy 1 under its name"),
        ]
        func runCopies() throws {
            for step in plan {
                let name = step.name
                let failuresBefore = failures
                progress.step("\(step.what): \(name)")
                // A copy kept for inspection keeps its name and its machine: nothing is created over it.
                if retained.contains(name) {
                    check(name, "\(step.what) was exercised", expected: "yes", observed: "no: the failed copy of this name was kept for inspection (--keep-failed)")
                    continue
                }
                var options = CopyManager.CreateOptions(); options.skipBaseCheck = true
                // Until create has returned, nothing with this name is this run's to clean up.
                let record: CopyRecord
                do { record = try copies.create(base: base, name: name, options: options) }
                catch { check(name, "the copy could be created", expected: "yes", observed: "no: \(error)"); throw error }
                created.insert(record.id)
                var owned = true
                func finish(error: Bool) {
                    guard owned else { return }
                    owned = false
                    if keepFailed && (error || failures != failuresBefore) { progress.note("left in UTM for inspection: \(name)"); retained.insert(name); return }
                    if let how = try? copies.stop(name, allowForce: true), how != .alreadyStopped { stops.append("\(name): \(how.description)") }
                    try? copies.remove(name)
                }
                do {
                    earlier.append(try exercise(record, subject: "\(name) (\(step.what))", screenSharing: step.screenSharing, manifest: manifest, baseConfig: baseConfig, earlier: earlier, report: report, stops: &stops))
                } catch {
                    check(name, "the copy could be exercised to the end", expected: "yes", observed: "no: \(error)")
                    finish(error: true)
                    throw error
                }
                finish(error: false)
            }

            progress.step("base, after the copies")
            check("base", "bundle digest equals the manifest, after the copies", expected: manifest.bundle.tree_sha256, observed: try Digest.tree(base).digest)
            if !keepFailed || failures == 0 {
                check("base", "no machine of this run is left in UTM", expected: "0", observed: String(Set(try vm.list().map(\.id)).intersection(created).count))
            }
        }
        // The keys kept to try against later copies go with the run, however it ends.
        defer { for e in earlier { try? FileManager.default.removeItem(at: e.key) } }
        do { try runCopies() } catch { try? writeReports(); throw error }
        try writeReports()
        progress.step("\(failures == 0 ? "PASS" : "FAIL"): \(results.count) checks, \(failures) failed, \(progress.seconds) s; results in \(report.appendingPathComponent("results.tsv").path)")
        return failures == 0
    }

    /// What a probe in a copy says about GPU work. It passes only when the probe passed now and at the build.
    /// A probe that failed at the build and fails again is not "as at the build": it is an unqualified base.
    /// Guest commands for the owner's administrator rights. The second one runs `id -u` through sudo with the
    /// password read in the guest from the copy's credential file, forgetting sudo's ticket before and after, so
    /// that no later check passes on a remembered authentication. It prints 0 and nothing of the password.
    static let inAdminGroup = "id -Gn | tr ' ' '\\n' | grep -qx admin && echo yes || echo no"
    static let sudoWithCredential = "sudo -k; sudo -S -p '' id -u < /var/db/utm-base/credential 2>/dev/null; sudo -k"

    static func gpu(atBuild: String, now: ProbeOutcome) -> String {
        guard atBuild == "passed" else { return "unqualified: the base's own build recorded \(atBuild)" }
        return now == .passed ? "passed" : "not passed: \(now.label)"
    }

    static func writableEntries(_ root: URL) throws -> Int {
        var n = 0
        let fm = FileManager.default
        var all = [root]
        if let e = fm.enumerator(at: root, includingPropertiesForKeys: nil) { for case let u as URL in e { all.append(u) } }
        for u in all where ((try fm.attributesOfItem(atPath: u.path)[.posixPermissions] as? Int) ?? 0) & 0o222 != 0 { n += 1 }
        return n
    }

    func exercise(_ record: CopyRecord, subject name: String, screenSharing: Bool, manifest: BaseManifest, baseConfig: BundleConfig, earlier: [Earlier], report: URL, stops: inout [String]) throws -> Earlier {
        let copy = record.name
        let file = "\(copy)-\(earlier.count + 1)"
        // The start itself refuses a copy whose registered machine does not have the identity in its record.
        let started = try copies.start(copy)
        progress.note("       first start to SSH: \(started.seconds) s")
        let ssh = try copies.ssh(try copies.load(copy))
        func remote(_ command: String) -> String { ssh.run(command).stdout }
        /// Two values read from guests differ only when both were read: an answer that never came is not a difference.
        func differ(_ a: String, _ b: String) -> String { a.isEmpty || b.isEmpty ? "not read" : (a != b ? "different" : "same") }
        /// yes or no as the guest's program answered; a connection that failed is neither.
        func answered(_ r: RemoteOutcome) -> String {
            switch r {
            case .exited(0, _, _): return "yes"
            case .exited: return "no"
            case .transport(let why): return "error: \(why)"
            }
        }
        func save(_ suffix: String, _ text: String) { try? Files.write(text + "\n", to: report.appendingPathComponent("\(file).\(suffix).txt"), mode: 0o644) }
        func refused(_ extra: [String]) -> String {
            let r = runner.run("/usr/bin/ssh", extra + ["-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR",
                                                       "-o", "ConnectTimeout=5", ssh.destination, "true"], timeout: 30)
            return (r.stdout + r.stderr).contains("Permission denied") ? "denied" : (r.ok ? "allowed" : "error: \(r.err)")
        }
        func console(_ run: (String) -> String) -> String {
            var user = ""
            for _ in 0..<30 { user = run("stat -f %Su /dev/console"); if user == CopyManager.login { break }; sleep(2) }
            return user
        }
        func probe() -> (ProbeOutcome, String) { let r = ssh.run("\(ShimBuild.launcher) probe"); return (ProbeOutcome.from(r), r.output) }
        let probeAtBuild = manifest.metal_shim.verification.probe

        // Identity: the copy's own, and none of the base's.
        check(name, "UTM identifier differs from the base's", expected: "different", observed: record.id != baseConfig.uuid ? "different" : "same")
        check(name, "hardware address differs from the base's", expected: "different", observed: Set(record.mac).isDisjoint(with: baseConfig.macAddresses) ? "different" : "same")
        check(name, "the guest's adapter has the copy's hardware address", expected: record.mac.first ?? "", observed: remote("ifconfig en0 | awk '/ether/ {print $2}'"))
        check(name, "Apple machine identifier differs from the base's", expected: "different", observed: record.machineIdentifier != record.baseIdentity.machineIdentifier ? "different" : "same")
        // What UTM registered, read from its own bundle: the identity the copy boots with is the one in its record.
        let registered = (try? HardwareIdentity(config: try BundleConfig(bundle: try vm.registeredBundle(record.id))))
        check(name, "the machine UTM registered has the identity in the copy's record", expected: "same", observed: registered.map { $0.same(as: record.identity) ? "same" : "different" } ?? "not read")
        func platform(_ run: (String) -> String) -> (uuid: String, serial: String) {
            (run("ioreg -rd1 -c IOPlatformExpertDevice | awk -F'\"' '/IOPlatformUUID/ {print $4}'"), run("ioreg -rd1 -c IOPlatformExpertDevice | awk -F'\"' '/IOPlatformSerialNumber/ {print $4}'"))
        }
        let hardware = platform(remote)
        check(name, "the guest reports a platform UUID", expected: "yes", observed: hardware.uuid.count == 36 ? "yes" : "no: \(hardware.uuid)")
        let instance = remote("sed -n 's/^instance_id=//p' /var/db/utm-base/instance")
        let credential = remote("shasum -a 256 < /var/db/utm-base/credential | cut -d ' ' -f 1")
        check(name, "the guest was set up from this copy's seed", expected: record.instanceID, observed: instance)
        check(name, "instance record names this copy", expected: copy, observed: remote("sed -n 's/^hostname=//p' /var/db/utm-base/instance"))
        check(name, "host name", expected: copy, observed: remote("scutil --get LocalHostName"))
        check(name, "password login refused", expected: "denied", observed: refused(["-o", "PubkeyAuthentication=no"]))
        // The owner is an administrator from the first boot, with the copy's own password. The password stays in
        // the guest: sudo reads it from the copy's credential file, and nothing of it reaches this program's output.
        check(name, "administrator: the account is in the admin group from the first boot", expected: "yes", observed: remote(Verifier.inAdminGroup))
        check(name, "administrator: sudo without a password is refused", expected: "no no", observed: [answered(ssh.run("sudo -n true")), answered(ssh.run("sudo -n /bin/sh -c true"))].joined(separator: " "))
        check(name, "administrator: sudo with the copy's password runs as root", expected: "0", observed: remote(Verifier.sudoWithCredential))
        // The one rule without a password: the Screen Sharing helper with enable, disable or status. sudo -l asks without running anything.
        check(name, "sudo rule: the account may switch Screen Sharing without a password", expected: "yes yes yes",
              observed: ["enable", "disable", "status"].map { answered(ssh.run("sudo -n -l \(CopyManager.screenHelper) \($0) >/dev/null 2>&1")) }.joined(separator: " "))
        check(name, "native desktop: console session after automatic login", expected: CopyManager.login, observed: console(remote))
        check(name, "native desktop: the session is not locked", expected: "unlocked",
              observed: remote("ioreg -n Root -d1 -a | plutil -extract IOConsoleUsers.0.CGSSessionScreenIsLocked raw -o - - 2>/dev/null | grep -qx true && echo locked || echo unlocked"))
        check(name, "pinned mise and uv", expected: "\(manifest.config.tools.mise.version) \(manifest.config.tools.uv.version)",
              observed: remote("echo $(mise --version 2>/dev/null | cut -d ' ' -f 1) $(uv --version | cut -d ' ' -f 2)"))
        // The shared workspace as a sealed base hands it to a copy: installed, off, and with nothing of a session.
        if let workspace = manifest.workspace {
            let status = CopyManager.fields(remote("\(CopyManager.workspaceHelper) status"))
            check(name, "workspace: installed at the base's version and off", expected: "cli inactive \(workspace.jupyterlab)", observed: "\(status["mode"] ?? "?") \(status["service"] ?? "?") \(status["jupyterlab"] ?? "?")")
            check(name, "workspace: its LaunchAgent is disabled before anyone enabled it", expected: "disabled",
                  observed: remote("launchctl print-disabled gui/$(id -u) | grep -q '\"org.utm.base.workspace\" => disabled' && echo disabled || echo enabled"))
            check(name, "workspace: no token, session, notebook or log of an earlier session", expected: "0",
                  observed: remote("ls -d ~/.config/utm-workspace ~/Library/Jupyter ~/.jupyter ~/.ipython ~/workspace ~/Library/Logs/utm-workspace.log 2>/dev/null | wc -l | tr -d ' '"))
            check(name, "workspace: nothing listens on its port", expected: "closed", observed: remote("nc -z -G 2 127.0.0.1 \(CopyManager.workspaceGuestPort) >/dev/null 2>&1 && echo open || echo closed"))
        }
        // Nothing shared with any earlier copy of this run, the removed one it replaces included.
        for p in earlier {
            let than = p.name == copy ? "the removed copy it replaces" : "copy \(p.name)"
            check(name, "UTM identifier differs from \(than)", expected: "different", observed: record.id != p.uuid ? "different" : "same")
            check(name, "hardware address differs from \(than)", expected: "different", observed: Set(record.mac).isDisjoint(with: p.mac) ? "different" : "same")
            check(name, "Apple machine identifier differs from \(than)", expected: "different", observed: record.machineIdentifier != p.machineIdentifier ? "different" : "same")
            check(name, "platform UUID differs from \(than)", expected: "different", observed: differ(hardware.uuid, p.platformUUID))
            check(name, "serial number differs from \(than)", expected: "different", observed: differ(hardware.serial, p.serial))
            check(name, "host key differs from \(than)", expected: "different", observed: differ(started.hostKey, p.hostKey))
            check(name, "instance differs from \(than)", expected: "different", observed: differ(instance, p.instance))
            check(name, "account password differs from \(than)", expected: "different", observed: differ(credential, p.credential))
            check(name, "key of \(than) is refused", expected: "denied", observed: refused(["-i", p.key.path, "-o", "IdentitiesOnly=yes"]))
            // Before this copy writes anything of its own.
            check(name, "the marker of \(than) is not on this disk", expected: "absent", observed: remote("test -e ~/\(p.marker) && echo present || echo absent"))
        }
        let marker = "verify-marker-\(file)"
        check(name, "no marker of any copy on its disk before it writes", expected: "0", observed: remote("ls -A ~ | grep -c '^verify-marker-' || true"))
        check(name, "disk is writable", expected: file, observed: remote("echo \(file) > ~/\(marker) && sync && cat ~/\(marker)"))

        // The shim, in every copy: what the manifest names, and the launcher's refusal when the probe fails.
        check(name, "shim library digest equals the manifest", expected: manifest.metal_shim.files[ShimBuild.library] ?? "",
              observed: remote("shasum -a 256 \(ShimBuild.guestDirectory)/\(ShimBuild.library) | cut -d ' ' -f 1"))
        check(name, "shim files match their SHA256SUMS, signature and notices", expected: "ok",
              observed: remote("cd \(ShimBuild.guestDirectory) && shasum -a 256 -c SHA256SUMS >/dev/null && codesign --verify --strict \(ShimBuild.library) && test -s LICENSE && test -s SOURCE && echo ok"))
        check(name, "no compiler in the copy", expected: "none", observed: remote("xcode-select -p >/dev/null 2>&1 && echo present || echo none"))
        let first = probe(); save("probe", first.1)
        check(name, "GPU: the capability probe through the launcher passes, as it did at the build", expected: "passed", observed: Verifier.gpu(atBuild: probeAtBuild, now: first.0))
        let stock = ssh.run("\(ShimBuild.guestDirectory)/metal-capabilities 1009"); save("probe-stock", stock.output)
        check(name, "without the shim the device does not answer for Apple GPU family 1009", expected: "supports_family=false",
              observed: stock.output.split(separator: "\n").first { $0.hasPrefix("supports_family") }.map(String.init) ?? "")
        // The library stays inactive for a ceiling outside the Apple family range, so this probe fails for real.
        let bad = ssh.run("UTM_METAL_APPLE_FAMILY_MAX=2002 \(ShimBuild.launcher) run /usr/bin/true"); save("failed-probe", bad.output)
        check(name, "failed probe: the launcher refuses to start the program", expected: "failed, with the reason",
              observed: ProbeOutcome.from(bad) == .failed && bad.output.contains("the capability probe failed") ? "failed, with the reason" : ProbeOutcome.from(bad).label)

        // The guest firewall, as the guide states it.
        let address = ssh.host
        check(name, "firewall: installed ruleset equals the manifest", expected: manifest.firewall.ruleset_sha256, observed: remote("shasum -a 256 \(BaseBuilder.guestLib)/guard.pf.conf | cut -d ' ' -f 1"))
        check(name, "firewall: the boot job reports it loaded and SSH opened for this boot", expected: "yes",
              observed: remote("grep \"boot $(sysctl -n kern.bootsessionuuid) rules=\" /var/log/utm-base.log | grep -q 'services=ssh' && echo yes || echo no"))
        // A listener in the guest takes one connection. It is seen listening first, without connecting to it; then
        // the Mac tries, then the guest itself, which ends it.
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { _ = ssh.run("nc -l 18080 >/dev/null 2>&1", timeout: 90) }
        var listener = "not listening"
        for _ in 0..<30 where listener != "listening" {
            listener = remote("netstat -an -p tcp | grep -q '[.]18080 .*LISTEN' && echo listening || echo 'not listening'")
            if listener != "listening" { sleep(1) }
        }
        check(name, "firewall: a listener is up in the guest on a port other than SSH", expected: "listening", observed: listener)
        check(name, "firewall: that port is not reachable from the Mac", expected: "closed", observed: Network.portOpen(address, 18080, runner: runner) ? "open" : "closed")
        check(name, "firewall: that port answers on the guest's loopback", expected: "open", observed: remote("nc -z -G 2 127.0.0.1 18080 >/dev/null 2>&1 && echo open || echo closed"))
        group.wait()
        check(name, "firewall: SSH is reachable from the Mac", expected: "open", observed: Network.portOpen(address, 22, runner: runner) ? "open" : "closed")
        check(name, "firewall: name service and public HTTPS work", expected: "200", observed: remote("curl -sS -m 20 -o /dev/null -w '%{http_code}' https://www.apple.com/library/test/success.html"))
        // Screen Sharing: off in a new copy; an instance setting switched over SSH, reached through the forward only.
        /// In the guest, and from the Mac at the address the guest has now: it can change across a restart.
        func listening(_ run: (String) -> String, at address: String) -> String {
            "\(run("nc -z -G 2 127.0.0.1 5900 >/dev/null 2>&1 && echo open || echo closed")) \(Network.portOpen(address, 5900, runner: runner) ? "open" : "closed")"
        }
        var forwardPort = 0
        func greeting() throws -> String {
            forwardPort = try copies.openScreenTunnel(copy)
            return copies.screenGreeting(port: forwardPort)
        }
        check(name, "Screen Sharing is off in a new copy: nothing answers in the guest or from the Mac", expected: "closed closed", observed: listening(remote, at: address))
        if screenSharing {
            let on = (try? copies.setScreenSharing(copy, on: true))?.line ?? "failed"
            save("screen-sharing-on", on)
            check(name, "Screen Sharing switched on over SSH", expected: "screen_sharing=enabled service=loaded", observed: on.split(separator: " ").prefix(2).joined(separator: " "))
            // A base whose build did the Screen Sharing step, by a person or with the owner's authorization, hands the permission to its copies.
            if manifest.guest.screen_sharing.hasPrefix("permission granted") {
                check(name, "Screen Sharing permission from the build is in the copy", expected: "permission=granted", observed: on.split(separator: " ").first { $0.hasPrefix("permission=") }.map(String.init) ?? "")
            }
            check(name, "Screen Sharing answers in the guest, not from the Mac", expected: "open closed", observed: listening(remote, at: address))
            check(name, "Screen Sharing answers through the SSH forward with its protocol greeting", expected: "RFB", observed: (try? greeting()) ?? "no forward")
        }

        // Restart: what the copy keeps, and how it stopped.
        progress.step("\(copy): restart")
        let how = try copies.stop(copy, allowForce: true)
        stops.append("\(copy): \(how.description)")
        progress.note("       stop: \(how.description)")
        let again = try copies.start(copy)
        progress.note("       restart to SSH: \(again.seconds) s")
        let ssh2 = try copies.ssh(try copies.load(copy))
        func remote2(_ command: String) -> String { ssh2.run(command).stdout }
        check(name, "after restart: console session after automatic login", expected: CopyManager.login, observed: console(remote2))
        check(name, "after restart: same host key", expected: started.hostKey, observed: again.hostKey)
        check(name, "after restart: same platform UUID", expected: hardware.uuid, observed: platform(remote2).uuid)
        check(name, "after restart: same serial number", expected: hardware.serial, observed: platform(remote2).serial)
        check(name, "after restart: administrator: still in the admin group, and sudo with the copy's password runs as root", expected: "yes 0",
              observed: "\(remote2(Verifier.inAdminGroup)) \(remote2(Verifier.sudoWithCredential))")
        check(name, "after restart: same instance", expected: instance, observed: remote2("sed -n 's/^instance_id=//p' /var/db/utm-base/instance"))
        check(name, "after restart: the marker is still on its disk", expected: file, observed: remote2("cat ~/\(marker)"))
        if screenSharing {
            // The setting is the copy's: it holds across the restart, behind the firewall, and goes when switched off.
            check(name, "after restart: Screen Sharing is still on, in the guest and not from the Mac at its present address", expected: "open closed", observed: listening(remote2, at: ssh2.host))
            check(name, "after restart: Screen Sharing answers through the SSH forward", expected: "RFB", observed: (try? greeting()) ?? "no forward")
            let port = forwardPort
            check(name, "the forward's port on the Mac listens while Screen Sharing is on", expected: "open", observed: port > 0 && Network.portOpen("127.0.0.1", port, runner: runner) ? "open" : "closed")
            let off = try? copies.setScreenSharing(copy, on: false)
            check(name, "Screen Sharing switched off over SSH", expected: "screen_sharing=disabled service=not-loaded", observed: (off?.line ?? "failed").split(separator: " ").prefix(2).joined(separator: " "))
            check(name, "Screen Sharing is off again: nothing answers in the guest or from the Mac", expected: "closed closed", observed: listening(remote2, at: ssh2.host))
            // The forward is closed when its process was seen to end and its port no longer listens; a record
            // that is merely empty proves neither.
            check(name, "the forward's process ended with it", expected: "ended", observed: off?.forward == .closed(port: port) ? "ended" : (off?.forward.description ?? "not switched off"))
            check(name, "the forward's port on the Mac no longer listens", expected: "closed", observed: port > 0 && !Network.portOpen("127.0.0.1", port, runner: runner) ? "closed" : "open")
        }
        let second = ssh2.run("\(ShimBuild.launcher) probe"); save("probe-restart", second.output)
        check(name, "after restart: GPU: the capability probe through the launcher passes, as it did at the build", expected: "passed", observed: Verifier.gpu(atBuild: probeAtBuild, now: ProbeOutcome.from(second)))

        // The copy's key stays in the report folder only to try it against the later copies.
        let keptKey = report.appendingPathComponent("key-\(file)")
        try? FileManager.default.removeItem(at: keptKey)
        try FileManager.default.copyItem(at: copies.keyFile(copy), to: keptKey)
        return Earlier(name: copy, key: keptKey, hostKey: started.hostKey, instance: instance, credential: credential, uuid: record.id, mac: record.mac, marker: marker,
                       machineIdentifier: record.machineIdentifier, platformUUID: hardware.uuid, serial: hardware.serial)
    }
}
