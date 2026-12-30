import Foundation

// Local hardware qualification: what was measured with the reference benchmark, on which configuration, and
// what follows from it by fixed rules. Everything in this file is a calculation on recorded values: it runs no
// program, reads no file and asks no network service, so a library consumer can evaluate a record by itself.
// Admission, ranking and certification are the consumer's business and are not here.

/// One way a workload reaches the Mac's GPU, or a control that deliberately does not.
public enum QualificationPath: String, Codable, CaseIterable, Sendable {
    case nativeMetal = "native-metal"
    case macosGuestMetalShim = "macos-guest-metal-shim"
    case ubuntuGuestVenus = "ubuntu-guest-vulkan-venus"
    case debianGuestVenus = "debian-guest-vulkan-venus"
    // Diagnostic controls: measured and reported, never a qualification.
    case nativeCPU = "native-cpu"
    case macosGuestStockMetal = "macos-guest-stock-metal"
    case macosGuestCPU = "macos-guest-cpu"
    case ubuntuGuestCPU = "ubuntu-guest-cpu"
    case debianGuestCPU = "debian-guest-cpu"

    /// The four paths whose reference benchmark can qualify a configuration.
    public static let qualifying: [QualificationPath] = [.nativeMetal, .macosGuestMetalShim, .ubuntuGuestVenus, .debianGuestVenus]
    public var qualifies: Bool { QualificationPath.qualifying.contains(self) }
    public var guest: GuestKind? {
        switch self {
        case .nativeMetal, .nativeCPU: return nil
        case .macosGuestMetalShim, .macosGuestStockMetal, .macosGuestCPU: return .macos
        case .ubuntuGuestVenus, .ubuntuGuestCPU: return .ubuntu
        case .debianGuestVenus, .debianGuestCPU: return .debian
        }
    }
    /// The backend a run on this path must be seen to use.
    public var expectedBackend: String {
        switch self {
        case .nativeMetal, .macosGuestStockMetal: return ObservedBackend.metal
        case .macosGuestMetalShim: return ObservedBackend.metalShim
        case .ubuntuGuestVenus, .debianGuestVenus: return ObservedBackend.vulkanVenus
        case .nativeCPU, .macosGuestCPU, .ubuntuGuestCPU, .debianGuestCPU: return ObservedBackend.cpu
        }
    }
    /// The path a guest of this kind is measured on, with the shim or the GPU layers as the caller says.
    public static func guest(_ kind: GuestKind, shim: Bool = true, cpu: Bool = false) -> QualificationPath {
        switch kind {
        case .macos: return cpu ? .macosGuestCPU : (shim ? .macosGuestMetalShim : .macosGuestStockMetal)
        case .ubuntu: return cpu ? .ubuntuGuestCPU : .ubuntuGuestVenus
        case .debian: return cpu ? .debianGuestCPU : .debianGuestVenus
        }
    }
}

public enum QualificationGrade: String, Codable, Sendable {
    case pass, warning, fail, unverified
    /// The worse of two grades. Unverified is not a performance grade and is decided apart from this.
    static func worse(_ a: QualificationGrade, _ b: QualificationGrade) -> QualificationGrade {
        let order: [QualificationGrade] = [.pass, .warning, .fail]
        return (order.firstIndex(of: a) ?? 0) >= (order.firstIndex(of: b) ?? 0) ? a : b
    }
}

/// The reference benchmark: one model, one tool, two tests.
public enum ReferenceWorkload {
    public static let modelFile = "Llama-2-7B-Q4_0.gguf"
    public static let modelSHA256 = "1f85eb184e6a4e531e1419fe1a9c43dd4914ebadf4452c6b1f2cc829679fe8f4"
    public static let modelSource = "https://huggingface.co/ggml-org/Llama-2-7B-GGUF/tree/89336df15f5c87d43a345a4830e4b6a97a0001b4"
    public static let quantization = "Q4_0"
    public static let promptTokens = 512, generatedTokens = 128, repetitions = 5
    /// The method of the developers' discussion: every layer offered to the GPU, 30 s of rest before each test.
    public static let gpuLayers = 99, delaySeconds = 30
    /// What is handed to llama-bench after the model. The warm-up is the tool's default and stays on.
    /// A CPU control places no layer on the GPU and names no device: with a device, the tool still hands single
    /// operations to the GPU, which is not a CPU-only run.
    public static func arguments(cpu: Bool = false) -> [String] {
        ["-p", "\(promptTokens)", "-n", "\(generatedTokens)", "-r", "\(repetitions)", "-ngl", cpu ? "0" : "\(gpuLayers)"] + (cpu ? ["-dev", "none"] : []) + ["--delay", "\(delaySeconds)", "-o", "json", "-v"]
    }
    /// A guest is never measured with less memory than this.
    public static let minimumGuestMemoryMiB = 8192
}

/// The thresholds of the first version. A ratio is `100 × measured / baseline`, compared before any rounding.
public enum QualificationThresholds {
    /// Native Metal against the developers' reference: at least this passes, each metric by itself.
    public static let nativePass = 90.0
    /// From here up to `nativePass` is a warning; below is a failure.
    public static let nativeWarning = 80.0
    /// A guest against native Metal measured on the same Mac: (prompt processing, generation).
    public static func guestMinimum(_ path: QualificationPath) -> (pp: Double, tg: Double)? {
        switch path {
        case .macosGuestMetalShim: return (80, 80)
        case .ubuntuGuestVenus, .debianGuestVenus: return (60, 80)
        default: return nil
        }
    }
    /// The model's weights must be seen in buffers of the GPU device: at least this share of the file's size.
    public static let deviceBufferShare = 0.9
    /// The measured process, or the host process that does its GPU work, must have spent at least this share of
    /// the measured time on the GPU. Measured on the tested Mac: 0.0 for a CPU run, 0.6 and more for each GPU path.
    public static let gpuTimeShare = 0.25
    /// A CPU control is one only while the measured process spent less than this share of the measured time on the GPU.
    public static let cpuControlGPUShare = 0.05
}

// MARK: what was measured

