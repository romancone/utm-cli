import Foundation

public struct CheckResult: Equatable {
    public let passed: Bool
    public let subject, what, expected, observed: String
    public var line: String { "\(passed ? "PASS" : "FAIL")\t\(subject)\t\(what)\t\(expected)\t\(observed)" }
}

/// Verifies a sealed macOS base the way an owner uses it: disposable copies, one at a time, each started, checked,
/// restarted and removed. It stops and removes only the copies it created itself.
public final class Verifier {
    let runner: CommandRunner
    let vm: VMController
    let copies: CopyManager
    let progress: StepLog
    public private(set) var results: [CheckResult] = []
    public var keepFailed = false
    public var sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }

    public init(runner: CommandRunner, vm: VMController, copies: CopyManager, progress: StepLog) {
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

    struct Previous { let key: URL, hostKey: String, instance: String, credential: String, uuid: String, mac: [String], marker: String, machineIdentifier: String, platformUUID: String, serial: String }

    public func verify(base: URL, profiles: [Profile] = Profile.allCases, report: URL) throws -> Bool {
        let manifest = try BaseManifest.load(forBundle: base)
        try Files.makeDirectory(report, mode: 0o755)
        let baseConfig = try BundleConfig(bundle: base)
        progress.step("base \(base.path)")
        check("base", "bundle digest equals the manifest, before the copies", expected: manifest.bundle.tree_sha256, observed: try Digest.tree(base).digest)
        check("base", "no file of the base is writable", expected: "0", observed: String(try Verifier.writableEntries(base)))
        guard !profiles.isEmpty else { throw UTMError("name at least one profile to verify", code: 2) }

        var previous: Previous?
        var stops: [String] = []
        var created: Set<String> = []      // UTM identifiers of the copies this run made: the only ones it answers for
        // The results and the shutdown record are written however the run ends, so a run that stops on an error
        // still leaves the checks it completed.
        func writeReports() throws {
            try Files.write(results.map(\.line).joined(separator: "\n") + "\n", to: report.appendingPathComponent("results.tsv"), mode: 0o644)
            try Files.write(stops.joined(separator: "\n") + "\n", to: report.appendingPathComponent("shutdowns.txt"), mode: 0o644)
        }
        func run() throws {
            for (n, profile) in profiles.enumerated() {
                let name = "verify-\(n + 1)-\(profile.rawValue)-\(UUID().uuidString.prefix(6).lowercased())"
                let failuresBefore = failures
                progress.step("copy \(n + 1) (\(profile.rawValue)): \(name)")
                var options = CopyManager.CreateOptions(); options.skipBaseCheck = true
                // Until create has returned, nothing with this name is this run's to clean up.
                let record: CopyRecord
                do { record = try copies.create(base: base, name: name, profile: profile, options: options) }
                catch { check(name, "the copy could be created", expected: "yes", observed: "no: \(error)"); throw error }
                created.insert(record.id)
                var owned = true
                func finish(error: Bool) {
                    guard owned else { return }
                    owned = false
                    if keepFailed && (error || failures != failuresBefore) { progress.note("left in UTM for inspection: \(name)"); return }
                    if let how = try? copies.stop(name), how != .alreadyStopped { stops.append("\(name): \(how.description)") }
                    try? copies.remove(name)
                }
                do {
                    previous = try exercise(record, profile: profile, manifest: manifest, baseConfig: baseConfig, previous: previous, report: report, stops: &stops)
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
        // The key kept to try against the next copy goes with the run, however it ends.
        defer { try? FileManager.default.removeItem(at: report.appendingPathComponent("previous-key")) }
        do { try run() } catch { try? writeReports(); throw error }
        try writeReports()
        progress.step("\(failures == 0 ? "PASS" : "FAIL"): \(results.count) checks, \(failures) failed, \(progress.seconds) s; results in \(report.appendingPathComponent("results.tsv").path)")
        return failures == 0
    }

    static func writableEntries(_ root: URL) throws -> Int {
        var n = 0
        let fm = FileManager.default
        var all = [root]
        if let e = fm.enumerator(at: root, includingPropertiesForKeys: nil) { for case let u as URL in e { all.append(u) } }
        for u in all where ((try fm.attributesOfItem(atPath: u.path)[.posixPermissions] as? Int) ?? 0) & 0o222 != 0 { n += 1 }
        return n
    }

    func exercise(_ record: CopyRecord, profile: Profile, manifest: BaseManifest, baseConfig: BundleConfig, previous: Previous?, report: URL, stops: inout [String]) throws -> Previous {
        let name = record.name
        let started = try copies.start(name)
        progress.note("       first start to SSH: \(started.seconds) s")
        let ssh = try copies.ssh(try copies.load(name))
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
        func save(_ suffix: String, _ text: String) { try? Files.write(text + "\n", to: report.appendingPathComponent("\(name).\(suffix).txt"), mode: 0o644) }
        func refused(_ extra: [String]) -> String {
            let r = runner.run("/usr/bin/ssh", extra + ["-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR",
                                                       "-o", "ConnectTimeout=5", ssh.destination, "true"], timeout: 30)
            return (r.stdout + r.stderr).contains("Permission denied") ? "denied" : (r.ok ? "allowed" : "error: \(r.err)")
        }
        func console() -> String {
            var user = ""
            for _ in 0..<30 { user = remote("stat -f %Su /dev/console"); if user == CopyManager.login { break }; sleep(2) }
            return user
        }
        func probe() -> (ProbeOutcome, String) { let r = ssh.run("\(ShimBuild.launcher) probe"); return (ProbeOutcome.from(r), r.output) }
        let probeAtBuild = manifest.metal_shim.verification.probe

        // Identity: the copy's own, and none of the base's or the earlier copy's.
        check(name, "UTM identifier differs from the base's", expected: "different", observed: record.id != baseConfig.uuid ? "different" : "same")
        check(name, "hardware address differs from the base's", expected: "different", observed: Set(record.mac).isDisjoint(with: baseConfig.macAddresses) ? "different" : "same")
        check(name, "the guest's adapter has the copy's hardware address", expected: record.mac.first ?? "", observed: remote("ifconfig en0 | awk '/ether/ {print $2}'"))
        check(name, "Apple machine identifier differs from the base's", expected: "different", observed: record.machineIdentifier != record.baseIdentity.machineIdentifier ? "different" : "same")
        func platform(_ run: (String) -> String) -> (uuid: String, serial: String) {
            (run("ioreg -rd1 -c IOPlatformExpertDevice | awk -F'\"' '/IOPlatformUUID/ {print $4}'"), run("ioreg -rd1 -c IOPlatformExpertDevice | awk -F'\"' '/IOPlatformSerialNumber/ {print $4}'"))
        }
        let hardware = platform(remote)
        check(name, "the guest reports a platform UUID", expected: "yes", observed: hardware.uuid.count == 36 ? "yes" : "no: \(hardware.uuid)")
        let instance = remote("sed -n 's/^instance_id=//p' /var/db/utm-base/instance")
        let credential = remote("shasum -a 256 < /var/db/utm-base/credential | cut -d ' ' -f 1")
        check(name, "instance record names this copy", expected: name, observed: remote("sed -n 's/^hostname=//p' /var/db/utm-base/instance"))
        check(name, "profile in the instance record", expected: profile.rawValue, observed: remote("sed -n 's/^profile=//p' /var/db/utm-base/instance"))
        check(name, "host name", expected: name, observed: remote("scutil --get LocalHostName"))
        check(name, "password login refused", expected: "denied", observed: refused(["-o", "PubkeyAuthentication=no"]))
        let admin = profile.administrator ? "yes" : "no"
        check(name, "administrator", expected: admin, observed: remote("id -Gn | tr ' ' '\\n' | grep -qx admin && echo yes || echo no"))
        check(name, "sudo without a password", expected: admin, observed: answered(ssh.run("sudo -n true")))
        check(name, "console session after automatic login", expected: CopyManager.login, observed: console())
        check(name, "pinned mise and uv", expected: "\(manifest.inputs.tools.mise.version) \(manifest.inputs.tools.uv.version)",
              observed: remote("echo $(mise --version 2>/dev/null | cut -d ' ' -f 1) $(uv --version | cut -d ' ' -f 2)"))
        if let p = previous {
            check(name, "UTM identifier differs from the copy before", expected: "different", observed: record.id != p.uuid ? "different" : "same")
            check(name, "hardware address differs from the copy before", expected: "different", observed: Set(record.mac).isDisjoint(with: p.mac) ? "different" : "same")
            check(name, "Apple machine identifier differs from the copy before", expected: "different", observed: record.machineIdentifier != p.machineIdentifier ? "different" : "same")
            check(name, "platform UUID differs from the copy before", expected: "different", observed: differ(hardware.uuid, p.platformUUID))
            check(name, "serial number differs from the copy before", expected: "different", observed: differ(hardware.serial, p.serial))
            check(name, "host key differs from the copy before", expected: "different", observed: differ(started.hostKey, p.hostKey))
            check(name, "instance differs from the copy before", expected: "different", observed: differ(instance, p.instance))
            check(name, "account password differs from the copy before", expected: "different", observed: differ(credential, p.credential))
            check(name, "key of the copy before is refused", expected: "denied", observed: refused(["-i", p.key.path, "-o", "IdentitiesOnly=yes"]))
            // Before this copy writes anything of its own.
            check(name, "the marker of the copy before is not on this disk", expected: "absent", observed: remote("test -e ~/\(p.marker) && echo present || echo absent"))
        }
        let marker = "verify-marker-\(name)"
        check(name, "no marker of any copy on its disk before it writes", expected: "0", observed: remote("ls -A ~ | grep -c '^verify-marker-' || true"))
        check(name, "disk is writable", expected: name, observed: remote("echo \(name) > ~/\(marker) && sync && cat ~/\(marker)"))

        // The shim: what the manifest names, in every profile; the launcher's two refusals.
        check(name, "shim library digest equals the manifest", expected: manifest.metal_shim.files[ShimBuild.library] ?? "",
              observed: remote("shasum -a 256 \(ShimBuild.guestDirectory)/\(ShimBuild.library) | cut -d ' ' -f 1"))
        check(name, "shim files match their SHA256SUMS, signature and notices", expected: "ok",
              observed: remote("cd \(ShimBuild.guestDirectory) && shasum -a 256 -c SHA256SUMS >/dev/null && codesign --verify --strict \(ShimBuild.library) && test -s LICENSE && test -s SOURCE && echo ok"))
        check(name, "no compiler in the copy", expected: "none", observed: remote("xcode-select -p >/dev/null 2>&1 && echo present || echo none"))
        let first = probe(); save("probe", first.1)
        check(name, "capability probe through the launcher, as at the build", expected: probeAtBuild, observed: first.0.label)
        let stock = ssh.run("\(ShimBuild.guestDirectory)/metal-capabilities 1009"); save("probe-stock", stock.output)
        check(name, "without the shim the device does not answer for Apple GPU family 1009", expected: "supports_family=false",
              observed: stock.output.split(separator: "\n").first { $0.hasPrefix("supports_family") }.map(String.init) ?? "")
        // The library stays inactive for a ceiling outside the Apple family range, so this probe fails for real.
        let bad = ssh.run("UTM_METAL_APPLE_FAMILY_MAX=2002 \(ShimBuild.launcher) run /usr/bin/true"); save("failed-probe", bad.output)
        check(name, "failed probe: the launcher refuses to start the program", expected: "failed, with the reason",
              observed: ProbeOutcome.from(bad) == .failed && bad.output.contains("the capability probe failed") ? "failed, with the reason" : ProbeOutcome.from(bad).label)
        if profile.administrator {
            let dir = ShimBuild.guestDirectory
            let gone = ssh.run("sudo -n mv \(dir) \(dir).aside; \(ShimBuild.launcher) run /usr/bin/true; rc=$?; sudo -n mv \(dir).aside \(dir); exit $rc"); save("missing-shim", gone.output)
            check(name, "missing shim: the launcher refuses to start the program", expected: "missing, with the reason",
                  observed: ProbeOutcome.from(gone) == .missing && gone.output.contains("is not installed") ? "missing, with the reason" : ProbeOutcome.from(gone).label)
        }

        // The guest firewall, as the guide states it.
        let address = ssh.host
        check(name, "firewall: installed ruleset equals the manifest", expected: manifest.firewall.ruleset_sha256, observed: remote("shasum -a 256 \(BaseBuilder.guestLib)/guard.pf.conf | cut -d ' ' -f 1"))
        check(name, "firewall: the boot job reports it loaded and SSH opened for this boot", expected: "yes",
              observed: remote("grep \"boot $(sysctl -n kern.bootsessionuuid) rules=\" /var/log/utm-base.log | grep -q 'services=ssh' && echo yes || echo no"))
        // A listener in the guest takes one connection: the Mac tries first, then the guest itself.
        var loopback = ""
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { loopback = ssh.run("nc -l 18080 >/dev/null 2>&1 & sleep 6; nc -z -G 2 127.0.0.1 18080 >/dev/null 2>&1 && echo open || echo closed", timeout: 60).stdout }
        sleep(3)
        check(name, "firewall: a guest port other than SSH is not reachable from the Mac", expected: "closed", observed: Network.portOpen(address, 18080, runner: runner) ? "open" : "closed")
        group.wait()
        check(name, "firewall: that port answers on the guest's loopback", expected: "open", observed: loopback)
        check(name, "firewall: SSH is reachable from the Mac", expected: "open", observed: Network.portOpen(address, 22, runner: runner) ? "open" : "closed")
        check(name, "firewall: name service and public HTTPS work", expected: "200", observed: remote("curl -sS -m 20 -o /dev/null -w '%{http_code}' https://www.apple.com/library/test/success.html"))
        if profile.administrator {
            let rules = remote("sudo -n pfctl -s rules 2>/dev/null")
            save("firewall-rules", rules)
            check(name, "firewall: outbound blocks for private and link-local addresses are loaded", expected: "7", observed: String(rules.split(separator: "\n").filter { $0.hasPrefix("block return out ") }.count))
        }
        if profile == .desktop {
            let status = remote("sudo -n \(BaseBuilder.guestLib)/utm-base-desktop status")
            check(name, "Screen Sharing switched on", expected: "enabled", observed: status.split(separator: " ").first { $0.hasPrefix("screen_sharing=") }.map { String($0.dropFirst(15)) } ?? "")
            if !manifest.manual_actions.isEmpty {
                check(name, "Screen Sharing permission from the build is in the copy", expected: "granted", observed: status.split(separator: " ").first { $0.hasPrefix("permission=") }.map { String($0.dropFirst(11)) } ?? "")
            }
            check(name, "Screen Sharing answers in the guest, not from the Mac", expected: "open closed",
                  observed: "\(remote("nc -z -G 2 127.0.0.1 5900 >/dev/null 2>&1 && echo open || echo closed")) \(Network.portOpen(address, 5900, runner: runner) ? "open" : "closed")")
            let port = try copies.openScreenTunnel(name)
            check(name, "Screen Sharing answers through the SSH forward", expected: "open", observed: Network.portOpen("127.0.0.1", port, runner: runner) ? "open" : "closed")
        }
        if profile.administrator {
            // Failure handling: run with a ruleset that cannot load, the boot job must close SSH (and Screen Sharing).
            _ = ssh.run("sudo -n env UTM_GUARD_CONF=/nonexistent \(BaseBuilder.guestLib)/boot", timeout: 60)
            var closed = "open"
            for _ in 0..<10 { if !Network.portOpen(address, 22, timeout: 2, runner: runner) { closed = "closed"; break }; sleep(1) }
            check(name, "firewall cannot be loaded: SSH is closed", expected: "closed", observed: closed)
        }

        // Restart: what the copy keeps, and how it stopped.
        progress.step("\(name): restart")
        let how = try copies.stop(name)
        // On developer and desktop copies SSH was just closed by the firewall failure test, so this stop cannot use it.
        stops.append("\(name): \(how.description)\(profile.administrator ? " (SSH had been closed by the firewall failure test)" : "")")
        progress.note("       stop: \(how.description)")
        let again = try copies.start(name)
        progress.note("       restart to SSH: \(again.seconds) s")
        let ssh2 = try copies.ssh(try copies.load(name))
        func remote2(_ command: String) -> String { ssh2.run(command).stdout }
        check(name, "after restart: console session after automatic login", expected: CopyManager.login, observed: { var u = ""; for _ in 0..<30 { u = remote2("stat -f %Su /dev/console"); if u == CopyManager.login { break }; sleep(2) }; return u }())
        if profile.administrator {
            check(name, "after restart: SSH is open again and the firewall failure is in the guest's log", expected: "1", observed: remote2("grep -c 'the guest firewall could not be loaded' /var/log/utm-base.log"))
        }
        check(name, "after restart: same host key", expected: started.hostKey, observed: again.hostKey)
        check(name, "after restart: same platform UUID", expected: hardware.uuid, observed: platform(remote2).uuid)
        check(name, "after restart: same serial number", expected: hardware.serial, observed: platform(remote2).serial)
        check(name, "after restart: same instance", expected: instance, observed: remote2("sed -n 's/^instance_id=//p' /var/db/utm-base/instance"))
        check(name, "after restart: the marker is still on its disk", expected: name, observed: remote2("cat ~/\(marker)"))
        let second = ssh2.run("\(ShimBuild.launcher) probe"); save("probe-restart", second.output)
        check(name, "after restart: capability probe through the launcher, as at the build", expected: probeAtBuild, observed: ProbeOutcome.from(second).label)

        // The copy's key stays in the report folder only to try it against the next copy.
        let keptKey = report.appendingPathComponent("previous-key")
        try? FileManager.default.removeItem(at: keptKey)
        try FileManager.default.copyItem(at: copies.keyFile(name), to: keptKey)
        return Previous(key: keptKey, hostKey: started.hostKey, instance: instance, credential: credential, uuid: record.id, mac: record.mac, marker: marker, machineIdentifier: record.machineIdentifier, platformUUID: hardware.uuid, serial: hardware.serial)
    }
}
