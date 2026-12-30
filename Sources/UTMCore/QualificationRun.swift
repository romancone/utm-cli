import Foundation

// Running the reference benchmark and keeping what it gave. The rules that judge a run are in Qualification.swift
// and need nothing from this file.

/// The records of this Mac, under `qualification/` of the data root: one folder for each run, holding the
/// record and the tool's own output.
public struct QualificationStore {
    public let directory: URL
    public init(_ data: DataRoot) { directory = data.root.appendingPathComponent("qualification") }
    public func folder(_ id: String) -> URL { directory.appendingPathComponent(id) }
    /// "<path>-<time>-<eight random characters>": two runs of one path in the same second still get folders of their own.
    public static func identifier(_ path: QualificationPath, _ date: Date = Date()) -> String { unique("\(path.rawValue)-\(Stamp.compact(date))") }
    static func unique(_ stem: String) -> String { "\(stem)-\(UUID().uuidString.prefix(8).lowercased())" }

    public func save(_ record: QualificationRecord) throws {
        try Files.makeDirectory(folder(record.id), mode: 0o755)
        try Files.writeJSON(record, to: folder(record.id).appendingPathComponent("record.json"), mode: 0o644)
    }
    public func load(_ id: String) throws -> QualificationRecord {
        let file = folder(id).appendingPathComponent("record.json")
        guard Files.exists(file) else { throw UTMError(.missingData, "no qualification record \(id)") }
        return try Files.readJSON(QualificationRecord.self, from: file)
    }
    /// Every record, oldest first. A folder without a readable record is not one.
    public func all() -> [QualificationRecord] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        return names.compactMap { try? load($0) }.sorted { $0.input.taken < $1.input.taken }
    }
    /// The latest record of each path.
    public func latest() -> [QualificationPath: QualificationRecord] {
        var out: [QualificationPath: QualificationRecord] = [:]
        for r in all() { out[r.input.path] = r }
        return out
    }
    /// The latest native Metal run that measured both rates. A run that failed before it had them is not one,
    /// and does not undo an earlier one that did.
    public func measuredNative() -> QualificationRecord? {
        all().last { $0.input.path == .nativeMetal && $0.input.bench?.promptTest?.averageRate != nil && $0.input.bench?.generationTest?.averageRate != nil }
    }
    /// The runs whose program could not be ended at its time limit, with the process each one left.
    public func leftovers() -> [(run: String, pid: Int32)] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        return names.compactMap { name in
            Files.text(folder(name).appendingPathComponent("leftover-pid")).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { $0 > 1 ? (name, $0) : nil }
        }
    }
    /// The native Metal run a guest is compared with: the latest one.
    public func baseline() -> NativeBaseline? {
        guard let r = latest()[.nativeMetal], let pp = r.input.bench?.promptTest?.averageRate, let tg = r.input.bench?.generationTest?.averageRate else { return nil }
        let again = Qualification.evaluate(r.input)
        return NativeBaseline(record: r.id, hardware: r.input.hardware, modelSHA256: r.input.workload.modelSHA256, promptRate: pp, generationRate: tg,
                              gpuVerified: again.gpu.status == "verified" && Qualification.mismatches(r.input).isEmpty,
                              // Compared with the developers' rates and not failed: only then is it something to compare a guest with.
                              referenceValid: again.qualifies)
    }
}

/// Reads the developers' reference: the opening post first, the snapshot only when asked.
public struct ReferenceReader {
    public static let snapshotURL = "https://raw.githubusercontent.com/romancone/utm-cli/1663f9645e1d21444d30ae5593b904d3abcf28b0/docs/llama-bench-4167-2026-12-26.md"
    let runner: CommandRunner
    /// A snapshot file of the caller's instead of the pinned one.
    public var snapshotFile: URL?
    public init(runner: CommandRunner, snapshotFile: URL? = nil) { self.runner = runner; self.snapshotFile = snapshotFile }

    func fetch(_ url: String, _ headers: [String] = []) -> ProcessResult {
        runner.run("/usr/bin/curl", ["-fsSL", "--max-time", "30", "--retry", "1"] + headers.flatMap { ["-H", $0] } + [url], timeout: 90)
    }
    /// The opening post, as GitHub's public interface gives it without an account.
    public func original() -> ReferenceReading {
        let r = fetch(ReferenceSource.originalAPI, ["Accept: application/vnd.github+json"])
        guard r.ok else { return .unavailable(r.err.isEmpty ? "the request failed with status \(r.status)" : String(r.err.prefix(200))) }
        guard let object = try? JSONSerialization.jsonObject(with: Data(r.stdout.utf8)) as? [String: Any], let body = object["body"] as? String, !body.isEmpty else {
            return .unavailable("the answer is not a discussion with a text")
        }
        return .available(ReferenceSource(kind: "original", location: ReferenceSource.originalURL, read: Stamp.iso(), bodySHA256: Digest.sha256(Data(body.utf8)),
                                          dated: object["updated_at"] as? String), body: body)
    }
    public func snapshot() -> ReferenceReading {
        if let snapshotFile {
            guard let text = Files.text(snapshotFile) else { return .unavailable("cannot read \(snapshotFile.path)") }
            return .available(ReferenceSource(kind: "snapshot", location: snapshotFile.path, read: Stamp.iso(), bodySHA256: Digest.sha256(Data(text.utf8)), dated: nil), body: text)
        }
        let r = fetch(ReferenceReader.snapshotURL)
        guard r.ok, !r.stdout.isEmpty else { return .unavailable(r.err.isEmpty ? "the request failed with status \(r.status)" : String(r.err.prefix(200))) }
        return .available(ReferenceSource(kind: "snapshot", location: ReferenceReader.snapshotURL, read: Stamp.iso(), bodySHA256: Digest.sha256(Data(r.stdout.utf8)), dated: nil), body: r.stdout)
    }
    public func select(for hardware: HostHardware) -> ReferenceSelection {
        ReferenceSelection.select(chip: hardware.chip, gpuCores: hardware.gpuCores, original: original(), snapshot: snapshot)
    }
}

/// The GPU time each process has accumulated, as the system's registry lists it for the clients of the GPU.
public enum GPUClients {
    public static let command = ["-r", "-c", "IOGPUDeviceUserClient", "-l", "-w", "0"]
    /// From `ioreg -r -c IOGPUDeviceUserClient -l -w 0`: seconds by process identifier. A client lists
    /// "IOUserClientCreator" = "pid 960, llama-bench" and "AppUsage" = ({…"accumulatedGPUTime"=<nanoseconds>},…),
    /// in either order; a process can have several clients.
    public static func parse(_ text: String) -> [Int: Double] {
        var out: [Int: Double] = [:]
        var pid: Int?, usage: Double?
        func close() { if let pid, let usage { out[pid, default: 0] += usage }; pid = nil; usage = nil }
        for line in text.split(separator: "\n") {
            if line.contains("+-o ") { close(); continue }
            if let r = line.range(of: "\"IOUserClientCreator\" = \"pid ") {
                pid = Int(line[r.upperBound...].prefix { $0.isNumber })
            } else if line.contains("\"AppUsage\" = ") {
                var total = 0.0
                var rest = Substring(line)
                while let r = rest.range(of: "\"accumulatedGPUTime\"=") {
                    let digits = rest[r.upperBound...].prefix { $0.isNumber }
                    total += (Double(digits) ?? 0) / 1e9
                    rest = rest[r.upperBound...]
                }
                usage = total
            }
        }
        close()
        return out
    }
}