/// The Mac itself. Two records are of the same Mac when chip, GPU cores, memory and model agree.
public struct HostHardware: Codable, Equatable, Sendable {
    public var chip: String                 // "M4", "M4 Pro": the name of the developers' table
    public var gpuCores: Int
    public var cpuCores: Int
    public var memoryGiB: Int
    public var model: String                // the Mac's model identifier, such as Mac16,1
    public var hostOS: String               // "macOS 27.3 (26C62)"
    public var utmVersion: String?          // the stock application, where a guest is measured
    public init(chip: String, gpuCores: Int, cpuCores: Int, memoryGiB: Int, model: String, hostOS: String, utmVersion: String? = nil) {
        self.chip = chip; self.gpuCores = gpuCores; self.cpuCores = cpuCores; self.memoryGiB = memoryGiB; self.model = model; self.hostOS = hostOS; self.utmVersion = utmVersion
    }
    public func sameMac(_ other: HostHardware) -> Bool {
        chip == other.chip && gpuCores == other.gpuCores && cpuCores == other.cpuCores && memoryGiB == other.memoryGiB && model == other.model
    }
    /// "Apple M4 Pro" as the system names the chip, "M4 Pro" as the table does.
    public static func tableName(_ chip: String) -> String {
        let t = chip.trimmingCharacters(in: .whitespaces)
        return t.hasPrefix("Apple ") ? String(t.dropFirst("Apple ".count)) : t
    }
}

/// The guest a run was made in. The application of the instance, if it has one, is not part of this.
public struct GuestConfiguration: Codable, Equatable, Sendable {
    public var kind: GuestKind
    public var system: String               // what the guest says it runs
    public var base: String                 // the base's name
    public var baseTreeSHA256: String
    public var builderCommit: String?       // the builder that made the base, where its record says so
    public var cpuCores: Int
    public var memoryMiB: Int
    public var virtualization: String       // "qemu-hvf" or "apple-virtualization"
    // Recorded apart from each other, and apart from the identity above:
    public var shimRevision: String?        // macOS: the digest of the capability shim library in the guest
    public var shimMode: String?            // macOS: "on" or "off" for the measured process
    public var hostOverride: String?        // a host-side setting that changes what the guest's GPU offers; "none" when there is none
    public var guestSignIn: String?         // macOS: who is signed in at the guest's console, or "none"
    public init(kind: GuestKind, system: String, base: String, baseTreeSHA256: String, builderCommit: String? = nil, cpuCores: Int, memoryMiB: Int, virtualization: String,
                shimRevision: String? = nil, shimMode: String? = nil, hostOverride: String? = nil, guestSignIn: String? = nil) {
        self.kind = kind; self.system = system; self.base = base; self.baseTreeSHA256 = baseTreeSHA256; self.builderCommit = builderCommit
        self.cpuCores = cpuCores; self.memoryMiB = memoryMiB; self.virtualization = virtualization
        self.shimRevision = shimRevision; self.shimMode = shimMode; self.hostOverride = hostOverride; self.guestSignIn = guestSignIn
    }
}

/// The tool and the model of one run.
public struct WorkloadIdentity: Codable, Equatable, Sendable {
    public var modelFile: String
    public var modelSHA256: String
    public var tool: String                 // how the tool was started: a path, or a container image and its entry
    public var toolSHA256: String           // of the program file that was run
    public var toolRevision: String         // what the tool says about its own build
    public var arguments: [String]          // after the model
    public init(modelFile: String, modelSHA256: String, tool: String, toolSHA256: String, toolRevision: String, arguments: [String]) {
        self.modelFile = modelFile; self.modelSHA256 = modelSHA256; self.tool = tool; self.toolSHA256 = toolSHA256; self.toolRevision = toolRevision; self.arguments = arguments
    }
}

/// What llama-bench printed with `-o json`: one object for each test, kept as the tool wrote it.
public struct LlamaBenchOutput: Codable, Equatable, Sendable {
    public struct Test: Codable, Equatable, Sendable {
        public let promptTokens: Int, generatedTokens: Int
        public let averageRate: Double, deviation: Double      // tokens per second, as the tool calculated them
        public let rates: [Double]                             // one for each repetition
        public let nanoseconds: [Double]
        public let taken: String
        public var seconds: Double { nanoseconds.reduce(0, +) / 1e9 }
    }
    public let buildCommit: String
    public let buildNumber: Int
    public let backends: String             // what the build can use, such as "MTL,BLAS" or "Vulkan"
    public let gpuInfo: String, cpuInfo: String
    public let modelType: String            // "llama 7B Q4_0"
    public let modelSize: Int               // bytes of the weights
    public let gpuLayers: Int               // as asked for
    public let settings: [String: String]   // every other setting of the first test, as text
    public let tests: [Test]

    public var promptTest: Test? { tests.first { $0.promptTokens > 0 && $0.generatedTokens == 0 } }
    public var generationTest: Test? { tests.first { $0.promptTokens == 0 && $0.generatedTokens > 0 } }

    public static func parse(_ data: Data) throws -> LlamaBenchOutput {
        guard let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]], let first = entries.first else {
            throw UTMError(.invalidInput, "llama-bench did not print a JSON list of tests")
        }
        func text(_ v: Any?) -> String {
            switch v {
            case let s as String: return s
            case let n as NSNumber: return CFGetTypeID(n) == CFBooleanGetTypeID() ? (n.boolValue ? "true" : "false") : n.stringValue
            default: return ""
            }
        }
        func number(_ e: [String: Any], _ key: String) throws -> Double {
            guard let n = e[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { throw UTMError(.invalidInput, "a test of llama-bench has no number \"\(key)\"") }
            return n.doubleValue
        }
        // A count as the tool wrote it: a whole number that an Int holds. Anything else is not a count.
        func whole(_ e: [String: Any], _ key: String) throws -> Int {
            guard let n = Int(exactly: try number(e, key)) else { throw UTMError(.invalidInput, "\"\(key)\" of a llama-bench test is not a whole number") }
            return n
        }
        let perTest: Set<String> = ["n_prompt", "n_gen", "avg_ts", "stddev_ts", "avg_ns", "stddev_ns", "samples_ts", "samples_ns", "test_time"]
        let named: Set<String> = ["build_commit", "build_number", "backends", "gpu_info", "cpu_info", "model_type", "model_size", "n_gpu_layers"]
        var settings: [String: String] = [:]
        for (k, v) in first where !perTest.contains(k) && !named.contains(k) { settings[k] = text(v) }
        let tests = try entries.map { e -> Test in
            guard let rates = e["samples_ts"] as? [NSNumber], let ns = e["samples_ns"] as? [NSNumber] else { throw UTMError(.invalidInput, "a test of llama-bench has no samples") }
            return Test(promptTokens: try whole(e, "n_prompt"), generatedTokens: try whole(e, "n_gen"), averageRate: try number(e, "avg_ts"),
                        deviation: try number(e, "stddev_ts"), rates: rates.map(\.doubleValue), nanoseconds: ns.map(\.doubleValue), taken: text(e["test_time"]))
        }
        return LlamaBenchOutput(buildCommit: text(first["build_commit"]), buildNumber: try whole(first, "build_number"), backends: text(first["backends"]),
                                gpuInfo: text(first["gpu_info"]), cpuInfo: text(first["cpu_info"]), modelType: text(first["model_type"]),
                                modelSize: try whole(first, "model_size"), gpuLayers: try whole(first, "n_gpu_layers"), settings: settings, tests: tests)
    }
}

