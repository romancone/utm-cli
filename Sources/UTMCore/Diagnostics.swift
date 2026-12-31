import Foundation

/// One observation about an instance. A check that could not be made is `untested`, never `failed`: only a check
/// that was made and came out wrong fails.
public struct ReadinessCheck: Codable, Equatable {
    public enum Outcome: String, Codable { case passed, failed, untested }
    public let check: String        // boot, connectivity, ssh, storage, service, acceleration, benchmark
    public let outcome: Outcome
    public let detail: String
    public let values: [String: String]
    public init(_ check: String, _ outcome: Outcome, _ detail: String, values: [String: String] = [:]) { self.check = check; self.outcome = outcome; self.detail = detail; self.values = values }
}

/// The checks of one instance, each on its own. Which of them make the instance ready is the caller's decision.
public struct Diagnostics: Codable, Equatable {
    public static let checks = ["boot", "connectivity", "ssh", "storage", "service", "acceleration", "benchmark"]
    public let name: String
    public let guest: GuestKind
    public let taken: String
    public let results: [ReadinessCheck]
    public func result(_ check: String) -> ReadinessCheck? { results.first { $0.check == check } }
}

public extension CopyManager {
    /// Looks at one instance: power as the adapter reports it, then the guest's SSH port, a session with the
    /// instance's key, its storage, its application, the GPU path and the last benchmark. A check that depends on
    /// one that did not pass is reported as untested. `serviceURL` is an address inside the guest that answers
    /// when the application is ready; without it the service check says only whether the application runs.
    func diagnose(_ name: String, serviceURL: String? = nil) throws -> Diagnostics {
        let r = try load(name)
        var out: [ReadinessCheck] = []
        func skip(_ checks: ArraySlice<String>, _ why: String) { for c in checks { out.append(ReadinessCheck(c, .untested, why)) } }
        func done() -> Diagnostics {
            out.append(benchmarkCheck(r))
            return Diagnostics(name: name, guest: r.kind, taken: Stamp.iso(), results: out)
        }
        let rest = Diagnostics.checks.dropLast()

        let power = try vm.list().first { $0.id == r.id }?.status ?? "absent"
        guard r.state == .ready, power == "started" else {
            out.append(ReadinessCheck("boot", .failed, r.state == .ready ? "the machine is \(power)" : "the creation was interrupted", values: ["power": power]))
            skip(rest.dropFirst(), "the instance is not running"); return done()
        }
        out.append(ReadinessCheck("boot", .passed, "the machine is started", values: ["power": power]))

        let host: String?, port: Int
        if r.kind.isLinux { host = "127.0.0.1"; port = r.sshPort ?? 0 } else { host = vm.ipv4(r.id); port = 22 }
        guard let host, Network.portOpen(host, port, timeout: 3, runner: runner) else {
            out.append(ReadinessCheck("connectivity", .failed, host == nil ? "the adapter reports no address for the guest" : "nothing answers on \(host!):\(port)"))
            skip(rest.dropFirst(2), "the guest is not reachable"); return done()
        }
        out.append(ReadinessCheck("connectivity", .passed, "the guest's SSH port answers", values: ["address": host, "port": String(port)]))

        let session = GuestSSH(user: r.account, host: host, port: port, key: keyFile(name), knownHosts: knownHosts(name), runner: runner)
        guard session.reachable() else {
            out.append(ReadinessCheck("ssh", .failed, "the guest does not accept the instance's key"))
            skip(rest.dropFirst(3), "no SSH session"); return done()
        }
        out.append(ReadinessCheck("ssh", .passed, "the guest accepts the instance's key", values: ["host_key": session.hostKeyFingerprint() ?? ""]))

        // Storage: the owner can write to the instance's own disk, and how much of it is free.
        let volume = r.kind.isLinux ? "/" : "/System/Volumes/Data"
        // A file of the probe's own, so nothing that is already there is written over or removed.
        let storage = session.run("t=$(mktemp \"$HOME/.utm-cli-write-test.XXXXXX\") && date > \"$t\" && rm \"$t\" && df -Pk \(volume) | tail -1", timeout: 30)
        let fields = storage.stdout.split(separator: "\n").last?.split(separator: " ").map(String.init) ?? []
        if let lost = CopyManager.notAsked("storage", storage) { out.append(lost) }
        else if storage.succeeded, fields.count >= 4, let free = Int(fields[3]) {
            out.append(ReadinessCheck("storage", .passed, "the disk is writable", values: ["free_kib": String(free), "size_kib": fields[1]]))
        } else { out.append(ReadinessCheck("storage", .failed, "the disk could not be written or read: \(storage.output)")) }

        out.append(serviceCheck(r, session: session, url: serviceURL))
        out.append(accelerationCheck(r, session: session))
        return done()
    }

