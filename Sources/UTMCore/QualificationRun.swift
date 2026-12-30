import Foundation

// Running the reference benchmark and keeping what it gave. The rules that judge a run are in Qualification.swift
// and need nothing from this file.

/// The records of this Mac, under `qualification/` of the data root: one folder for each run, holding the
/// record and the tool's own output.
public struct QualificationStore {
    public let directory: URL
    public init(_ data: DataRoot) { directory = data.root.appendingPathComponent("qualification") }
    public func folder(_ id: String) -> URL { directory.appendingPathComponent(id) }
    public static func identifier(_ path: QualificationPath, _ date: Date = Date()) -> String { "\(path.rawValue)-\(Stamp.compact(date))" }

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
    /// The native Metal run a guest is compared with: the latest one.
    public func baseline() -> NativeBaseline? {
        guard let r = latest()[.nativeMetal], let pp = r.input.bench?.promptTest?.averageRate, let tg = r.input.bench?.generationTest?.averageRate else { return nil }
        let again = Qualification.evaluate(r.input)
        return NativeBaseline(record: r.id, hardware: r.input.hardware, modelSHA256: r.input.workload.modelSHA256, promptRate: pp, generationRate: tg,
                              gpuVerified: again.gpu.status == "verified" && Qualification.mismatches(r.input).isEmpty)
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
/// each key. A process that is gone at the end still counts with what it had reached.
final class PeakSampler {
    private let read: () -> [Int: Double]
    private var peaks: [Int: Double] = [:]
    private let lock = NSLock()
    private var running = false
    private let finished = DispatchSemaphore(value: 0)
    let interval: TimeInterval
    init(interval: TimeInterval = 1, read: @escaping () -> [Int: Double]) { self.interval = interval; self.read = read }
    func start() {
        running = true
        DispatchQueue.global().async { [self] in
            var go = true
            while go {
                let now = read()
                lock.lock(); for (k, v) in now { peaks[k] = max(peaks[k] ?? 0, v) }; go = running; lock.unlock()
                if go { Thread.sleep(forTimeInterval: interval) }
            }
            finished.signal()
        }
    }
    func stop() -> [Int: Double] {
        lock.lock(); running = false; lock.unlock()
        finished.wait()
        return peaks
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
    public init(runner: CommandRunner, data: DataRoot) { self.runner = runner; self.store = QualificationStore(data) }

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
        let path: QualificationPath = cpu ? .nativeCPU : .nativeMetal
        let id = QualificationStore.identifier(path), folder = store.folder(id)
        try Files.makeDirectory(folder, mode: 0o755)
        let hardware = try hostHardware()
        progress("hashing the model")
        let modelDigest = try Digest.sha256(model)
        let toolDigest = try Digest.sha256(tool)
        let version = runner.run(tool.path, ["--version"], timeout: 60)
        let revision = (version.stdout + version.stderr).split(separator: "\n").first { $0.hasPrefix("version:") }.map(String.init) ?? "unknown"
        let arguments = ReferenceWorkload.arguments(gpuLayers: cpu ? 0 : ReferenceWorkload.gpuLayers)
        // The tool runs in the background of one shell so that its process identifier is known while it runs.
        let script = "\"$1\" -m \"$2\" \"${@:4}\" > \"$3/bench.json\" 2> \"$3/bench.log\" & echo $! > \"$3/pid\"; wait $!; echo $? > \"$3/status\""
        let sampler = PeakSampler { [runner] in
            guard let pid = Files.text(folder.appendingPathComponent("pid")).flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { return [:] }
            let clients = GPUClients.parse(runner.run("/usr/sbin/ioreg", GPUClients.command, timeout: 20).stdout)
            return clients[pid].map { [pid: $0] } ?? [:]
        }
        progress("running llama-bench: \(ReferenceWorkload.promptTokens) prompt tokens, \(ReferenceWorkload.generatedTokens) generated, \(ReferenceWorkload.repetitions) repetitions, \(ReferenceWorkload.delaySeconds) s rest before each test")
        let memoryBefore = hostMemory()
        sampler.start()
        let ran = runner.run("/bin/bash", ["-c", script, "bash", tool.path, model.path, folder.path] + arguments, timeout: 3600)
        let peaks = sampler.stop()
        var failures: [String] = []
        let status = Files.text(folder.appendingPathComponent("status"))?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ran.ok || status != "0" { failures.append("llama-bench ended with status \(status ?? "unknown")") }
        let log = Files.text(folder.appendingPathComponent("bench.log")) ?? ""
        var evidence = WorkloadEvidence.fromLog(log)
        let pid = Files.text(folder.appendingPathComponent("pid"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
        evidence.process = "llama-bench, process \(pid) on this Mac"
        evidence.gpuProcess = "llama-bench (process \(pid))"
        if let seconds = peaks.values.max() { evidence.gpuSeconds = seconds }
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
        let id = QualificationStore.identifier(path), folder = qualifier.store.folder(id)
        try Files.makeDirectory(folder, mode: 0o755)
        let hardware = try qualifier.hostHardware(utmVersion: try? vm.version())
        let progress = qualifier.progress

        // The guest as it is now.
        let system = session.run(kind.isLinux ? ". /etc/os-release; echo \"$PRETTY_NAME, kernel $(uname -r), $(uname -m)\"" : "echo \"macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(uname -m)\"", timeout: 30).stdout
        let memoryMiB = Int(session.run(kind.isLinux ? "awk '/^MemTotal:/ {print int($2/1024)}' /proc/meminfo" : "echo $(( $(sysctl -n hw.memsize) / 1048576 ))", timeout: 30).stdout) ?? 0
        let cores = Int(session.run(kind.isLinux ? "nproc" : "sysctl -n hw.ncpu", timeout: 30).stdout) ?? 0
        var guest = GuestConfiguration(kind: kind, system: system, base: r.plan?.base.id ?? URL(fileURLWithPath: r.base).deletingPathExtension().lastPathComponent, baseTreeSHA256: r.baseDigest,
                                       builderCommit: r.plan?.base.builderCommit, cpuCores: r.plan?.resources.cpuCores ?? cores,
                                       // What the plan assigned; the guest reports a little less than it was given.
                                       memoryMiB: r.plan?.resources.memoryMiB ?? memoryMiB, virtualization: kind.isLinux ? "qemu-hvf" : "apple-virtualization")
        if kind == .macos {
            guest.shimRevision = session.run("shasum -a 256 \(ShimBuild.guestDirectory)/\(ShimBuild.library) | cut -d' ' -f1", timeout: 60).stdout
            guest.shimMode = shim && !cpu ? "on" : "off"
            guest.guestSignIn = session.run("stat -f %Su /dev/console", timeout: 30).stdout
            if guest.guestSignIn == "root" { guest.guestSignIn = "none" }
            let override = runner.run("/usr/bin/defaults", ["read", "com.apple.gpusw.ParavirtualizedGraphics", "ForceUnrestrictedDeviceFeatureLevel"])
            guest.hostOverride = override.ok ? "ForceUnrestrictedDeviceFeatureLevel=\(override.out)" : "none"
        }

        // The model and the tool, as the guest holds them.
        progress("hashing the model in the guest")
        let hash = kind.isLinux ? "sha256sum" : "shasum -a 256"
        let modelDigest = session.run("\(hash) \(ShellQuote.quote(model)) | cut -d' ' -f1", timeout: 900).stdout
        guard Names.sha256(modelDigest) else { throw UTMError(.missingData, "the model \(model) cannot be read in \(name)", code: 2) }
        let remote = ".cache/utm-cli/qualification/\(id)"
        let arguments = ReferenceWorkload.arguments(gpuLayers: cpu ? 0 : ReferenceWorkload.gpuLayers)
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
            start = "docker run --rm --device /dev/dri/renderD128 -v \(ShellQuote.quote(folder + ":/models:ro")) --entrypoint /app/llama \(ShellQuote.quote(image)) bench -m \(ShellQuote.quote("/models/" + file)) \(ShellQuote.join(arguments))"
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
        var workersBefore: Set<Int> = []
        if kind.isLinux {
            // The host side: the workers of this instance's render server that appear during the run.
            let listing = { [runner] in runner.run("/bin/ps", ["-axo", "pid=,ppid=,command="], timeout: 20).stdout }
            workersBefore = Set(CopyManager.renderWorkers(of: r.id, in: listing()).workers)
            sampler = PeakSampler { [runner] in
                let workers = CopyManager.renderWorkers(of: r.id, in: listing()).workers.filter { !workersBefore.contains($0) }
                guard !workers.isEmpty else { return [:] }
                let clients = GPUClients.parse(runner.run("/usr/sbin/ioreg", GPUClients.command, timeout: 20).stdout)
                let facts = session.run(memoryFacts, timeout: 20).stdout
                lock.lock(); if !facts.isEmpty { during = facts }; lock.unlock()
                return Dictionary(uniqueKeysWithValues: workers.compactMap { w in clients[w].map { (w, $0) } })
            }
        } else {
            // The guest's own registry lists the GPU time of the tool's process.
            sampler = PeakSampler(interval: 3) {
                let out = session.run("p=$(cat \(remote)/pid 2>/dev/null); [ -n \"$p\" ] || exit 0; echo \"pid $p\"; ps eww -o command= -p $p 2>/dev/null | grep -c 'DYLD_INSERT_LIBRARIES=[^ ]*LumeMetalCapabilities'; \(memoryFacts); ioreg \(GPUClients.command.joined(separator: " "))", timeout: 30).stdout
                let lines = out.split(separator: "\n", omittingEmptySubsequences: false)
                guard lines.count > 3, lines[0].hasPrefix("pid "), let pid = Int(lines[0].dropFirst(4)) else { return [:] }
                lock.lock(); if let n = Int(lines[1]), shimSeen != true { shimSeen = n > 0 }; during = String(lines[2]); lock.unlock()
                return GPUClients.parse(out)[pid].map { [pid: $0] } ?? [:]
            }
        }
        progress("running llama-bench in \(name): \(ReferenceWorkload.promptTokens) prompt tokens, \(ReferenceWorkload.generatedTokens) generated, \(ReferenceWorkload.repetitions) repetitions, \(ReferenceWorkload.delaySeconds) s rest before each test")
        sampler.start()
        let ran = session.run(command, timeout: 3600)
        let peaks = sampler.stop()
        let status = session.run("cat \(remote)/status", timeout: 30).stdout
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
            if let (worker, seconds) = peaks.max(by: { $0.value < $1.value }) {
                evidence.gpuProcess = "render-server worker \(worker) of \(name)'s QEMU on this Mac, started during the run"
                evidence.gpuSeconds = seconds
                if peaks.count > 1 { evidence.gpuNote = "\(peaks.count) workers appeared during the run; the busiest one is counted" }
            } else {
                evidence.gpuSeconds = 0
                evidence.gpuNote = "no render-server worker of \(name)'s QEMU appeared during the run, so no GPU work on this Mac can be tied to it"
            }
        } else {
            // The shim's own line in the tool's log settles it; without that line, what the process list showed.
            lock.lock(); if evidence.shimLoaded != true { evidence.shimLoaded = shimSeen ?? false }; lock.unlock()
            evidence.gpuProcess = "llama-bench (process \(pid) in \(name), from the guest's own GPU client list)"
            if let seconds = peaks.values.max() { evidence.gpuSeconds = seconds }
            else { evidence.gpuSeconds = 0; evidence.gpuNote = "the guest lists no GPU client for the tool's process" }
        }
        let bench = (try? Data(contentsOf: folder.appendingPathComponent("bench.json"))).flatMap { try? LlamaBenchOutput.parse($0) }
        lock.lock(); let seenDuring = during; lock.unlock()
        let input = QualificationInput(path: path, taken: Stamp.iso(), hardware: hardware, guest: guest,
                                       workload: WorkloadIdentity(modelFile: (model as NSString).lastPathComponent, modelSHA256: modelDigest, tool: toolText, toolSHA256: toolDigest, toolRevision: revision, arguments: arguments),
                                       bench: bench, evidence: evidence, baseline: path.qualifies ? qualifier.store.baseline() : nil,
                                       memory: ["before": memoryBefore, "during": seenDuring, "after": session.run(memoryFacts, timeout: 30).stdout], failures: failures)
        _ = session.run("rm -rf \(remote)", timeout: 60)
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
        let id = "mlx-native-\(Stamp.compact())", folder = store.folder(id)
        try Files.makeDirectory(folder, mode: 0o755)
        progress("hashing the weights")
        let digest = try Digest.sha256(weights)
        let python = benchmark.deletingLastPathComponent().appendingPathComponent("python").path
        let runtime = runner.run(python, ["-c", "import mlx.core, mlx_lm, platform; print('mlx', mlx.core.__version__, '| mlx-lm', mlx_lm.__version__, '| python', platform.python_version())"], timeout: 120).out
        let script = "\"$1\" --model \"$2\" \"${@:4}\" > \"$3/mlx.out\" 2> \"$3/mlx.log\" & echo $! > \"$3/pid\"; wait $!; echo $? > \"$3/status\""
        let sampler = PeakSampler { [runner] in
            guard let pid = Files.text(folder.appendingPathComponent("pid")).flatMap({ Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) else { return [:] }
            return GPUClients.parse(runner.run("/usr/sbin/ioreg", GPUClients.command, timeout: 20).stdout)[pid].map { [pid: $0] } ?? [:]
        }
        progress("running mlx_lm.benchmark: \(MLXWorkload.promptTokens) prompt tokens, \(MLXWorkload.generatedTokens) generated, \(MLXWorkload.trials) trials")
        sampler.start()
        let ran = runner.run("/bin/bash", ["-c", script, "bash", benchmark.path, model.path, folder.path] + MLXWorkload.arguments, timeout: 3600)
        let peaks = sampler.stop()
        var failures: [String] = []
        let status = Files.text(folder.appendingPathComponent("status"))?.trimmingCharacters(in: .whitespacesAndNewlines)
        if !ran.ok || status != "0" { failures.append("mlx_lm.benchmark ended with status \(status ?? "unknown")") }
        let pid = Files.text(folder.appendingPathComponent("pid"))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
        let output = Files.text(folder.appendingPathComponent("mlx.out")).flatMap { try? MLXBenchOutput.parse($0) }
        var files: [String: String] = [:]
        for name in ["mlx.out", "mlx.log"] where Files.exists(folder.appendingPathComponent(name)) { files[name] = try Digest.sha256(folder.appendingPathComponent(name)) }
        for name in ["pid", "status"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
        let record = MLXRecord(id: id, taken: Stamp.iso(), hardware: try hostHardware(), guest: nil, weightsSHA256: digest, tool: benchmark.path, toolSHA256: try Digest.sha256(benchmark),
                               runtime: runtime, arguments: MLXWorkload.arguments, output: output, gpuProcess: "mlx_lm.benchmark (process \(pid) on this Mac)", gpuSeconds: peaks.values.max(), files: files, failures: failures)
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
            let id = "mlx-macos-guest-\(Stamp.compact())", folder = qualifier.store.folder(id)
            try Files.makeDirectory(folder, mode: 0o755)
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
                                           cpuCores: r.plan?.resources.cpuCores ?? 0, memoryMiB: r.plan?.resources.memoryMiB ?? 0, virtualization: "apple-virtualization")
            guest.shimRevision = session.run("shasum -a 256 \(ShimBuild.guestDirectory)/\(ShimBuild.library) | cut -d' ' -f1", timeout: 60).stdout
            guest.shimMode = shim ? "on" : "off"
            guest.guestSignIn = session.run("stat -f %Su /dev/console", timeout: 30).stdout
            let override = runner.run("/usr/bin/defaults", ["read", "com.apple.gpusw.ParavirtualizedGraphics", "ForceUnrestrictedDeviceFeatureLevel"])
            guest.hostOverride = override.ok ? "ForceUnrestrictedDeviceFeatureLevel=\(override.out)" : "none"
            let remote = ".cache/utm-cli/qualification/\(id)"
            let start = "\(shim ? "\(ShimBuild.launcher) run " : "")\(ShellQuote.quote(benchmark)) --model \(ShellQuote.quote(model)) \(ShellQuote.join(MLXWorkload.arguments))"
            // The program is a script of the environment's Python: that interpreter is the process that works.
            let command = "mkdir -p \(remote) && cd \(remote) && { ( exec \(start) > mlx.out 2> mlx.log ) & echo $! > pid; wait $!; echo $? > status; }"
            let sampler = PeakSampler(interval: 3) {
                let out = session.run("p=$(cat \(remote)/pid 2>/dev/null); [ -n \"$p\" ] || exit 0; echo \"pid $p\"; ioreg \(GPUClients.command.joined(separator: " "))", timeout: 30).stdout
                guard let first = out.split(separator: "\n").first, first.hasPrefix("pid "), let pid = Int(first.dropFirst(4)) else { return [:] }
                return GPUClients.parse(out)[pid].map { [pid: $0] } ?? [:]
            }
            qualifier.progress("running mlx_lm.benchmark in \(name): \(MLXWorkload.promptTokens) prompt tokens, \(MLXWorkload.generatedTokens) generated, \(MLXWorkload.trials) trials")
            sampler.start()
            let ran = session.run(command, timeout: 3600)
            let peaks = sampler.stop()
            var failures: [String] = []
            let status = session.run("cat \(remote)/status", timeout: 30).stdout
            if !ran.succeeded || status != "0" { failures.append("mlx_lm.benchmark ended with status \(status.isEmpty ? "unknown" : status)") }
            var files: [String: String] = [:]
            for file in ["mlx.out", "mlx.log"] {
                if case .exited(0, let text, _) = session.run("cat \(remote)/\(file)", timeout: 300) {
                    try Files.write(Data(text.utf8), to: folder.appendingPathComponent(file), mode: 0o644); files[file] = Digest.sha256(Data(text.utf8))
                } else { failures.append("\(file) could not be read back from the guest") }
            }
            let pid = session.run("cat \(remote)/pid", timeout: 30).stdout
            _ = session.run("rm -rf \(remote)", timeout: 60)
            let record = MLXRecord(id: id, taken: Stamp.iso(), hardware: try qualifier.hostHardware(utmVersion: try? vm.version()), guest: guest, weightsSHA256: digest, tool: benchmark, toolSHA256: toolDigest,
                                   runtime: runtime, arguments: MLXWorkload.arguments, output: Files.text(folder.appendingPathComponent("mlx.out")).flatMap { try? MLXBenchOutput.parse($0) },
                                   gpuProcess: "mlx_lm.benchmark (process \(pid) in \(name), from the guest's own GPU client list)", gpuSeconds: peaks.values.max(), files: files, failures: failures)
            try qualifier.store.save(record)
            return record
        }
    }
}