/// What was seen about the measured process, apart from its speed.
public struct WorkloadEvidence: Codable, Equatable, Sendable {
    public var layersOnGPU: Int?            // "offloaded 33/33 layers to GPU"
    public var layersTotal: Int?
    public var device: String?              // the line that names the device the tool uses
    public var deviceBufferMiB: Double?     // the model's weights in buffers of a GPU device
    public var otherBufferMiB: Double?      // and in buffers of anything else
    public var lines: [String]              // the tool's own lines these were read from
    public var shimLoaded: Bool?            // macOS guest: whether the measured process ran with the capability shim
    public var process: String?             // which process was measured
    public var gpuProcess: String?          // the process on the Mac whose GPU time was read: the tool itself, or the VM's
    public var gpuSeconds: Double?          // GPU time that process accumulated from the tool's start to its end
    public var gpuNote: String?             // why the GPU time is missing, where a reason is known
    public var gpuCandidates: Int?          // how many processes the GPU time could belong to; more than one is no answer
    public init(layersOnGPU: Int? = nil, layersTotal: Int? = nil, device: String? = nil, deviceBufferMiB: Double? = nil, otherBufferMiB: Double? = nil, lines: [String] = [],
                shimLoaded: Bool? = nil, process: String? = nil, gpuProcess: String? = nil, gpuSeconds: Double? = nil, gpuNote: String? = nil, gpuCandidates: Int? = nil) {
        self.layersOnGPU = layersOnGPU; self.layersTotal = layersTotal; self.device = device; self.deviceBufferMiB = deviceBufferMiB; self.otherBufferMiB = otherBufferMiB
        self.lines = lines; self.shimLoaded = shimLoaded; self.process = process; self.gpuProcess = gpuProcess; self.gpuSeconds = gpuSeconds; self.gpuNote = gpuNote; self.gpuCandidates = gpuCandidates
    }

    /// Reads the tool's own log (`-v`, standard error): where it placed the layers, which device it names and
    /// where the weights are. The last placement counts, and the buffers listed right after it.
    public static func fromLog(_ log: String) -> WorkloadEvidence {
        var e = WorkloadEvidence()
        let lines = log.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        func groups(_ pattern: String, _ line: String) -> [String]? {
            guard let re = try? NSRegularExpression(pattern: pattern), let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
            return (1..<m.numberOfRanges).compactMap { Range(m.range(at: $0), in: line).map { String(line[$0]) } }
        }
        if let at = lines.lastIndex(where: { groups("offloaded ([0-9]+)/([0-9]+) layers", $0) != nil }), let g = groups("offloaded ([0-9]+)/([0-9]+) layers", lines[at]) {
            e.layersOnGPU = Int(g[0]); e.layersTotal = Int(g[1]); e.lines.append(lines[at].trimmingCharacters(in: .whitespaces))
            var device = 0.0, other = 0.0, seen = false
            for line in lines[(at + 1)...] {
                guard let b = groups("^\\s*load_tensors:\\s+(\\S+) model buffer size =\\s*([0-9.]+) MiB", line), let size = Double(b[1]) else { if seen { break } else { continue } }
                seen = true
                // "MTL0", "MTL0_Mapped", "Vulkan0" are the device; "CPU", "CPU_Mapped", "Vulkan_Host" are the host's memory.
                if b[0].range(of: "^(MTL|Vulkan)[0-9]+(_Mapped)?$", options: .regularExpression) != nil { device += size } else { other += size }
                e.lines.append(line.trimmingCharacters(in: .whitespaces))
            }
            if seen { e.deviceBufferMiB = device; e.otherBufferMiB = other }
        }
        // The capability shim announces itself in the log of the process it is loaded into. The launcher's own
        // probe writes the same line under its own name first; that one says nothing about the tool.
        if let line = lines.last(where: { $0.contains("[LumeMetalCapabilities] Enabled for ") && !$0.contains("Enabled for metal-capabilities") }) {
            e.shimLoaded = true; e.lines.append(line.trimmingCharacters(in: .whitespaces))
        }
        if let line = lines.last(where: { $0.contains("using device ") }) {
            e.device = line.trimmingCharacters(in: .whitespaces); e.lines.append(e.device!)
        }
        return e
    }
}

/// The memory bandwidth of each Apple Silicon variant, in GB/s, by chip and GPU core count: the manufacturer's
/// figures, as the developers' table also lists them. A reference row counts for a Mac only when it carries this
/// Mac's bandwidth; a variant that is not here cannot be checked and stays unverified.
public enum AppleSilicon {
    static let bandwidth: [String: [Int: Double]] = [
        "M1": [7: 68, 8: 68], "M1 Pro": [14: 200, 16: 200], "M1 Max": [24: 400, 32: 400], "M1 Ultra": [48: 800, 64: 800],
        "M2": [8: 100, 10: 100], "M2 Pro": [16: 200, 19: 200], "M2 Max": [30: 400, 38: 400], "M2 Ultra": [60: 800, 76: 800],
        "M3": [8: 100, 10: 100], "M3 Pro": [14: 150, 18: 150], "M3 Max": [30: 300, 40: 400], "M3 Ultra": [60: 800, 80: 800],
        "M4": [8: 120, 10: 120], "M4 Pro": [16: 273, 20: 273], "M4 Max": [32: 410, 40: 546], "M4 Ultra": [64: 820, 80: 1092],
        "M5": [8: 154, 10: 154], "M5 Pro": [16: 307, 20: 307], "M5 Max": [32: 460, 40: 614], "M5 Ultra": [64: 1228, 80: 1228],
        "M6": [8: 154, 12: 170],
    ]
    public static func bandwidthGBs(chip: String, gpuCores: Int) -> Double? { bandwidth[chip]?[gpuCores] }
    /// A bandwidth as it is stored: a whole number without a fraction, any other figure in full, so that two
    /// figures that differ never read the same.
    public static func text(_ gbs: Double) -> String { gbs.isFinite && gbs == gbs.rounded() && abs(gbs) < 1e15 ? String(format: "%.0f", gbs) : "\(gbs)" }
}

// MARK: the developers' reference

/// One row of the developers' table.
public struct ReferenceRow: Codable, Equatable, Sendable {
    public let chip: String
    public let bandwidthGBs: Double?
    public let gpuCores: Int
    public let promptRate: Double?, generationRate: Double?     // Q4_0, tokens per second
    public let revision: String?
    public let marker: String?
}