    /// Whether every service has the containers its declaration wants and all of them run. A service declared
    /// with no replicas wants none; a service with fewer containers than wanted, or with one that is not running, fails.
    internal static func composeRuns(_ listing: String) -> Bool {
        let services = listing.split(separator: "\n").map { $0.split(separator: " ").map(String.init) }
        guard !services.isEmpty else { return false }
        return services.allSatisfy { f in
            guard f.count >= 2, let wanted = Int(f[1]) else { return false }
            let states = f.dropFirst(2)
            return states.count >= wanted && states.allSatisfy { $0 == "running" } && (wanted > 0 || states.isEmpty)
        }
    }

    /// Whether launchd reports a job that is not running and whose last run ended with status 0. `state` is what
    /// the service probe prints: the job's state, then "exit <status>" once it has run.
    internal static func finishedCleanly(_ state: String) -> Bool {
        let lines = state.split(separator: "\n").map(String.init)
        return lines.first != "running" && lines.contains("exit 0")
    }
    /// Whether a macOS application's start task ran to its end and nothing more is expected of it: the recipe
    /// declares no interface, the guest starts it at login, the caller named no address to ask, and its last run
    /// ended with status 0. A clean exit alone is never enough: with autostart off the base's starter ends with
    /// status 0 without running the task, and an address the caller named is a request that is still owed.
    internal static func startTaskCompleted(_ state: String, interfaces: Int?, startsAtBoot: Bool, addressGiven: Bool) -> Bool {
        interfaces == 0 && startsAtBoot && !addressGiven && finishedCleanly(state)
    }

    /// A probe that never reached the guest says nothing about what it asks: the check is untested, not failed.
    internal static func notAsked(_ check: String, _ outcome: RemoteOutcome) -> ReadinessCheck? {
        guard case .transport(let why) = outcome else { return nil }
        return ReadinessCheck(check, .untested, "the guest could not be asked: \(why)")
    }

    /// Whether the selected application runs, as its own runtime reports it, and whether it answers.
    internal func serviceCheck(_ r: CopyRecord, session: GuestSSH, url: String?) -> ReadinessCheck {
        guard let app = r.plan?.application else { return ReadinessCheck("service", .untested, "a bare guest: no application was selected") }
        guard r.applied != nil else { return ReadinessCheck("service", .failed, "\(app.id) was selected but has not been handed to the guest yet") }
        // What runs in the guest must be what the instance's settings say now, not what they said before a change.
        guard applicationIsCurrent(r) else { return ReadinessCheck("service", .failed, "the settings of \(app.id) were changed and the guest has not taken them yet; start the instance again") }
        var values = ["application": app.id]
        let runs: RemoteOutcome
        switch r.kind {
        // Every service the declaration names is expected; a service with no container at all is listed as missing.
        // One line for each service: its name, how many containers the declaration wants, and the state of every one it has.
        case .ubuntu, .debian: runs = session.run("cd .local/share/utm-cli/application && c=$(docker compose config --format json) && for s in $(docker compose config --services); do echo \"$s $(printf '%s' \"$c\" | jq -r --arg s \"$s\" '.services[$s] | (.deploy.replicas // .scale // 1)') $(docker compose ps --all --format '{{.State}}' \"$s\" | tr '\\n' ' ')\"; done", timeout: 60)
        // The first state and the first exit status launchd prints for the job, one to a line.
        case .macos: runs = session.run("launchctl print gui/$(id -u)/org.utm.base.app | awk '/^[[:space:]]*state = / && !s { sub(/^[[:space:]]*state = /, \"\"); print; s = 1 } /^[[:space:]]*last exit code = / && !e { sub(/^[[:space:]]*last exit code = /, \"exit \"); print; e = 1 }'", timeout: 30)
        }
        let state = runs.stdout
        if r.kind == .macos {
            let lines = state.split(separator: "\n").map(String.init)
            values["state"] = lines.first ?? ""
            if let exit = lines.first(where: { $0.hasPrefix("exit ") }) { values["last_exit"] = String(exit.dropFirst(5)) }
        } else {
            values["state"] = state.replacingOccurrences(of: "\n", with: "; ")
        }
        if let lost = CopyManager.notAsked("service", runs) { return lost }
        // An application that declares no interface serves nothing, so its start task may end: it is an environment
        // the guest prepared, and a start task that ended without an error is what such a recipe is expected to do.
        // Not when autostart is off: the base's starter then ends with status 0 without running the task. And not when
        // the caller named an address to ask: that request is still owed.
        if r.kind == .macos, runs.succeeded,
           CopyManager.startTaskCompleted(state, interfaces: (try? r.plan?.interfaces())?.count, startsAtBoot: r.plan?.startsAtBoot == true, addressGiven: url != nil) {
            return ReadinessCheck("service", .passed, "\(app.id) declares no interface and its start task ended without an error; nothing is left running", values: values)
        }
        let running = r.kind.isLinux ? CopyManager.composeRuns(state) : state.split(separator: "\n").first.map(String.init) == "running"
        guard runs.succeeded, running else { return ReadinessCheck("service", .failed, "\(app.id) is not running: \(runs.output)", values: values) }
        guard let url else { return ReadinessCheck("service", .passed, "\(app.id) runs; no address was given to ask", values: values) }
        values["url"] = url
        let answer = session.run("curl -sS -m 10 -o /dev/null -w '%{http_code}' \(ShellQuote.quote(url))", timeout: 30)
        values["http_status"] = answer.stdout
        if let lost = CopyManager.notAsked("service", answer) { return lost }
        return answer.succeeded && answer.stdout.hasPrefix("2")
            ? ReadinessCheck("service", .passed, "\(app.id) runs and answers", values: values)
            : ReadinessCheck("service", .failed, "\(app.id) runs but \(url) does not answer (\(answer.output))", values: values)
    }

