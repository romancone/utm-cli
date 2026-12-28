import Foundation

/// A benchmark as its caller declares it: one HTTP request to a service inside the guest, sent once cold and a
/// number of times warm. What the request means, and which model or data it uses, is the caller's business.
public struct BenchmarkRequest {
    public var url: String                  // an address inside the guest, such as http://127.0.0.1:8080/completion
    public var body: Data                   // sent as it is, as JSON
    public var warmRuns = 5
    public var metrics: String?             // the key of an object in the answer whose numbers are the measurements
    public var evidence: [String] = []      // patterns; the application log lines that match are kept as evidence
    public var artifacts: [String] = []     // files in the guest that are part of the workload; their digests are recorded
    public var timeoutSeconds = 900
    public init(url: String, body: Data) { self.url = url; self.body = body }
}

public struct BenchmarkReport: Codable, Equatable {
    /// What exactly was measured: enough to tell two runs of the same workload from runs of different ones.
    public struct Workload: Codable, Equatable {
        public let base: String, baseTreeSHA256: String
        public let application: String?
        public let applicationFiles: [ApplicationRecipe.File]
        public let environmentSHA256: String?
        public let settings: [String: String]
        public let resources: Resources?
        public let offeredBackend: String           // the GPU path the guest offers; what the workload used is `backend`
        public let url: String
        public let requestSHA256: String
        public let artifacts: [String: String]      // guest path: SHA-256, or the reason it could not be read
        public let guestSystem: String
    }
    public struct Run: Codable, Equatable {
        public let phase: String                    // cold, warm
        public let index: Int
        public let httpStatus: Int
        public let seconds: Double                  // the whole request, as the guest's client measured it
        public let metrics: [String: Double]
        public let responseSHA256: String
    }
    public struct GPU: Codable, Equatable {
        public let source: String
        public let samples: Int
        public let mean, median, max: Double
    }
    public let name: String
    public let guest: GuestKind
    public let taken: String
    public let workload: Workload
    public let runs: [Run]
    public let warmMedianSeconds: Double?
    public let warmMedians: [String: Double]
    public let acceleration: ReadinessCheck            // what the guest offers
    public let backend: ObservedBackend             // what this workload was seen to run on, or that it is not verified
    public let gpu: GPU?                            // what the Mac's GPU did during the warm runs
    public let evidence: [String: [String]]         // pattern: the log lines that matched
    public let memory: [String: String]             // the guest's memory after the runs
    public let failures: [String]
}

public enum Statistics {
    public static func median(_ v: [Double]) -> Double? {
        guard !v.isEmpty else { return nil }
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }
}

/// Reads how busy the Mac's GPU is, from the system's own registry. Sampled on the host, because that is where
/// the work of either guest's GPU path ends up. It calls the runner from a thread of its own while the caller's
/// thread uses the same runner, so a runner given to a benchmark must be safe to call from two threads.
public final class GPUSampler {
    public static let source = "ioreg AGXAccelerator Device Utilization %, every 0.5 s on the host"
    let runner: CommandRunner
    private var values: [Double] = []
    private let lock = NSLock()
    private var running = false
    private let finished = DispatchSemaphore(value: 0)
    public init(runner: CommandRunner) { self.runner = runner }
    public static func parse(_ text: String) -> Double? {
        guard let r = text.range(of: "\"Device Utilization %\"=") else { return nil }
        return Double(text[r.upperBound...].prefix { $0.isNumber })
    }
    public func start() {
        running = true
        DispatchQueue.global().async { [self] in
            // At least one reading, however short the measured stretch was.
            var go = true
            while go {
                if let v = GPUSampler.parse(runner.run("/usr/sbin/ioreg", ["-r", "-d", "1", "-w", "0", "-c", "AGXAccelerator"], timeout: 10).stdout) { lock.lock(); values.append(v); lock.unlock() }
                Thread.sleep(forTimeInterval: 0.5)
                lock.lock(); go = running; lock.unlock()
            }
            finished.signal()
        }
    }
    public func stop() -> BenchmarkReport.GPU? {
        lock.lock(); running = false; lock.unlock()
        finished.wait()
        guard !values.isEmpty, let median = Statistics.median(values) else { return nil }
        return BenchmarkReport.GPU(source: GPUSampler.source, samples: values.count, mean: values.reduce(0, +) / Double(values.count), median: median, max: values.max() ?? 0)
    }
}

public extension CopyManager {
    /// The numbers of the object under `key` in a JSON answer.
    internal static func numbers(in response: Data, key: String?) -> [String: Double] {
        guard let key, let root = try? JSONSerialization.jsonObject(with: response) as? [String: Any], let object = root[key] as? [String: Any] else { return [:] }
        return object.compactMapValues { ($0 as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0.doubleValue } }
    }