/// Where reference rates were read.
public struct ReferenceSource: Codable, Equatable, Sendable {
    public static let originalURL = "https://github.com/ggml-org/llama.cpp/discussions/4167"
    public static let originalAPI = "https://api.github.com/repos/ggml-org/llama.cpp/discussions/4167"
    public let kind: String                 // "original" or "snapshot"
    public let location: String             // the address or file that was read
    public let read: String                 // when
    public let bodySHA256: String
    public let dated: String?               // original: its last change; snapshot: its capture date
    public init(kind: String, location: String, read: String, bodySHA256: String, dated: String?) {
        self.kind = kind; self.location = location; self.read = read; self.bodySHA256 = bodySHA256; self.dated = dated
    }
}

/// What an attempt to read one source gave.
public enum ReferenceReading: Equatable {
    case available(ReferenceSource, body: String)
    case unavailable(String)
}

public enum ReferenceTable {
    static func cells(_ line: String) -> [String] { line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) } }
    static func number(_ s: String) -> Double? { s.isEmpty ? nil : Double(s) }

    /// The summary table of the opening post: a header that names the Q4_0 columns, then rows that begin with a
    /// marker and the chip, "✅ M4 [^4] | 120 | 10 | … | 221.29 | 24.11 | 8e672ef". A row may end early.
    /// nil: the text has no such table.
    public static func parseOriginal(_ body: String) -> [ReferenceRow]? {
        // The post is served with carriage returns at its line ends.
        let lines = body.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let head = lines.firstIndex(where: { $0.contains("Q4_0 PP") && $0.contains("Q4_0 TG") && $0.contains("GPU") && $0.contains("commit") }) else { return nil }
        let header = cells(lines[head])
        guard let bw = header.firstIndex(where: { $0.hasPrefix("BW") }), let cores = header.firstIndex(where: { $0.hasPrefix("GPU") }),
              let pp = header.firstIndex(where: { $0.hasPrefix("Q4_0 PP") }), let tg = header.firstIndex(where: { $0.hasPrefix("Q4_0 TG") }),
              let commit = header.firstIndex(of: "commit") else { return nil }
        guard let re = try? NSRegularExpression(pattern: "^(\\S+)\\s+(M[0-9]+(?: (?:Pro|Max|Ultra))?)(?:\\s+\\[\\^[0-9]+\\])?$") else { return nil }
        var rows: [ReferenceRow] = []
        for line in lines[(head + 1)...] {
            let c = cells(line)
            // The table ends at the first line that is neither a row nor a separator.
            if c.count < 2 { if line.trimmingCharacters(in: .whitespaces).isEmpty || line.hasPrefix("||") { continue }; if !rows.isEmpty { break } else { continue } }
            guard let m = re.firstMatch(in: c[0], range: NSRange(c[0].startIndex..., in: c[0])), let marker = Range(m.range(at: 1), in: c[0]), let chip = Range(m.range(at: 2), in: c[0]) else {
                if c.allSatisfy({ $0.allSatisfy { $0 == "-" } }) { continue }
                if !rows.isEmpty { break } else { continue }
            }
            func cell(_ i: Int) -> String { i < c.count ? c[i] : "" }
            guard let n = Int(cell(cores)) else { continue }
            rows.append(ReferenceRow(chip: String(c[0][chip]), bandwidthGBs: number(cell(bw)), gpuCores: n, promptRate: number(cell(pp)), generationRate: number(cell(tg)),
                                     revision: cell(commit).isEmpty ? nil : cell(commit), marker: String(c[0][marker])))
        }
        return rows.isEmpty ? nil : rows
    }

    /// A Markdown snapshot of that table: "| Chip | GB/s | GPU cores | … | Q4_0 PP | Q4_0 TG | Revision | Marker |".
    /// It counts only when it says when it was captured and links the original. nil: it is not such a snapshot.
    public static func parseSnapshot(_ text: String) -> (rows: [ReferenceRow], captured: String)? {
        guard text.contains(ReferenceSource.originalURL),
              let re = try? NSRegularExpression(pattern: "opening post on ([0-9]{4}-[0-9]{2}-[0-9]{2})"),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), let date = Range(m.range(at: 1), in: text) else { return nil }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let head = lines.firstIndex(where: { $0.contains("| Chip |") && $0.contains("Q4_0 PP") && $0.contains("Q4_0 TG") }) else { return nil }
        let header = cells(lines[head])
        guard let chip = header.firstIndex(of: "Chip"), let bw = header.firstIndex(of: "GB/s"), let cores = header.firstIndex(of: "GPU cores"),
              let pp = header.firstIndex(of: "Q4_0 PP"), let tg = header.firstIndex(of: "Q4_0 TG") else { return nil }
        let revision = header.firstIndex(of: "Revision"), marker = header.firstIndex(of: "Marker")
        var rows: [ReferenceRow] = []
        for line in lines[(head + 1)...] {
            guard line.hasPrefix("|") else { break }
            let c = cells(line)
            func cell(_ i: Int?) -> String { i.map { $0 < c.count ? c[$0] : "" } ?? "" }
            guard let n = Int(cell(cores)), !cell(chip).isEmpty else { continue }
            rows.append(ReferenceRow(chip: cell(chip), bandwidthGBs: number(cell(bw)), gpuCores: n, promptRate: number(cell(pp)), generationRate: number(cell(tg)),
                                     revision: cell(revision).isEmpty ? nil : cell(revision), marker: cell(marker).isEmpty ? nil : cell(marker)))
        }
        return rows.isEmpty ? nil : (rows, String(text[date]))
    }
}