/// Calls a reading every second on a thread of its own until stopped, and keeps the largest value it saw for
/// each key. A process that is gone at the end still counts with what it had reached. A reading that could not
/// be taken is nil and is not counted: no reading at all is something else than readings that found nothing.
final class PeakSampler {
    private let read: () -> [Int: Double]?
    private var peaks: [Int: Double] = [:]
    private var readings = 0
    private let lock = NSLock()
    private var running = false
    private let finished = DispatchSemaphore(value: 0)
    let interval: TimeInterval
    init(interval: TimeInterval = 1, read: @escaping () -> [Int: Double]?) { self.interval = interval; self.read = read }
    func start() {
        running = true
        // A thread of its own, not a block on a shared queue: the caller waits for the benchmark on its thread, and
        // a queue whose threads are all waiting like that would never get round to the readings.
        Thread.detachNewThread { [self] in
            var go = true
            while go {
                let now = read()
                lock.lock()
                if let now { readings += 1; for (k, v) in now { peaks[k] = max(peaks[k] ?? 0, v) } }
                go = running
                lock.unlock()
                if go { Thread.sleep(forTimeInterval: interval) }
            }
            finished.signal()
        }
    }
    /// The peaks, and how many readings were taken.
    func stop() -> (peaks: [Int: Double], readings: Int) {
        lock.lock(); running = false; lock.unlock()
        finished.wait()
        return (peaks, readings)
    }
}

/// How llama-bench is started in a guest.
public enum GuestTool: Equatable {
    case program(String)        // a path in the guest
    case container(String)      // an image whose /app/llama has the `bench` command, as upstream's server images do
}

public final class Qualifier {
    let runner: CommandRunner
    public let store: QualificationStore
    public var progress: (String) -> Void = { _ in }
    /// How long one benchmark may take before it is ended and recorded as failed.
    public var timeoutSeconds: TimeInterval = 3600
    /// How a wait between two looks at a process is spent; a test replaces it.
    var pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    public init(runner: CommandRunner, data: DataRoot) { self.runner = runner; self.store = QualificationStore(data) }

    /// Ends the process a run left behind when it was ended at its time limit: the shell that started the tool is
    /// gone by then and the tool is not. Only that one process is signalled, never a group. It is asked to end,
    /// then killed, and looked at again after each: a process that is still there afterwards is reported as such,
    /// and its identifier is kept in the run's folder as `leftover-pid`. Returns what happened, or nil when
    /// nothing was left.
    func endLeftover(_ folder: URL, _ what: String) -> String? {
        guard let pid = Files.text(folder.appendingPathComponent("pid")).flatMap({ Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }), pid > 1 else { return nil }
        typealias Seen = ProcessSeen
        func look() -> Seen { Qualifier.seen(runner.run("/bin/kill", ["-0", "\(pid)"], timeout: 10)) }
        func after(_ signal: [String]) -> Seen {
            _ = runner.run("/bin/kill", signal + ["\(pid)"], timeout: 10)
            var seen = look()
            for _ in 0..<20 where seen == .alive { pause(0.5); seen = look() }
            return seen
        }
        var seen = look()
        if seen == .gone { return nil }
        if seen == .alive { seen = after([]) }
        if seen == .alive { seen = after(["-9"]) }
        if seen == .gone { return "\(what) was still running after its time limit and was ended (process \(pid))" }
        try? Files.write("\(pid)\n", to: folder.appendingPathComponent("leftover-pid"), mode: 0o644)
        return seen == .alive
            ? "\(what) was still running after its time limit and could not be ended: process \(pid) is still there, and the files of this run may still change"
            : "it could not be found out whether \(what) (process \(pid)) still runs after its time limit: the files of this run may still change"
    }

    enum ProcessSeen: Equatable { case alive, gone, unknown }
    /// What "kill -0" says about a process. Only its own "No such process" means the process is gone. A signal
    /// that may not be sent is refused for a process that exists. A query that could not be started, was ended
    /// at its time limit, or failed with anything else says nothing about the process.
    static func seen(_ r: ProcessResult) -> ProcessSeen {
        if r.local != nil { return .unknown }
        if r.ok || r.stderr.contains("not permitted") { return .alive }
        return r.stderr.contains("No such process") ? .gone : .unknown
    }

    /// Nothing is measured on this Mac while a program of an earlier run that could not be ended may still be
    /// using its GPU and memory. One that is gone by now is forgotten.
    func requireNoLeftover() throws {
        for (run, pid) in store.leftovers() {
            let state = Qualifier.seen(runner.run("/bin/kill", ["-0", "\(pid)"], timeout: 10))
            let file = store.folder(run).appendingPathComponent("leftover-pid")
            if state == .gone { try? FileManager.default.removeItem(at: file); continue }
            throw UTMError(.state, "the run \(run) left process \(pid), which \(state == .alive ? "is still running" : "may still be running"). End it first, or remove \(file.path) if that process is not the run's. Nothing was started", code: 2)
        }
    }

    /// What this Mac is, from the system's own answers.
    public func hostHardware(utmVersion: String? = nil) throws -> HostHardware {
        func sysctl(_ key: String) -> String { runner.run("/usr/sbin/sysctl", ["-n", key], timeout: 30).out }
        let chip = HostHardware.tableName(sysctl("machdep.cpu.brand_string"))
        guard !chip.isEmpty, let bytes = Double(sysctl("hw.memsize")), let cpus = Int(sysctl("hw.ncpu")) else { throw UTMError("this Mac's chip and memory could not be read") }
        // The GPU's core count, as the graphics driver publishes it.
        let gpu = runner.run("/usr/sbin/ioreg", ["-r", "-d", "1", "-w", "0", "-c", "AGXAccelerator"], timeout: 30).stdout
        guard let r = gpu.range(of: "\"gpu-core-count\" = "), let cores = Int(gpu[r.upperBound...].prefix { $0.isNumber }) else { throw UTMError("this Mac's GPU core count could not be read") }
        let os = "macOS \(runner.run("/usr/bin/sw_vers", ["-productVersion"], timeout: 30).out) (\(runner.run("/usr/bin/sw_vers", ["-buildVersion"], timeout: 30).out))"
        return HostHardware(chip: chip, gpuCores: cores, cpuCores: cpus, memoryGiB: Int((bytes / 1_073_741_824).rounded()), model: sysctl("hw.model"), hostOS: os, utmVersion: utmVersion)
    }