    /// Runs a declared benchmark against a running instance and records what was measured, on what, and what the
    /// GPU did meanwhile. The answers are written to `responses`, one file for each request, for the caller to
    /// judge; nothing here reads their meaning. A request that fails is a failure in the report, not a changed
    /// workload: nothing is retried with other settings.
    @discardableResult
    func benchmark(_ name: String, request: BenchmarkRequest, responses: URL? = nil) throws -> BenchmarkReport {
        // The instance is not started, stopped, reconfigured or removed while it is measured.
        try exclusively(name) { try benchmarkLocked(name, request: request, responses: responses) }
    }
    internal func benchmarkLocked(_ name: String, request: BenchmarkRequest, responses: URL?) throws -> BenchmarkReport {
        var r = try ready(name)
        guard let info = try ownedMachine(r), info.status == "started", let found = reachableSession(r) else { throw UTMError(.state, "\(name) is not running; start it first") }
        let session = found.session
        if r.address != found.address { r.address = found.address; try save(r) }
        // The patterns are read before any work is done in the guest.
        let patterns: [(String, NSRegularExpression)] = try request.evidence.map {
            guard let re = try? NSRegularExpression(pattern: $0) else { throw UTMError(.invalidInput, "not a pattern: \($0)", code: 2) }
            return ($0, re)
        }
        if let responses { try Files.makeDirectory(responses, mode: 0o755) }
        var failures: [String] = []
        // What is measured must be what the plan says: settings that were changed and not yet taken by the guest
        // would be recorded as the workload without having run.
        if !applicationIsCurrent(r) { failures.append("the instance's settings were changed and its guest has not taken them yet; start it again before measuring") }
        func keep(_ data: Data, _ file: String) {
            guard let responses else { return }
            do { try data.write(to: responses.appendingPathComponent(file)) } catch { failures.append("\(file) could not be written: \(error.localizedDescription)") }
        }

        var artifacts: [String: String] = [:]
        for path in request.artifacts {
            let d = session.run("\(r.kind == .ubuntu ? "sha256sum" : "shasum -a 256") \(ShellQuote.quote(path)) | cut -d' ' -f1", timeout: 600)
            if d.succeeded, Names.sha256(d.stdout) { artifacts[path] = d.stdout } else { artifacts[path] = "unreadable: \(d.output)"; failures.append("the workload file \(path) could not be read in the guest") }
        }
        let system = session.run(r.kind == .ubuntu ? ". /etc/os-release; echo \"$PRETTY_NAME, kernel $(uname -r), $(uname -m)\"" : "echo \"macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(uname -m)\"", timeout: 30).stdout
        let plan = r.plan
        let workload = BenchmarkReport.Workload(
            base: plan?.base.id ?? URL(fileURLWithPath: r.base).deletingPathExtension().lastPathComponent, baseTreeSHA256: r.baseDigest,
            application: plan?.application?.id, applicationFiles: plan?.application?.files ?? [],
            environmentSHA256: (try? plan?.environment()).flatMap { $0 }.map { Digest.sha256(Data($0.text.utf8)) }, settings: plan?.publicSettings ?? [:],
            resources: plan?.resources, offeredBackend: r.kind.computeBackend, url: request.url, requestSHA256: Digest.sha256(request.body), artifacts: artifacts, guestSystem: system)

        // One request: the guest's own HTTP client sends the body it reads from this connection and reports the
        // status and the time on a last line of its own.
        func send(_ phase: String, _ index: Int) -> BenchmarkReport.Run? {
            let command = "curl -sS -m \(request.timeoutSeconds) -H 'Content-Type: application/json' --data-binary @- -w '\\n%{http_code} %{time_total}' \(ShellQuote.quote(request.url))"
            let raw = runner.run("/usr/bin/ssh", session.options + [session.destination, command], input: request.body, timeout: TimeInterval(request.timeoutSeconds + 30), environment: nil, directory: nil)
            let outcome = RemoteOutcome.classify(raw)
            guard case .exited(0, let out, _) = outcome, let cut = out.range(of: "\n", options: .backwards) else {
                failures.append("\(phase) request \(index) did not complete: \(outcome.output)"); return nil
            }
            let body = Data(out[..<cut.lowerBound].utf8), tail = out[cut.upperBound...].split(separator: " ")
            guard tail.count == 2, let status = Int(tail[0]), let seconds = Double(tail[1].replacingOccurrences(of: ",", with: ".")) else {
                failures.append("\(phase) request \(index): the client's status line is not understood"); return nil
            }
            keep(body, "\(phase)-\(index).json")
            if !(200..<300).contains(status) { failures.append("\(phase) request \(index) was answered with HTTP \(status)") }
            let metrics = CopyManager.numbers(in: body, key: request.metrics)
            if request.metrics != nil, metrics.isEmpty, (200..<300).contains(status) { failures.append("\(phase) request \(index): the answer has no numbers under \"\(request.metrics!)\"") }
            return BenchmarkReport.Run(phase: phase, index: index, httpStatus: status, seconds: seconds, metrics: metrics, responseSHA256: Digest.sha256(body))
        }
        var runs: [BenchmarkReport.Run] = []
        // Which process serves the address before anything is sent: it must still be the same one afterwards.
        let local = CopyManager.guestLocal(request.url)
        let before = local.map { servingProcess(r, session: session, endpoint: $0, readLog: false) }
        if let cold = send("cold", 1) { runs.append(cold) }
        let sampler = GPUSampler(runner: runner)
        sampler.start()
        for i in 1...max(1, request.warmRuns) { if let w = send("warm", i) { runs.append(w) } }
        let gpu = sampler.stop()
        if gpu == nil { failures.append("the load of the Mac's GPU could not be read during the warm runs") }

        let warm = runs.filter { $0.phase == "warm" && (200..<300).contains($0.httpStatus) }
        var medians: [String: Double] = [:]
        for key in Set(warm.flatMap { $0.metrics.keys }) { medians[key] = Statistics.median(warm.compactMap { $0.metrics[key] }) }

        // Which process answered: the instance's application, or something else. Only an address inside the
        // guest can be tied to one of its processes at all.
        var serving = local.map { servingProcess(r, session: session, endpoint: $0) } ?? ServingProcess()
        // The log counts only for a process that was identified before the first request, is the same run
        // afterwards, and is still that run once its log was read. Anything else leaves it open whose log it is.
        if let local, let now = serving.identity {
            func refuse(_ why: String) { serving = ServingProcess(unknown: "\(why), so its log cannot be tied to the measured requests") }
            if let was = before?.identity {
                if was != now { refuse("the process that serves the measured address changed during the measurement (before: \(was); after: \(now))") }
                else if serving.log != nil, servingProcess(r, session: session, endpoint: local, readLog: false).identity != now {
                    refuse("the process that serves the measured address changed while its log was read (\(now))")
                }
            } else if before?.application == false {
                // Nothing of the guest's own answered there before, or nothing that could be named.
                refuse("the process that serves the measured address appeared during the measurement (after: \(now))")
            } else {
                refuse(before?.unknown ?? "the process that serves the measured address could not be identified before the measurement (after: \(now))")
            }
        } else if let was = before?.identity {
            serving = ServingProcess(unknown: "the process that served the measured address before the measurement (\(was)) was not found after it, so no log can be tied to the measured requests")
        } else if serving.application == true {
            // Evidence without an identity is never accepted, whatever a lookup returned.
            serving = ServingProcess(unknown: serving.unknown ?? "the process that serves the measured address could not be identified, so its log cannot be tied to the measured requests")
        }
        // The application's own log, for the lines the caller asked for.
        var evidence: [String: [String]] = [:]
        if !request.evidence.isEmpty {
            let log = session.run(r.kind == .ubuntu ? "cd .local/share/utm-cli/application 2>/dev/null && docker compose logs --no-color 2>&1" : "cat Library/Logs/utm-base-app.log", timeout: 120)
            if case .exited(0, let text, _) = log {
                // Only what the application wrote is evidence: never the words of a command that failed.
                let lines = text.split(separator: "\n").map(String.init)
                keep(Data(lines.joined(separator: "\n").utf8), "application.log")
                for (pattern, re) in patterns {
                    evidence[pattern] = Array(lines.filter { re.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }.suffix(20))
                    if evidence[pattern]?.isEmpty == true { failures.append("no line of the application log matches \(pattern)") }
                }
            } else { failures.append("the application log could not be read (\(log.output)); no evidence was taken from it") }
        }
        var memory: [String: String] = [:]
        let facts = r.kind == .ubuntu ? "grep -E '^(MemTotal|MemAvailable|SwapTotal|SwapFree):' /proc/meminfo | tr -s ' '" : "sysctl -n hw.memsize vm.swapusage; vm_stat | sed -n '2,6p' | tr -s ' '"
        memory["guest"] = session.run(facts, timeout: 30).stdout.replacingOccurrences(of: "\n", with: "; ")
        memory["largest_processes_rss_kib"] = session.run("ps axo rss=,comm= | sort -rn | head -3 | tr -s ' '", timeout: 30).stdout.replacingOccurrences(of: "\n", with: "; ")

        let report = BenchmarkReport(name: name, guest: r.kind, taken: Stamp.iso(), workload: workload, runs: runs,
                                     warmMedianSeconds: Statistics.median(warm.map(\.seconds)), warmMedians: medians, acceleration: accelerationCheck(r, session: session),
                                     backend: local == nil
                                        ? ObservedBackend(observed: ObservedBackend.unverified, basis: ["not verified: \(request.url) is not an address inside the guest, so no process of the guest can be tied to it"])
                                        : ObservedBackend.classify(BackendEvidence(guest: r.kind, servedByApplication: serving.application, shimLoaded: serving.shim,
                                                                                    log: serving.log ?? [], gpuMean: gpu?.mean, servingUnknown: serving.unknown)),
                                     gpu: gpu, evidence: evidence, memory: memory, failures: failures)
        try Files.writeJSON(report, to: benchmarkFile(name), mode: 0o644)
        if let responses { try Files.writeJSON(report, to: responses.appendingPathComponent("report.json"), mode: 0o644) }
        return report
    }
}