    /// Whether the GPU of the Mac is what a workload in this guest would get: Vulkan through Venus in Ubuntu, Metal
    /// with the capability shim in macOS. It says what the guest offers, not what a workload did; that is the
    /// benchmark's evidence.
    internal func accelerationCheck(_ r: CopyRecord, session: GuestSSH) -> ReadinessCheck {
        switch r.kind {
        case .ubuntu, .debian:
            let v = session.run("vulkaninfo --summary 2>/dev/null | grep -E 'deviceName|deviceType|driverName'", timeout: 60)
            if let lost = CopyManager.notAsked("acceleration", v) { return lost }
            var values: [String: String] = ["offers": r.kind.computeBackend]
            for line in v.stdout.split(separator: "\n") {
                let kv = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if kv.count == 2, values[kv[0]] == nil { values[kv[0]] = kv[1] }
            }
            let device = values["deviceName"] ?? ""
            guard v.succeeded, device.contains("Venus"), values["deviceType"] != "PHYSICAL_DEVICE_TYPE_CPU" else {
                return ReadinessCheck("acceleration", .failed, device.isEmpty ? "the guest reports no Vulkan device" : "the first Vulkan device is \(device), not the Mac's GPU through Venus", values: values)
            }
            return ReadinessCheck("acceleration", .passed, "Vulkan reaches the Mac's GPU: \(device)", values: values)
        case .macos:
            let p = session.run("utm-metal-shim probe", timeout: 60)
            if let lost = CopyManager.notAsked("acceleration", p) { return lost }
            let values = ["offers": r.kind.computeBackend, "probe": p.output.replacingOccurrences(of: "\n", with: "; ")]
            return p.succeeded ? ReadinessCheck("acceleration", .passed, "the Metal capability probe passes through the shim", values: values)
                               : ReadinessCheck("acceleration", .failed, "the Metal capability probe fails (exit \(p.status.map(String.init) ?? "none"))", values: values)
        }
    }

    internal func benchmarkCheck(_ r: CopyRecord) -> ReadinessCheck {
        guard let report = try? Files.readJSON(BenchmarkReport.self, from: benchmarkFile(r.name)) else { return ReadinessCheck("benchmark", .untested, "no benchmark was run on this instance") }
        var values = ["taken": report.taken, "runs": String(report.runs.count)]
        for (k, v) in report.warmMedians { values["warm_median_\(k)"] = String(v) }
        return report.failures.isEmpty ? ReadinessCheck("benchmark", .passed, "the last benchmark completed", values: values)
                                       : ReadinessCheck("benchmark", .failed, report.failures.joined(separator: "; "), values: values)
    }
    func benchmarkFile(_ name: String) -> URL { directory(name).appendingPathComponent("benchmark.json") }
}