    /// The reference benchmark on this Mac itself, with Metal, or on its CPU as a control.
    @discardableResult
    public func native(tool: URL, model: URL, cpu: Bool = false, reference: ReferenceReader) throws -> QualificationRecord {
        guard Files.exists(tool) else { throw UTMError(.missingData, "no llama-bench at \(tool.path)", code: 2) }
        guard Files.exists(model) else { throw UTMError(.missingData, "no model file at \(model.path)", code: 2) }
        try requireNoLeftover()
        let path: QualificationPath = cpu ? .nativeCPU : .nativeMetal
        let id = QualificationStore.identifier(path), folder = store.folder(id)
        try Files.makeDirectory(folder, mode: 0o755)
        let hardware = try hostHardware()
        progress("hashing the model")
        let modelDigest = try Digest.sha256(model)
        let toolDigest = try Digest.sha256(tool)
        let version = runner.run(tool.path, ["--version"], timeout: 60)
        let revision = (version.stdout + version.stderr).split(separator: "\n").first { $0.hasPrefix("version:") }.map(String.init) ?? "unknown"
        let arguments = ReferenceWorkload.arguments(cpu: cpu)
        // The tool runs in the background of one shell so that its process identifier is known while it runs.
        let script = "\"$1\" -m \"$2\" \"${@:4}\" > \"$3/bench.json\" 2> \"$3/bench.log\" & echo $! > \"$3/pid\"; wait $!; echo $? > \"$3/status\""
        let sampler = PeakSampler { [runner] in
            guard let pid = Files.text(folder.appendingPathComponent("pid")).flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { return nil }
            let listing = runner.run("/usr/sbin/ioreg", GPUClients.command, timeout: 20)
            guard listing.ok else { return nil }
            return GPUClients.parse(listing.stdout)[pid].map { [pid: $0] } ?? [:]
        }
        progress("running llama-bench: \(ReferenceWorkload.promptTokens) prompt tokens, \(ReferenceWorkload.generatedTokens) generated, \(ReferenceWorkload.repetitions) repetitions, \(ReferenceWorkload.delaySeconds) s rest before each test")
        let memoryBefore = hostMemory()
        sampler.start()
        let ran = runner.run("/bin/bash", ["-c", script, "bash", tool.path, model.path, folder.path] + arguments, timeout: timeoutSeconds)
        let (peaks, readings) = sampler.stop()
        var failures: [String] = []
        if ran.local == .timedOut, let ended = endLeftover(folder, "llama-bench") { failures.append(ended) }
        let status = Files.text(folder.appendingPathComponent("status"))?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ran.ok || status != "0" { failures.append("llama-bench ended with status \(status ?? "unknown")") }
        let log = Files.text(folder.appendingPathComponent("bench.log")) ?? ""
        var evidence = WorkloadEvidence.fromLog(log)
        let pid = Files.text(folder.appendingPathComponent("pid"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
        evidence.process = "llama-bench, process \(pid) on this Mac"
        evidence.gpuProcess = "llama-bench (process \(pid))"
        if readings == 0 { evidence.gpuNote = "the system's GPU client list could not be read while the tool ran" }
        else if let seconds = peaks.values.max() { evidence.gpuSeconds = seconds }
        else { evidence.gpuSeconds = 0; evidence.gpuNote = "the system lists no GPU client for the tool's process" }
        let bench = (try? Data(contentsOf: folder.appendingPathComponent("bench.json"))).flatMap { try? LlamaBenchOutput.parse($0) }
        let input = QualificationInput(path: path, taken: Stamp.iso(), hardware: hardware,
                                       workload: WorkloadIdentity(modelFile: model.lastPathComponent, modelSHA256: modelDigest, tool: tool.path, toolSHA256: toolDigest, toolRevision: revision, arguments: arguments),
                                       bench: bench, evidence: evidence, reference: cpu ? nil : reference.select(for: hardware),
                                       memory: ["before": memoryBefore, "after": hostMemory()], failures: failures)
        return try finish(id, input, folder)
    }

    func hostMemory() -> String {
        let pressure = runner.run("/usr/bin/memory_pressure", ["-Q"], timeout: 30).out.split(separator: "\n").last.map(String.init) ?? ""
        return "\(pressure); swap \(runner.run("/usr/sbin/sysctl", ["-n", "vm.swapusage"], timeout: 30).out)"
    }

    func finish(_ id: String, _ input: QualificationInput, _ folder: URL) throws -> QualificationRecord {
        var files: [String: String] = [:]
        for name in ["bench.json", "bench.log"] where Files.exists(folder.appendingPathComponent(name)) { files[name] = try Digest.sha256(folder.appendingPathComponent(name)) }
        for name in ["pid", "status"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
        let record = QualificationRecord(id: id, input: input, files: files)
        try store.save(record)
        return record
    }
}

public extension CopyManager {
    /// The process on this Mac that runs an instance's QEMU, and its render-server workers, from a listing of
    /// "<pid> <parent> <command>" lines. A Linux guest's Vulkan work is done by a worker of its own render
    /// server: one worker for each guest process that opens the device.
    /// The render-server workers an instance has before a run, or nil when that cannot be told: the process list
    /// could not be read, or does not show the instance's QEMU. Without it no later worker can be called new.
    internal static func renderWorkersBefore(of machine: String, listing: ProcessResult) -> Set<Int>? {
        guard listing.ok else { return nil }
        let found = renderWorkers(of: machine, in: listing.stdout)
        return found.qemu == nil ? nil : Set(found.workers)
    }
    /// The memory a guest is recorded with and its cores: what the machine is given now, as the adapter holds it,
    /// and the guest's own figure only where that is not known.
    internal static func guestResources(heldCores: Int?, heldMiB: Int?, reportedCores: Int, reportedMiB: Int) -> (cpuCores: Int, memoryMiB: Int, reportedMiB: Int) {
        ((heldCores ?? 0) > 0 ? heldCores! : reportedCores, (heldMiB ?? 0) > 0 ? heldMiB! : reportedMiB, reportedMiB)
    }
    /// Whether the measured process has the capability shim in its environment, from the count the guest printed.
    /// Anything else there means its environment could not be read, which says nothing either way.
    internal static func shimObserved(_ line: String) -> Bool? { Int(line.trimmingCharacters(in: .whitespaces)).map { $0 > 0 } }
    /// Who is signed in at a macOS guest's console. Without a session the console belongs to root.
    internal static func consoleSignIn(_ owner: String) -> String { owner == "root" ? "none" : owner }

    internal static func renderWorkers(of machine: String, in listing: String) -> (qemu: Int?, workers: [Int]) {
        var parent: [Int: Int] = [:], command: [Int: String] = [:]
        for line in listing.split(separator: "\n") {
            let f = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard f.count == 3, let pid = Int(f[0]), let ppid = Int(f[1]) else { continue }
            parent[pid] = ppid; command[pid] = String(f[2])
        }
        guard let qemu = command.first(where: { $0.value.contains("QEMULauncher") && $0.value.range(of: "-uuid \(machine)", options: .caseInsensitive) != nil })?.key else { return (nil, []) }
        func descends(_ pid: Int) -> Bool { var p = parent[pid], steps = 0; while let q = p, steps < 8 { if q == qemu { return true }; p = parent[q]; steps += 1 }; return false }
        return (qemu, command.filter { $0.value.contains("QEMURenderServer") && descends($0.key) }.map(\.key).sorted())
    }

    /// The memory a guest must have before any benchmark is started in it: never less than the minimum.
    /// `assignedMiB` is the machine's allocation as the adapter holds it now, not what it was created with;
    /// `reportedMiB` is what the running guest says it has. A guest reports a little less than it was given, and
    /// that is allowed for only where the allocation itself is known. Where it is not, nothing is assumed: the
    /// guest's own figure must reach the minimum. Returns the memory the guest was accepted with, which is what
    /// its record says.
    @discardableResult
    internal static func guestMemoryPreflight(_ name: String, assignedMiB: Int?, reportedMiB: Int, benchmark: String = "the reference benchmark") throws -> Int {
        let minimum = ReferenceWorkload.minimumGuestMemoryMiB, allowance = 512
        var memory = reportedMiB
        var has = reportedMiB > 0 ? "reports \(reportedMiB) MiB, and the memory it is given could not be read" : "has a memory that could not be read"
        if let assignedMiB {
            // Both must hold: the allocation, and a guest that really has about that much.
            memory = assignedMiB; has = "has \(assignedMiB) MiB"
            if reportedMiB > 0, reportedMiB < minimum - allowance, reportedMiB < assignedMiB {
                has = "is given \(assignedMiB) MiB and its guest reports \(reportedMiB) MiB"
                memory = reportedMiB
            }
        }
        guard memory >= minimum else {
            throw UTMError(.invalidInput, "\(name) \(has); \(benchmark) is never run in a guest with less than \(minimum) MiB. Nothing was started", code: 2)
        }
        return memory
    }

    /// What must hold before the reference benchmark is started in a guest. A guest below the minimum is never
    /// measured, and a path that is compared with native Metal is not measured without a native run on this Mac
    /// that is itself a valid reference run: its result could only be unverified.
    /// Returns the memory the guest was accepted with.
    @discardableResult
    internal static func qualificationPreflight(_ name: String, path: QualificationPath, assignedMiB: Int?, reportedMiB: Int, hardware: HostHardware, baseline: NativeBaseline?) throws -> Int {
        let memory = try guestMemoryPreflight(name, assignedMiB: assignedMiB, reportedMiB: reportedMiB)
        guard path.qualifies else { return memory }
        let how = "Measure native Metal on this Mac first: utm-cli init, or utm-cli qualify native. Nothing was started in \(name)"
        guard let baseline else { throw UTMError(.missingData, "no native Metal run is recorded to compare \(name) with. \(how)", code: 2) }
        guard baseline.hardware.sameMac(hardware) else { throw UTMError(.incompatible, "the recorded native Metal run \(baseline.record) was measured on another Mac. \(how)", code: 2) }
        guard baseline.gpuVerified, baseline.referenceValid == true else {
            throw UTMError(.state, "the recorded native Metal run \(baseline.record) is not a valid reference run: its GPU use is not verified, it was not compared with the developers' rates, or it failed. \(how)", code: 2)
        }
        return memory
    }

    /// What became of a benchmark that did not end by itself in a guest.
    internal enum GuestStop: Equatable {
        case nothingRan             // neither the container nor the recorded process was there
        case ended                  // it was there, was stopped and is gone
        case stillRunning           // it was still there after it was stopped and killed
        case unknown(String)        // the guest could not be asked
        /// Whether the run's folder in the guest, which holds the process identifier, may be removed.
        var folderMayGo: Bool { self == .nothingRan || self == .ended }
        var failure: String? {
            switch self {
            case .nothingRan: return nil
            case .ended: return "the benchmark was still running in the guest after its time limit and was ended"
            case .stillRunning: return "the benchmark was still running in the guest after its time limit and could not be ended; its folder with the process identifier is kept in the guest"
            case .unknown(let why): return "it could not be found out whether the benchmark still runs in the guest (\(why)); its folder with the process identifier is kept in the guest"
            }
        }
        /// From the last line the stop command prints, "state=<none|ended|running>"; anything else is no answer.
        static func from(_ outcome: RemoteOutcome) -> GuestStop {
            guard case .exited(0, let out, _) = outcome else { return .unknown(String(outcome.output.suffix(160))) }
            switch out.split(separator: "\n").last.map(String.init) {
            case "state=none": return .nothingRan
            case "state=ended": return .ended
            case "state=running": return .stillRunning
            case "state=unknown": return .unknown("docker could not list the container")
            default: return .unknown("the answer was not understood")
            }
        }
    }
    /// Ends a benchmark that is still running in a guest and confirms that it is gone: the container by its name,
    /// and the one process recorded in the run's folder. Each is stopped, killed if need be, and looked at again.
    internal static func endGuestBenchmark(_ session: GuestSSH, remote: String, container: String?) -> GuestStop {
        GuestStop.from(session.run(endGuestBenchmarkCommand(remote: remote, container: container), timeout: 120))
    }
    internal static func endGuestBenchmarkCommand(remote: String, container: String?) -> String {
        let wait = "for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do kill -0 \"$p\" 2>/dev/null || break; sleep 0.5; done"
        let process = "p=$(cat \(remote)/pid 2>/dev/null); if [ -n \"$p\" ] && kill -0 \"$p\" 2>/dev/null; then kill \"$p\" 2>/dev/null; \(wait); "
            + "if kill -0 \"$p\" 2>/dev/null; then kill -9 \"$p\" 2>/dev/null; \(wait); fi; "
            + "if kill -0 \"$p\" 2>/dev/null; then r=running; elif [ \"$r\" = none ]; then r=ended; fi; fi; echo \"state=$r\""
        guard let container else { return "r=none; " + process }
        // The recorded process is the shell that started the container; the tool is the container.
        // A listing that failed is not an empty listing: the state is then unknown and stays so.
        let listing = "docker ps -q --filter name=^\(container)$"
        return "r=none; c=$(\(listing)) || r=unknown; if [ \"$r\" = none ] && [ -n \"$c\" ]; then docker rm -f \(container) >/dev/null 2>&1; c=$(\(listing)) || r=unknown; "
            + "if [ \"$r\" = none ]; then if [ -n \"$c\" ]; then r=running; else r=ended; fi; fi; fi; " + process
    }

    /// One reading of a macOS guest's own GPU client list for the tool's process: "pid <n>", then the lines the
    /// caller asked for, then the registry's listing. The command ends with `ioreg`, so its status is that
    /// program's: a failed or cut-off query is no reading, whatever it printed before it failed.
    internal static func guestClientReading(_ outcome: RemoteOutcome, extraLines: Int) -> (pid: Int, extra: [String], seconds: Double?)? {
        guard case .exited(0, let out, _) = outcome else { return nil }
        let lines = out.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count > extraLines + 1, lines[0].hasPrefix("pid "), let pid = Int(lines[0].dropFirst(4)), out.contains("+-o ") else { return nil }
        return (pid, Array(lines.dropFirst().prefix(extraLines)), GPUClients.parse(out)[pid])
    }

    /// The reference benchmark in a running instance. The tool and the model are the caller's and are already in
    /// the guest; nothing is installed, downloaded or changed there except the run's own output folder. The
    /// instance's application, if it has one, is not part of the measured configuration and should be stopped.
    @discardableResult
    func qualify(_ name: String, tool: GuestTool, model: String, shim: Bool = true, cpu: Bool = false, qualifier: Qualifier) throws -> QualificationRecord {
        try exclusively(name) { try qualifyLocked(name, tool: tool, model: model, shim: shim, cpu: cpu, qualifier: qualifier) }
    }

    internal func qualifyLocked(_ name: String, tool: GuestTool, model: String, shim: Bool, cpu: Bool, qualifier: Qualifier) throws -> QualificationRecord {
        var r = try ready(name)
        guard let info = try ownedMachine(r), info.status == "started", let found = reachableSession(r) else { throw UTMError(.state, "\(name) is not running; start it first") }
        let session = found.session
        if r.address != found.address { r.address = found.address; try save(r) }
        let kind = r.kind
        if case .container = tool, !kind.isLinux { throw UTMError(.invalidInput, "a container image is a Linux guest's way to run the tool; name a program for a macOS guest", code: 2) }
        let path = QualificationPath.guest(kind, shim: shim, cpu: cpu)
        let hardware = try qualifier.hostHardware(utmVersion: try? vm.version())
        // Nothing is started in a guest that is too small, or that has no valid native run to be compared with.
        let reported = Int(session.run(kind.isLinux ? "awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo" : "echo $(( $(sysctl -n hw.memsize) / 1048576 ))", timeout: 30).stdout) ?? 0
        let baseline = path.qualifies ? qualifier.store.baseline() : nil
        // The allocation the machine has now, from the configuration the adapter holds: the plan is what it was created with.
        let held = try? BundleConfig(bundle: try vm.registeredBundle(r.id))
        let assigned = held.flatMap { $0.memoryMiB > 0 ? $0.memoryMiB : nil }
        let accepted = try CopyManager.qualificationPreflight(name, path: path, assignedMiB: assigned, reportedMiB: reported, hardware: hardware, baseline: baseline)
        let id = QualificationStore.identifier(path), folder = qualifier.store.folder(id)
        try Files.makeDirectory(folder, mode: 0o755)
        let progress = qualifier.progress

        // The guest as it is now.
        let system = session.run(kind.isLinux ? ". /etc/os-release; echo \"$PRETTY_NAME, kernel $(uname -r), $(uname -m)\"" : "echo \"macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(uname -m)\"", timeout: 30).stdout
        let cores = Int(session.run(kind.isLinux ? "nproc" : "sysctl -n hw.ncpu", timeout: 30).stdout) ?? 0
        var guest = GuestConfiguration(kind: kind, system: system, base: r.plan?.base.id ?? URL(fileURLWithPath: r.base).deletingPathExtension().lastPathComponent, baseTreeSHA256: r.baseDigest,
                                       builderCommit: r.plan?.base.builderCommit, cpuCores: held.flatMap { $0.cpuCores > 0 ? $0.cpuCores : nil } ?? cores,
                                       // What the machine is given now; the guest reports a little less than that.
                                       // It is the figure the guest was let through with.
                                       memoryMiB: accepted, virtualization: kind.isLinux ? "qemu-hvf" : "apple-virtualization")
        if kind == .macos {
            guest.shimRevision = session.run("shasum -a 256 \(ShimBuild.guestDirectory)/\(ShimBuild.library) | cut -d' ' -f1", timeout: 60).stdout
            guest.shimMode = shim && !cpu ? "on" : "off"
            guest.guestSignIn = CopyManager.consoleSignIn(session.run("stat -f %Su /dev/console", timeout: 30).stdout)
            let override = runner.run("/usr/bin/defaults", ["read", "com.apple.gpusw.ParavirtualizedGraphics", "ForceUnrestrictedDeviceFeatureLevel"])
            guest.hostOverride = override.ok ? "ForceUnrestrictedDeviceFeatureLevel=\(override.out)" : "none"
        }

        // The model and the tool, as the guest holds them.
        // A path the caller gave relative to the login folder is made absolute there: the tool starts in the run's own folder.
        func absolute(_ path: String) -> String { let a = session.run("realpath -- \(ShellQuote.quote(path))", timeout: 30); return a.succeeded && a.stdout.hasPrefix("/") ? a.stdout : path }
        let model = absolute(model)
        var tool = tool
        if case .program(let program) = tool { tool = .program(absolute(program)) }
        let container = "utm-qualification-\(id.suffix(8))"
        progress("hashing the model in the guest")
        let hash = kind.isLinux ? "sha256sum" : "shasum -a 256"
        let modelDigest = session.run("\(hash) \(ShellQuote.quote(model)) | cut -d' ' -f1", timeout: 900).stdout
        guard Names.sha256(modelDigest) else { throw UTMError(.missingData, "the model \(model) cannot be read in \(name)", code: 2) }
        let remote = ".cache/utm-cli/qualification/\(id)"
        let arguments = ReferenceWorkload.arguments(cpu: cpu)
        let toolText: String, toolDigest: String, revision: String, start: String
        switch tool {
        case .program(let program):
            toolText = program
            toolDigest = session.run("\(hash) \(ShellQuote.quote(program)) | cut -d' ' -f1", timeout: 120).stdout
            let v = session.run("\(ShellQuote.quote(program)) --version 2>&1 | grep '^version:'", timeout: 120)
            revision = v.stdout.isEmpty ? "unknown" : v.stdout
            let launcher = kind == .macos && shim && !cpu ? "\(ShimBuild.launcher) run " : ""
            start = "\(launcher)\(ShellQuote.quote(program)) -m \(ShellQuote.quote(model)) \(ShellQuote.join(arguments))"
        case .container(let image):
            toolText = "container \(image), /app/llama bench"
            toolDigest = session.run("docker run --rm --entrypoint sha256sum \(ShellQuote.quote(image)) /app/llama | cut -d' ' -f1", timeout: 900).stdout
            let v = session.run("docker run --rm --entrypoint /app/llama \(ShellQuote.quote(image)) bench --version 2>&1 | grep '^version:'", timeout: 300)
            revision = v.stdout.isEmpty ? "unknown" : v.stdout
            let folder = (model as NSString).deletingLastPathComponent, file = (model as NSString).lastPathComponent
            start = "docker run --rm --name \(container) --device /dev/dri/renderD128 -v \(ShellQuote.quote(folder + ":/models:ro")) --entrypoint /app/llama \(ShellQuote.quote(image)) bench -m \(ShellQuote.quote("/models/" + file)) \(ShellQuote.join(arguments))"
        }
        guard Names.sha256(toolDigest) else { throw UTMError(.missingData, "llama-bench (\(toolText)) cannot be read in \(name)", code: 2) }

        // The run. The tool is started in the background of one shell, so that its process is known while it
        // runs; `exec` keeps the identifier through the shim's launcher.
        let memoryFacts = kind.isLinux
            ? "grep -E '^(MemTotal|MemAvailable|SwapTotal|SwapFree):' /proc/meminfo | tr -s ' ' | tr '\\n' ';'; echo \" pressure: $(grep some /proc/pressure/memory 2>/dev/null)\""
            : "echo \"$(memory_pressure -Q | tail -1); swap $(sysctl -n vm.swapusage)\""
        let command = "mkdir -p \(remote) && cd \(remote) && { ( exec \(start) > bench.json 2> bench.log ) & echo $! > pid; wait $!; echo $? > status; }"
        var failures: [String] = []
        let memoryBefore = session.run(memoryFacts, timeout: 30).stdout
        var during = ""
        let lock = NSLock()
        var shimSeen: Bool?
        let sampler: PeakSampler
        if kind.isLinux {
            // The host side: the workers of this instance's render server that appear during the run.
            let listing = { [runner] in runner.run("/bin/ps", ["-axo", "pid=,ppid=,command="], timeout: 20) }
            let workersBefore = CopyManager.renderWorkersBefore(of: r.id, listing: listing())
            sampler = PeakSampler { [runner] in
                // Without the workers that were there before the run, none can be called new: nothing was observed.
                guard let workersBefore else { return nil }
                // A list that could not be read in full may lack the workers: it is no reading.
                let processes = listing()
                guard processes.ok else { return nil }
                let found = CopyManager.renderWorkers(of: r.id, in: processes.stdout)
                // Without this instance's QEMU in the process list, or without the client list, nothing was observed.
                guard found.qemu != nil else { return nil }
                let workers = found.workers.filter { !workersBefore.contains($0) }
                let clientList = runner.run("/usr/sbin/ioreg", GPUClients.command, timeout: 20)
                guard clientList.ok else { return nil }
                guard !workers.isEmpty else { return [:] }
                let clients = GPUClients.parse(clientList.stdout)
                let facts = session.run(memoryFacts, timeout: 20).stdout
                lock.lock(); if !facts.isEmpty { during = facts }; lock.unlock()
                // A new worker counts from its first sighting, also before it has a GPU client.
                return Dictionary(uniqueKeysWithValues: workers.map { ($0, clients[$0] ?? 0) })
            }
        } else {
            // The guest's own registry lists the GPU time of the tool's process.
            sampler = PeakSampler(interval: 3) {
                guard let reading = CopyManager.guestClientReading(session.run("p=$(cat \(remote)/pid 2>/dev/null); [ -n \"$p\" ] || exit 0; echo \"pid $p\"; if e=$(ps eww -o command= -p $p 2>/dev/null); then echo \"$e\" | grep -c 'DYLD_INSERT_LIBRARIES=[^ ]*LumeMetalCapabilities'; else echo unknown; fi; \(memoryFacts); ioreg \(GPUClients.command.joined(separator: " "))", timeout: 30), extraLines: 2) else { return nil }
                lock.lock(); if let seen = CopyManager.shimObserved(reading.extra[0]), shimSeen != true { shimSeen = seen }; during = reading.extra[1]; lock.unlock()
                return reading.seconds.map { [reading.pid: $0] } ?? [:]
            }
        }
        progress("running llama-bench in \(name): \(ReferenceWorkload.promptTokens) prompt tokens, \(ReferenceWorkload.generatedTokens) generated, \(ReferenceWorkload.repetitions) repetitions, \(ReferenceWorkload.delaySeconds) s rest before each test")
        sampler.start()
        let ran = session.run(command, timeout: qualifier.timeoutSeconds)
        let (peaks, readings) = sampler.stop()
        let status = session.run("cat \(remote)/status", timeout: 30).stdout
        // A run that did not end by itself has left its tool running in the guest: it is ended before anything is kept.
        var stop = GuestStop.nothingRan
        if status.isEmpty {
            stop = CopyManager.endGuestBenchmark(session, remote: remote, container: { if case .container = tool { return container }; return nil }())
            if let said = stop.failure { failures.append(said) }
        }
        if !ran.succeeded || status != "0" { failures.append("llama-bench ended with status \(status.isEmpty ? "unknown" : status)\(ran.succeeded ? "" : ": \(String(ran.output.suffix(200)))")") }
        // The tool's own output, kept as it wrote it.
        for file in ["bench.json", "bench.log"] {
            if case .exited(0, let text, _) = session.run("cat \(remote)/\(file)", timeout: 300) { try Files.write(Data(text.utf8), to: folder.appendingPathComponent(file), mode: 0o644) }
            else { failures.append("\(file) could not be read back from the guest") }
        }
        let log = Files.text(folder.appendingPathComponent("bench.log")) ?? ""
        var evidence = WorkloadEvidence.fromLog(log)
        let pid = session.run("cat \(remote)/pid", timeout: 30).stdout
        if case .container = tool { evidence.process = "llama-bench in a container of \(name), started by shell process \(pid)" } else { evidence.process = "llama-bench, process \(pid) in \(name)" }
        if kind.isLinux {
            evidence.gpuCandidates = peaks.count
            if readings == 0 {
                evidence.gpuNote = "the render-server workers of \(name)'s QEMU could not be read on this Mac while the tool ran"
            } else if peaks.count > 1 {
                // Each guest process that opens the GPU gets a worker. Which of several is the tool's cannot be told
                // from this Mac, so none is credited to it.
                evidence.gpuNote = "\(peaks.count) render-server workers of \(name)'s QEMU appeared during the run (\(peaks.keys.sorted().map(String.init).joined(separator: ", "))), so GPU work cannot be tied to the measured process"
            } else if let (worker, seconds) = peaks.first {
                evidence.gpuProcess = "render-server worker \(worker) of \(name)'s QEMU on this Mac, the only one started during the run"
                evidence.gpuSeconds = seconds
            } else {
                evidence.gpuSeconds = 0
                evidence.gpuNote = "no render-server worker of \(name)'s QEMU appeared during the run, so no GPU work on this Mac can be tied to it"
            }
        } else {
            // The shim's own line in the tool's log settles it; without that line, what the process list showed.
            // Where neither says anything it stays unknown, which is not the same as a run without the shim.
            lock.lock(); if evidence.shimLoaded != true, let shimSeen { evidence.shimLoaded = shimSeen }; lock.unlock()
            evidence.gpuProcess = "llama-bench (process \(pid) in \(name), from the guest's own GPU client list)"
            if readings == 0 { evidence.gpuNote = "the guest's GPU client list could not be read while the tool ran" }
            else if let seconds = peaks.values.max() { evidence.gpuSeconds = seconds }
            else { evidence.gpuSeconds = 0; evidence.gpuNote = "the guest lists no GPU client for the tool's process" }
        }
        let bench = (try? Data(contentsOf: folder.appendingPathComponent("bench.json"))).flatMap { try? LlamaBenchOutput.parse($0) }
        lock.lock(); let seenDuring = during; lock.unlock()
        let input = QualificationInput(path: path, taken: Stamp.iso(), hardware: hardware, guest: guest,
                                       workload: WorkloadIdentity(modelFile: (model as NSString).lastPathComponent, modelSHA256: modelDigest, tool: toolText, toolSHA256: toolDigest, toolRevision: revision, arguments: arguments),
                                       bench: bench, evidence: evidence, baseline: baseline,
                                       memory: ["before": memoryBefore, "during": seenDuring, "after": session.run(memoryFacts, timeout: 30).stdout], failures: failures)
        // The folder holds the process identifier: it goes only when nothing of the run is left in the guest.
        if stop.folderMayGo { _ = session.run("rm -rf \(remote)", timeout: 60) }
        return try qualifier.finish(id, input, folder)
    }
}

// MARK: MLX

public extension QualificationStore {
    func save(_ record: MLXRecord) throws {
        try Files.makeDirectory(folder(record.id), mode: 0o755)
        try Files.writeJSON(record, to: folder(record.id).appendingPathComponent("mlx.json"), mode: 0o644)
    }
    func mlx() -> [MLXRecord] {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        return names.compactMap { try? Files.readJSON(MLXRecord.self, from: folder($0).appendingPathComponent("mlx.json")) }.sorted { $0.taken < $1.taken }
    }
}

public extension Qualifier {
    /// `mlx_lm.benchmark` on this Mac itself. `benchmark` is that program in an environment the caller made.
    @discardableResult
    func mlxNative(benchmark: URL, model: URL) throws -> MLXRecord {
        let weights = model.appendingPathComponent(MLXWorkload.weightsFile)
        guard Files.exists(benchmark), Files.exists(weights) else { throw UTMError(.missingData, "mlx_lm.benchmark or \(MLXWorkload.weightsFile) is not where it was named", code: 2) }
        try requireNoLeftover()
        let id = QualificationStore.unique("mlx-native-\(Stamp.compact())"), folder = store.folder(id)
        try Files.makeDirectory(folder, mode: 0o755)
        progress("hashing the weights")
        let digest = try Digest.sha256(weights)
        let python = benchmark.deletingLastPathComponent().appendingPathComponent("python").path
        let runtime = runner.run(python, ["-c", "import mlx.core, mlx_lm, platform; print('mlx', mlx.core.__version__, '| mlx-lm', mlx_lm.__version__, '| python', platform.python_version())"], timeout: 120).out
        let script = "\"$1\" --model \"$2\" \"${@:4}\" > \"$3/mlx.out\" 2> \"$3/mlx.log\" & echo $! > \"$3/pid\"; wait $!; echo $? > \"$3/status\""
        let sampler = PeakSampler { [runner] in
            guard let pid = Files.text(folder.appendingPathComponent("pid")).flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { return nil }
            let listing = runner.run("/usr/sbin/ioreg", GPUClients.command, timeout: 20)
            guard listing.ok else { return nil }
            return GPUClients.parse(listing.stdout)[pid].map { [pid: $0] } ?? [:]
        }
        progress("running mlx_lm.benchmark: \(MLXWorkload.promptTokens) prompt tokens, \(MLXWorkload.generatedTokens) generated, \(MLXWorkload.trials) trials")
        sampler.start()
        let ran = runner.run("/bin/bash", ["-c", script, "bash", benchmark.path, model.path, folder.path] + MLXWorkload.arguments, timeout: timeoutSeconds)
        let (peaks, readings) = sampler.stop()
        var failures: [String] = []
        if ran.local == .timedOut, let ended = endLeftover(folder, "mlx_lm.benchmark") { failures.append(ended) }
        let status = Files.text(folder.appendingPathComponent("status"))?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ran.ok || status != "0" { failures.append("mlx_lm.benchmark ended with status \(status ?? "unknown")") }
        let pid = Files.text(folder.appendingPathComponent("pid"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
        let output = Files.text(folder.appendingPathComponent("mlx.out")).flatMap { try? MLXBenchOutput.parse($0) }
        var files: [String: String] = [:]
        for name in ["mlx.out", "mlx.log"] where Files.exists(folder.appendingPathComponent(name)) { files[name] = try Digest.sha256(folder.appendingPathComponent(name)) }
        for name in ["pid", "status"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
        let record = MLXRecord(id: id, taken: Stamp.iso(), hardware: try hostHardware(), guest: nil, weightsSHA256: digest, tool: benchmark.path, toolSHA256: try Digest.sha256(benchmark),
                               runtime: runtime, arguments: MLXWorkload.arguments, output: output, gpuProcess: "mlx_lm.benchmark (process \(pid) on this Mac)", gpuSeconds: readings == 0 ? nil : (peaks.values.max() ?? 0), files: files, failures: failures)
        try store.save(record)
        return record
    }
}

public extension CopyManager {
    /// `mlx_lm.benchmark` in a running macOS instance. The program and the model folder are already in the guest.
    @discardableResult
    func mlxBenchmark(_ name: String, benchmark: String, model: String, shim: Bool = false, qualifier: Qualifier) throws -> MLXRecord {
        try exclusively(name) {
            var r = try ready(name)
            guard r.kind == .macos else { throw UTMError(.incompatible, "MLX runs on macOS; \(name) is a \(r.kind.rawValue) guest", code: 2) }
            guard let info = try ownedMachine(r), info.status == "started", let found = reachableSession(r) else { throw UTMError(.state, "\(name) is not running; start it first") }
            let session = found.session
            if r.address != found.address { r.address = found.address; try save(r) }
            // The allocation the machine has now, from the configuration the adapter holds, not what it was created with.
            let held = try? BundleConfig(bundle: try vm.registeredBundle(r.id))
            let resources = CopyManager.guestResources(heldCores: held?.cpuCores, heldMiB: held?.memoryMiB,
                                                       reportedCores: Int(session.run("sysctl -n hw.ncpu", timeout: 30).stdout) ?? 0,
                                                       reportedMiB: Int(session.run("echo $(( $(sysctl -n hw.memsize) / 1048576 ))", timeout: 30).stdout) ?? 0)
            // The same minimum as for the reference benchmark, before anything is started or written.
            let accepted = try CopyManager.guestMemoryPreflight(name, assignedMiB: held.flatMap { $0.memoryMiB > 0 ? $0.memoryMiB : nil }, reportedMiB: resources.reportedMiB, benchmark: "mlx_lm.benchmark")
            let id = QualificationStore.unique("mlx-macos-guest-\(Stamp.compact())"), folder = qualifier.store.folder(id)
            try Files.makeDirectory(folder, mode: 0o755)
            func absolute(_ path: String) -> String { let a = session.run("realpath -- \(ShellQuote.quote(path))", timeout: 30); return a.succeeded && a.stdout.hasPrefix("/") ? a.stdout : path }
            let model = absolute(model), benchmark = absolute(benchmark)
            let weights = "\(model)/\(MLXWorkload.weightsFile)"
            qualifier.progress("hashing the weights in the guest")
            let digest = session.run("shasum -a 256 \(ShellQuote.quote(weights)) | cut -d' ' -f1", timeout: 900).stdout
            guard Names.sha256(digest) else { throw UTMError(.missingData, "\(weights) cannot be read in \(name)", code: 2) }
            let toolDigest = session.run("shasum -a 256 \(ShellQuote.quote(benchmark)) | cut -d' ' -f1", timeout: 60).stdout
            guard Names.sha256(toolDigest) else { throw UTMError(.missingData, "\(benchmark) cannot be read in \(name)", code: 2) }
            let python = ((benchmark as NSString).deletingLastPathComponent as NSString).appendingPathComponent("python")
            let runtime = session.run("\(ShellQuote.quote(python)) -c \"import mlx.core, mlx_lm, platform; print('mlx', mlx.core.__version__, '| mlx-lm', mlx_lm.__version__, '| python', platform.python_version())\"", timeout: 120).stdout
            var guest = GuestConfiguration(kind: .macos, system: session.run("echo \"macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(uname -m)\"", timeout: 30).stdout,
                                           base: r.plan?.base.id ?? URL(fileURLWithPath: r.base).deletingPathExtension().lastPathComponent, baseTreeSHA256: r.baseDigest, builderCommit: r.plan?.base.builderCommit,
                                           cpuCores: resources.cpuCores, memoryMiB: accepted, virtualization: "apple-virtualization")
            guest.shimRevision = session.run("shasum -a 256 \(ShimBuild.guestDirectory)/\(ShimBuild.library) | cut -d' ' -f1", timeout: 60).stdout
            guest.shimMode = shim ? "on" : "off"
            guest.guestSignIn = CopyManager.consoleSignIn(session.run("stat -f %Su /dev/console", timeout: 30).stdout)
            let override = runner.run("/usr/bin/defaults", ["read", "com.apple.gpusw.ParavirtualizedGraphics", "ForceUnrestrictedDeviceFeatureLevel"])
            guest.hostOverride = override.ok ? "ForceUnrestrictedDeviceFeatureLevel=\(override.out)" : "none"
            let remote = ".cache/utm-cli/qualification/\(id)"
            let start = "\(shim ? "\(ShimBuild.launcher) run " : "")\(ShellQuote.quote(benchmark)) --model \(ShellQuote.quote(model)) \(ShellQuote.join(MLXWorkload.arguments))"
            // The program is a script of the environment's Python: that interpreter is the process that works.
            let command = "mkdir -p \(remote) && cd \(remote) && { ( exec \(start) > mlx.out 2> mlx.log ) & echo $! > pid; wait $!; echo $? > status; }"
            let sampler = PeakSampler(interval: 3) {
                guard let reading = CopyManager.guestClientReading(session.run("p=$(cat \(remote)/pid 2>/dev/null); [ -n \"$p\" ] || exit 0; echo \"pid $p\"; ioreg \(GPUClients.command.joined(separator: " "))", timeout: 30), extraLines: 0) else { return nil }
                return reading.seconds.map { [reading.pid: $0] } ?? [:]
            }
            qualifier.progress("running mlx_lm.benchmark in \(name): \(MLXWorkload.promptTokens) prompt tokens, \(MLXWorkload.generatedTokens) generated, \(MLXWorkload.trials) trials")
            sampler.start()
            let ran = session.run(command, timeout: qualifier.timeoutSeconds)
            let (peaks, readings) = sampler.stop()
            var failures: [String] = []
            let status = session.run("cat \(remote)/status", timeout: 30).stdout
            var stop = GuestStop.nothingRan
            if status.isEmpty { stop = CopyManager.endGuestBenchmark(session, remote: remote, container: nil); if let said = stop.failure { failures.append(said) } }
            if !ran.succeeded || status != "0" { failures.append("mlx_lm.benchmark ended with status \(status.isEmpty ? "unknown" : status)") }
            var files: [String: String] = [:]
            for file in ["mlx.out", "mlx.log"] {
                if case .exited(0, let text, _) = session.run("cat \(remote)/\(file)", timeout: 300) {
                    try Files.write(Data(text.utf8), to: folder.appendingPathComponent(file), mode: 0o644); files[file] = Digest.sha256(Data(text.utf8))
                } else { failures.append("\(file) could not be read back from the guest") }
            }
            let pid = session.run("cat \(remote)/pid", timeout: 30).stdout
            if stop.folderMayGo { _ = session.run("rm -rf \(remote)", timeout: 60) }
            let record = MLXRecord(id: id, taken: Stamp.iso(), hardware: try qualifier.hostHardware(utmVersion: try? vm.version()), guest: guest, weightsSHA256: digest, tool: benchmark, toolSHA256: toolDigest,
                                   runtime: runtime, arguments: MLXWorkload.arguments, output: Files.text(folder.appendingPathComponent("mlx.out")).flatMap { try? MLXBenchOutput.parse($0) },
                                   gpuProcess: "mlx_lm.benchmark (process \(pid) in \(name), from the guest's own GPU client list)", gpuSeconds: readings == 0 ? nil : (peaks.values.max() ?? 0), files: files, failures: failures)
            try qualifier.store.save(record)
            return record
        }
    }
}