/// Which reference rates apply to a Mac, and why, or why none do.
public struct ReferenceSelection: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case found                  // one row with both rates
        case noRow = "no-row"       // the source has no row for this chip and GPU core count
        case incomplete             // the row lacks one of the two rates
        case ambiguous              // more than one row fits
        case noTable = "no-table"   // the source was read and has no table that can be understood
        case unavailable            // neither source could be read
    }
    public let status: Status
    public let source: ReferenceSource?     // the one source the answer is from
    public let consulted: [String]          // what became of each source that was tried, in order
    public let row: ReferenceRow?
    public let reason: String
    public var promptRate: Double? { status == .found ? row?.promptRate : nil }
    public var generationRate: Double? { status == .found ? row?.generationRate : nil }

    /// The original opening post comes first. The snapshot is read only when the original could not be read at
    /// all: an original that was read and lacks the row, or lacks a rate in it, is the answer, and nothing is
    /// taken from the snapshot or from a similar chip instead.
    public static func select(chip: String, gpuCores: Int, original: ReferenceReading, snapshot: () -> ReferenceReading) -> ReferenceSelection {
        var consulted: [String] = []
        func pick(_ rows: [ReferenceRow], _ source: ReferenceSource) -> ReferenceSelection {
            let fits = rows.filter { $0.chip == chip && $0.gpuCores == gpuCores }
            let what = "\(chip) with \(gpuCores) GPU cores"
            guard let row = fits.first else {
                return ReferenceSelection(status: .noRow, source: source, consulted: consulted, row: nil, reason: "the \(source.kind) has no row for \(what); no other chip and no other source stands in for it")
            }
            guard fits.count == 1 else {
                return ReferenceSelection(status: .ambiguous, source: source, consulted: consulted, row: nil, reason: "the \(source.kind) has \(fits.count) rows for \(what)")
            }
            guard let pp = row.promptRate, let tg = row.generationRate, pp > 0, tg > 0, pp.isFinite, tg.isFinite else {
                return ReferenceSelection(status: .incomplete, source: source, consulted: consulted, row: row, reason: "the row for \(what) in the \(source.kind) lacks a Q4_0 rate; no other source stands in for it")
            }
            return ReferenceSelection(status: .found, source: source, consulted: consulted, row: row, reason: "the row for \(what) in the \(source.kind)")
        }
        switch original {
        case .available(let source, let body):
            consulted.append("original: read")
            guard let rows = ReferenceTable.parseOriginal(body) else {
                return ReferenceSelection(status: .noTable, source: source, consulted: consulted, row: nil, reason: "the original was read and has no summary table that can be understood; the snapshot is for an original that cannot be read")
            }
            return pick(rows, source)
        case .unavailable(let why):
            consulted.append("original: unavailable (\(why))")
        }
        switch snapshot() {
        case .available(let source, let body):
            guard let parsed = ReferenceTable.parseSnapshot(body) else {
                consulted.append("snapshot: read, but it is not a dated snapshot that links the original")
                return ReferenceSelection(status: .unavailable, source: nil, consulted: consulted, row: nil, reason: "the original could not be read and the snapshot is not usable")
            }
            consulted.append("snapshot: read, captured \(parsed.captured)")
            return pick(parsed.rows, ReferenceSource(kind: source.kind, location: source.location, read: source.read, bodySHA256: source.bodySHA256, dated: parsed.captured))
        case .unavailable(let why):
            consulted.append("snapshot: unavailable (\(why))")
            return ReferenceSelection(status: .unavailable, source: nil, consulted: consulted, row: nil, reason: "neither the original nor the snapshot could be read")
        }
    }
}

// MARK: the record and what follows from it

/// The native Metal run a guest is compared with.
public struct NativeBaseline: Codable, Equatable, Sendable {
    public let record: String               // the identifier of that record
    public let hardware: HostHardware
    public let modelSHA256: String
    public let promptRate: Double, generationRate: Double
    public let gpuVerified: Bool
    /// Whether that run was itself a valid reference run that was compared with the developers' rates and did not
    /// fail. nil in a record written before this was kept: such a baseline is not known to be valid.
    public let referenceValid: Bool?
    public init(record: String, hardware: HostHardware, modelSHA256: String, promptRate: Double, generationRate: Double, gpuVerified: Bool, referenceValid: Bool?) {
        self.record = record; self.hardware = hardware; self.modelSHA256 = modelSHA256; self.promptRate = promptRate; self.generationRate = generationRate
        self.gpuVerified = gpuVerified; self.referenceValid = referenceValid
    }
}

/// Everything one reference run recorded. The result is calculated from this and from nothing else.
public struct QualificationInput: Codable, Equatable, Sendable {
    public var path: QualificationPath
    public var taken: String
    public var hardware: HostHardware
    public var guest: GuestConfiguration?
    public var workload: WorkloadIdentity
    public var bench: LlamaBenchOutput?     // nil: the tool gave no result that can be read
    public var evidence: WorkloadEvidence
    public var reference: ReferenceSelection?   // native Metal
    public var baseline: NativeBaseline?        // a guest
    public var memory: [String: String]     // memory, pressure and swap around the run, as the system printed them
    public var failures: [String]           // what went wrong while measuring
    public init(path: QualificationPath, taken: String, hardware: HostHardware, guest: GuestConfiguration? = nil, workload: WorkloadIdentity, bench: LlamaBenchOutput?,
                evidence: WorkloadEvidence, reference: ReferenceSelection? = nil, baseline: NativeBaseline? = nil, memory: [String: String] = [:], failures: [String] = []) {
        self.path = path; self.taken = taken; self.hardware = hardware; self.guest = guest; self.workload = workload; self.bench = bench
        self.evidence = evidence; self.reference = reference; self.baseline = baseline; self.memory = memory; self.failures = failures
    }
}

public struct QualificationResult: Codable, Equatable, Sendable {
    public struct Metric: Codable, Equatable, Sendable {
        public let name: String                 // "PP512" or "TG128"
        public let measured: Double?            // tokens per second, the tool's average over the repetitions
        public let baseline: Double?
        public let ratioPercent: Double?        // 100 × measured / baseline, not rounded
        public let deviationPercent: Double?    // 100 × (measured / baseline − 1), native Metal against the reference
        public let minimumPercent: Double?
        public let grade: QualificationGrade
        public let reason: String
    }
    public struct GPU: Codable, Equatable, Sendable {
        public let status: String               // "verified", "unverified" or "failed"
        public let observedBackend: String
        public let reasons: [String]
    }
    public let path: QualificationPath
    public let grade: QualificationGrade
    public let qualifies: Bool                  // a qualifying path whose run is valid, compared and not failed
    public let metrics: [Metric]
    public let gpu: GPU
    public let reasons: [String]                // why the grade is what it is, the deciding reason first
}

public enum Qualification {
    /// The GPU check: what the measured process was seen to run on. Speed is not looked at.
    public static func gpuCheck(_ input: QualificationInput) -> QualificationResult.GPU {
        let e = input.evidence, expected = input.path.expectedBackend
        func out(_ status: String, _ backend: String, _ reasons: [String]) -> QualificationResult.GPU { QualificationResult.GPU(status: status, observedBackend: backend, reasons: reasons) }
        guard let onGPU = e.layersOnGPU, let total = e.layersTotal else {
            return out("unverified", ObservedBackend.unverified, ["the tool's log does not say where the model's layers were placed"])
        }
        var seen = ["the tool placed \(onGPU) of \(total) layers on a GPU device"]
        if expected == ObservedBackend.cpu {
            guard onGPU == 0 else { return out("unverified", ObservedBackend.unverified, seen + ["a CPU control must place no layer on a GPU device"]) }
            // No layer on the GPU is not yet a CPU-only run: the tool can still hand single operations to a GPU device.
            // And a reading that is missing is not a reading of zero.
            guard let gpu = e.gpuSeconds, let measured = measuredSeconds(input), (e.gpuCandidates ?? 1) <= 1 else {
                return out("unverified", ObservedBackend.unverified, seen + [e.gpuNote ?? "the GPU time of the measured process could not be read, so a CPU-only run is not shown"])
            }
            if gpu >= QualificationThresholds.cpuControlGPUShare * measured {
                return out("unverified", ObservedBackend.unverified, seen + [String(format: "%@ still spent %.1f s on the GPU in %.1f s of tests: not a CPU-only run", e.gpuProcess ?? "the measured process", gpu, measured)])
            }
            return out("verified", ObservedBackend.cpu, seen)
        }
        // No layer on a GPU device, or only some: the workload ran on the CPU in whole or in part.
        guard onGPU > 0 else { return out("failed", ObservedBackend.cpu, seen + ["CPU fallback: no layer ran on the GPU"]) }
        guard onGPU == total else { return out("failed", ObservedBackend.unverified, seen + ["CPU fallback for \(total - onGPU) of \(total) layers"]) }
        guard let device = e.device else { return out("unverified", ObservedBackend.unverified, seen + ["the tool's log names no device"]) }
        seen.append(device)
        if device.contains("llvmpipe") || device.contains("lavapipe") { return out("failed", ObservedBackend.cpu, seen + ["CPU fallback: the device is a software renderer"]) }
        let wanted = input.path.guest?.isLinux == true ? "Virtio-GPU Venus" : "MTL"
        guard device.contains(wanted) else { return out("unverified", ObservedBackend.unverified, seen + ["the device is not \(wanted == "MTL" ? "a Metal device" : "the Mac's GPU through Venus")"]) }
        guard let onDevice = e.deviceBufferMiB, let size = input.bench?.modelSize else { return out("unverified", ObservedBackend.unverified, seen + ["the tool's log does not show the model's weights in device buffers"]) }
        let weights = Double(size) / 1_048_576
        seen.append(String(format: "%.0f MiB of the model's %.0f MiB are in buffers of the GPU device", onDevice, weights))
        guard onDevice >= QualificationThresholds.deviceBufferShare * weights else {
            // Every layer is reported on the device and the weights are in the host's memory all the same: the
            // work is done by the CPU. Stock Metal in a macOS guest does this.
            if let other = e.otherBufferMiB, other >= QualificationThresholds.deviceBufferShare * weights {
                return out("failed", ObservedBackend.cpu, seen + [String(format: "CPU fallback: %.0f MiB of the weights are in host memory buffers, not on the device", other)])
            }
            return out("unverified", ObservedBackend.unverified, seen + ["that is less than \(Int(QualificationThresholds.deviceBufferShare * 100))% of the weights"])
        }
        var backend = expected
        if input.path.guest == .macos {
            guard let shim = e.shimLoaded else { return out("unverified", ObservedBackend.unverified, seen + ["it could not be found out whether the measured process ran with the capability shim"]) }
            seen.append(shim ? "the measured process ran with the capability shim" : "the measured process ran without the capability shim")
            backend = shim ? ObservedBackend.metalShim : ObservedBackend.metal
        }
        // More than one process the GPU time could belong to is no answer, however busy one of them was.
        if let candidates = e.gpuCandidates, candidates > 1 {
            return out("unverified", ObservedBackend.unverified, seen + [e.gpuNote ?? "\(candidates) processes could have done the GPU work, so none of it can be tied to the measured one"])
        }
        guard let gpu = e.gpuSeconds, let measured = measuredSeconds(input) else {
            return out("unverified", ObservedBackend.unverified, seen + [e.gpuNote ?? "the GPU time of the measured process could not be read"])
        }
        seen.append(String(format: "%@ spent %.1f s on the GPU; the measured tests took %.1f s", e.gpuProcess ?? "the measured process", gpu, measured))
        guard gpu >= QualificationThresholds.gpuTimeShare * measured else {
            return out("unverified", ObservedBackend.unverified, seen + ["that is less than \(Int(QualificationThresholds.gpuTimeShare * 100))% of the measured time, so GPU work of this process is not shown"])
        }
        guard backend == expected else { return out("unverified", backend, seen + ["the observed backend is \(backend), not the \(expected) of this path"]) }
        return out("verified", backend, seen)
    }

    /// The time the measured tests took, when every repetition of both tests has a time: nothing less is used to
    /// judge GPU time against.
    static func measuredSeconds(_ input: QualificationInput) -> Double? {
        guard let b = input.bench, let pp = b.promptTest, let tg = b.generationTest else { return nil }
        for t in [pp, tg] { guard t.nanoseconds.count == ReferenceWorkload.repetitions, t.nanoseconds.allSatisfy({ $0.isFinite && $0 > 0 }) else { return nil } }
        return pp.seconds + tg.seconds
    }

    /// What makes a run no reference run at all, whatever its speed: each entry says what does not match.
    public static func mismatches(_ input: QualificationInput) -> [String] {
        var m: [String] = input.failures
        if input.workload.modelSHA256 != ReferenceWorkload.modelSHA256 { m.append("the model is not the reference file: SHA-256 \(input.workload.modelSHA256), expected \(ReferenceWorkload.modelSHA256)") }
        if input.workload.arguments.contains("--no-warmup") { m.append("the warm-up was switched off") }
        guard let b = input.bench else { m.append("llama-bench gave no result"); return m }
        if !b.modelType.contains(ReferenceWorkload.quantization) { m.append("the tool reports the model as \"\(b.modelType)\", not \(ReferenceWorkload.quantization)") }
        guard let pp = b.promptTest, let tg = b.generationTest, b.tests.count == 2 else { m.append("the tool did not report exactly one prompt test and one generation test"); return m }
        if pp.promptTokens != ReferenceWorkload.promptTokens { m.append("the prompt test used \(pp.promptTokens) tokens, not \(ReferenceWorkload.promptTokens)") }
        if tg.generatedTokens != ReferenceWorkload.generatedTokens { m.append("the generation test produced \(tg.generatedTokens) tokens, not \(ReferenceWorkload.generatedTokens)") }
        for (name, t) in [("prompt", pp), ("generation", tg)] {
            if t.rates.count != ReferenceWorkload.repetitions { m.append("the \(name) test has \(t.rates.count) repetitions, not \(ReferenceWorkload.repetitions)") }
            else if t.nanoseconds.count != ReferenceWorkload.repetitions { m.append("the \(name) test has \(t.nanoseconds.count) times for its \(ReferenceWorkload.repetitions) repetitions") }
            else if !(t.rates + t.nanoseconds + [t.averageRate]).allSatisfy({ $0.isFinite && $0 > 0 }) { m.append("the \(name) test has a rate or a time that is not a positive number") }
        }
        if let g = input.guest {
            if g.kind != input.path.guest { m.append("the guest is \(g.kind.rawValue), which is not what the path \(input.path.rawValue) measures") }
            if g.memoryMiB < ReferenceWorkload.minimumGuestMemoryMiB { m.append("the guest has \(g.memoryMiB) MiB; a reference run needs at least \(ReferenceWorkload.minimumGuestMemoryMiB) MiB") }
        } else if input.path.guest != nil { m.append("the record does not describe the guest") }
        return m
    }

    /// The result of one recorded run. The same input always gives the same result.
    public static func evaluate(_ input: QualificationInput) -> QualificationResult {
        let gpu = gpuCheck(input), wrong = mismatches(input)
        let pp = input.bench?.promptTest?.averageRate, tg = input.bench?.generationTest?.averageRate
        var basePP: Double?, baseTG: Double?, baselineMissing: String?
        let minimum = QualificationThresholds.guestMinimum(input.path)
        switch input.path {
        case .nativeMetal:
            if let r = input.reference, r.status == .found, let row = r.row {
                let h = input.hardware
                if row.chip != h.chip || row.gpuCores != h.gpuCores {
                    baselineMissing = "the reference row is for \(row.chip) with \(row.gpuCores) GPU cores, and this Mac is \(h.chip) with \(h.gpuCores)"
                } else if let known = AppleSilicon.bandwidthGBs(chip: h.chip, gpuCores: h.gpuCores) {
                    if let listed = row.bandwidthGBs {
                        if listed == known { basePP = r.promptRate; baseTG = r.generationRate }
                        else { baselineMissing = "the reference row lists a memory bandwidth of \(AppleSilicon.text(listed)) GB/s, and \(h.chip) with \(h.gpuCores) GPU cores has \(AppleSilicon.text(known)) GB/s: it is not this Mac's row" }
                    } else { baselineMissing = "the reference row lists no memory bandwidth, so it cannot be checked against this Mac's \(AppleSilicon.text(known)) GB/s" }
                } else { baselineMissing = "the memory bandwidth of \(h.chip) with \(h.gpuCores) GPU cores is not known to this version, so the reference row cannot be checked" }
            } else { baselineMissing = input.reference?.reason ?? "no reference was looked up" }
        case .macosGuestMetalShim, .ubuntuGuestVenus, .debianGuestVenus:
            if let b = input.baseline {
                if !b.hardware.sameMac(input.hardware) { baselineMissing = "the native run was measured on another Mac" }
                else if b.modelSHA256 != input.workload.modelSHA256 { baselineMissing = "the native run used another model file" }
                else if !b.gpuVerified { baselineMissing = "the native run's own GPU check is not verified" }
                else if b.referenceValid != true {
                    baselineMissing = b.referenceValid == nil ? "the record does not say whether the native run was itself a valid reference run" : "the native run is not a valid reference run: it was not compared with the developers' rates, or it failed"
                }
                else if !(b.promptRate.isFinite && b.generationRate.isFinite && b.promptRate > 0 && b.generationRate > 0) { baselineMissing = "the native run has a rate that is not a positive number" }
                else { basePP = b.promptRate; baseTG = b.generationRate }
            } else { baselineMissing = "no native Metal run on this Mac to compare with" }
        default:
            baselineMissing = "a diagnostic control is not compared"
        }
        func metric(_ name: String, _ measured: Double?, _ baseline: Double?, _ floor: Double?) -> QualificationResult.Metric {
            guard let measured else { return .init(name: name, measured: nil, baseline: baseline, ratioPercent: nil, deviationPercent: nil, minimumPercent: floor, grade: .unverified, reason: "not measured") }
            guard let baseline, baseline > 0 else {
                return .init(name: name, measured: measured, baseline: nil, ratioPercent: nil, deviationPercent: nil, minimumPercent: floor, grade: .unverified, reason: baselineMissing ?? "no baseline")
            }
            let ratio = 100 * measured / baseline
            let shown = String(format: "%.2f", ratio)
            if input.path == .nativeMetal {
                let deviation = 100 * (measured / baseline - 1)
                let grade: QualificationGrade = ratio >= QualificationThresholds.nativePass ? .pass : (ratio >= QualificationThresholds.nativeWarning ? .warning : .fail)
                let band = grade == .pass ? "at least \(Int(QualificationThresholds.nativePass))%" : (grade == .warning ? "from \(Int(QualificationThresholds.nativeWarning))% to below \(Int(QualificationThresholds.nativePass))%" : "below \(Int(QualificationThresholds.nativeWarning))%")
                return .init(name: name, measured: measured, baseline: baseline, ratioPercent: ratio, deviationPercent: deviation, minimumPercent: QualificationThresholds.nativePass, grade: grade,
                             reason: "\(shown)% of the reference, \(band)")
            }
            let floor = floor ?? 0
            let grade: QualificationGrade = ratio >= floor ? .pass : .fail
            return .init(name: name, measured: measured, baseline: baseline, ratioPercent: ratio, deviationPercent: nil, minimumPercent: floor, grade: grade,
                         reason: "\(shown)% of native Metal on this Mac, \(grade == .pass ? "at least" : "below") the minimum of \(Int(floor))%")
        }
        let metrics = [metric("PP512", pp, basePP, minimum?.pp), metric("TG128", tg, baseTG, minimum?.tg)]
        var reasons: [String] = []
        let grade: QualificationGrade
        if gpu.status == "failed" {
            // A workload that fell back to the CPU fails, whatever else is missing.
            grade = .fail; reasons.append("GPU check failed: \(gpu.reasons.last ?? "")")
        } else if !wrong.isEmpty {
            grade = .unverified; reasons.append(contentsOf: wrong.map { "not a reference run: \($0)" })
        } else if !input.path.qualifies {
            grade = .unverified; reasons.append("\(input.path.rawValue) is a diagnostic control; only the reference benchmark on a GPU path qualifies")
        } else if gpu.status != "verified" {
            grade = .unverified; reasons.append("GPU use is not verified: \(gpu.reasons.last ?? "")")
        } else if let baselineMissing {
            grade = .unverified; reasons.append("no comparison: \(baselineMissing)")
        } else if let open = metrics.first(where: { $0.grade == .unverified }) {
            grade = .unverified; reasons.append("no comparison: \(open.name): \(open.reason)")
        } else {
            grade = metrics.map(\.grade).reduce(.pass, QualificationGrade.worse)
            reasons.append(contentsOf: metrics.map { "\($0.name): \($0.reason)" })
        }
        if gpu.status == "verified", grade != .unverified || !input.path.qualifies { reasons.append("GPU check: \(gpu.observedBackend), verified") }
        return QualificationResult(path: input.path, grade: grade, qualifies: input.path.qualifies && (grade == .pass || grade == .warning), metrics: metrics, gpu: gpu, reasons: reasons)
    }
}

/// One stored run: what was recorded and what followed from it when it was recorded.
public struct QualificationRecord: Codable, Equatable, Sendable {
    /// 2: a guest's baseline says whether the native run was itself a valid reference run.
    public static let schema = 2
    public let schema: Int
    public let id: String                   // "<path>-<time>"
    public let input: QualificationInput
    public let result: QualificationResult
    public let files: [String: String]      // the tool's own output kept next to the record: file name and SHA-256
    public init(id: String, input: QualificationInput, files: [String: String]) {
        self.schema = QualificationRecord.schema; self.id = id; self.input = input; self.result = Qualification.evaluate(input); self.files = files
    }
}

/// The state of this Mac's configuration, from the latest record of each qualifying path.
public struct QualificationSummary: Codable, Equatable, Sendable {
    public struct Line: Codable, Equatable, Sendable {
        public let path: QualificationPath
        public let record: String?
        public let grade: QualificationGrade
        public let reason: String
    }
    public let lines: [Line]
    /// A path without a valid reference benchmark is unverified; nothing is assumed for it.
    public static func of(latest: [QualificationPath: QualificationRecord]) -> QualificationSummary {
        QualificationSummary(lines: QualificationPath.qualifying.map { path in
            guard let r = latest[path] else { return Line(path: path, record: nil, grade: .unverified, reason: "no reference benchmark was recorded for this path") }
            // The result is calculated again from the recorded input: what is shown never depends on a stored verdict.
            let result = Qualification.evaluate(r.input)
            return Line(path: path, record: r.id, grade: result.grade, reason: result.reasons.first ?? "")
        })
    }
}

// MARK: the additional MLX measurement

/// The additional measurement with MLX on macOS. It is reported apart and never qualifies a configuration:
/// only the GGUF reference benchmark does.
public enum MLXWorkload {
    public static let modelSource = "https://huggingface.co/shashikanth-a/llama-2-7b-4bit/tree/e5e31a5f7bdbd7b705eac8c82d99161ec990e49b"
    public static let weightsFile = "model.safetensors"
    public static let weightsSHA256 = "fd58496f4de0a62fa4703c4f5fa0151ba26266b7b9ec32e161c4ff9ae9bea3fb"
    public static let promptTokens = 512, generatedTokens = 128, trials = 5
    public static let arguments = ["-p", "\(promptTokens)", "-g", "\(generatedTokens)", "-n", "\(trials)"]
}

/// What `mlx_lm.benchmark` printed.
public struct MLXBenchOutput: Codable, Equatable, Sendable {
    public struct Trial: Codable, Equatable, Sendable { public let promptRate, generationRate, peakMemoryGB, seconds: Double }
    public let promptTokens: Int, generatedTokens: Int, batchSize: Int
    public let trials: [Trial]
    public let promptRate: Double, generationRate: Double, peakMemoryGB: Double     // the tool's own averages

    /// "Timing with prompt_tokens=512, generation_tokens=128, batch_size=1.", then one line for each trial,
    /// "Trial 1:  prompt_tps=243.729, generation_tps=20.130, peak_memory=4.429, total_time=8.478", then
    /// "Averages: prompt_tps=234.622, generation_tps=21.507, peak_memory=4.429".
    public static func parse(_ text: String) throws -> MLXBenchOutput {
        func values(_ line: Substring) -> [String: Double] {
            var out: [String: Double] = [:]
            for part in line.split(whereSeparator: { $0 == "," || $0 == " " }) {
                let kv = part.split(separator: "=")
                if kv.count == 2, let v = Double(kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "."))) ?? Double(kv[1]) { out[String(kv[0])] = v }
            }
            return out
        }
        var timing: [String: Double]?, averages: [String: Double]?, trials: [Trial] = []
        for line in text.split(separator: "\n") {
            if line.hasPrefix("Timing with ") { timing = values(line.dropFirst("Timing with ".count)) }
            else if line.hasPrefix("Trial ") {
                let v = values(line)
                guard let p = v["prompt_tps"], let g = v["generation_tps"], let m = v["peak_memory"], let t = v["total_time"] else { throw UTMError(.invalidInput, "a trial line of mlx_lm.benchmark is not understood: \(line)") }
                trials.append(Trial(promptRate: p, generationRate: g, peakMemoryGB: m, seconds: t))
            } else if line.hasPrefix("Averages:") { averages = values(line) }
        }
        guard let timing, let p = timing["prompt_tokens"], let g = timing["generation_tokens"], let averages, let ap = averages["prompt_tps"], let ag = averages["generation_tps"], !trials.isEmpty else {
            throw UTMError(.invalidInput, "mlx_lm.benchmark did not print its timing line, its trials and its averages")
        }
        guard let prompt = Int(exactly: p), let generated = Int(exactly: g), let batch = Int(exactly: timing["batch_size"] ?? 1) else {
            throw UTMError(.invalidInput, "the token counts of mlx_lm.benchmark are not whole numbers")
        }
        return MLXBenchOutput(promptTokens: prompt, generatedTokens: generated, batchSize: batch, trials: trials, promptRate: ap, generationRate: ag, peakMemoryGB: averages["peak_memory"] ?? 0)
    }
}

public struct MLXRecord: Codable, Equatable, Sendable {
    public static let note = "MLX is reported apart. It is not the reference benchmark and qualifies nothing."
    public let id: String
    public let taken: String
    public let hardware: HostHardware
    public let guest: GuestConfiguration?       // nil: on this Mac itself
    public let weightsSHA256: String
    public let tool: String, toolSHA256: String, runtime: String    // the benchmark program and the versions it runs with
    public let arguments: [String]
    public let output: MLXBenchOutput?
    public let gpuProcess: String?
    public let gpuSeconds: Double?
    public let files: [String: String]
    public let failures: [String]
    /// Whether this was the pinned workload on the GPU: the pinned weights, the token counts and trials, and GPU
    /// time of the measured process for at least the share the reference benchmark asks for.
    public var findings: [String] {
        var f = failures
        if weightsSHA256 != MLXWorkload.weightsSHA256 { f.append("the weights are not the pinned file: SHA-256 \(weightsSHA256)") }
        guard let o = output else { return f + ["mlx_lm.benchmark gave no result"] }
        if o.promptTokens != MLXWorkload.promptTokens || o.generatedTokens != MLXWorkload.generatedTokens { f.append("the run used \(o.promptTokens) prompt and \(o.generatedTokens) generated tokens") }
        if o.trials.count != MLXWorkload.trials { f.append("the run has \(o.trials.count) trials, not \(MLXWorkload.trials)") }
        let measured = o.trials.reduce(0) { $0 + $1.seconds }
        if let g = gpuSeconds { if g < QualificationThresholds.gpuTimeShare * measured { f.append(String(format: "the measured process spent %.1f s on the GPU in %.1f s of trials: GPU use is not shown", g, measured)) } }
        else { f.append("the GPU time of the measured process could not be read") }
        return f
    }
}
