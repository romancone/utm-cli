import Foundation
import CLICore

/// A measurement that may be missing. A missing one is reported as such with its reason, never as zero.
public enum Measure: Codable, Equatable {
    case value(Double), unavailable(String)
    public init(from d: Decoder) throws { let c = try d.singleValueContainer(); if let v = try? c.decode(Double.self) { self = .value(v) } else { self = .unavailable((try? c.decode([String: String].self))?["unavailable"] ?? "") } }
    public func encode(to e: Encoder) throws { var c = e.singleValueContainer(); switch self { case .value(let v): try c.encode(v); case .unavailable(let w): try c.encode(["unavailable": w]) } }
    public func text(_ unit: String, digits: Int = 1) -> String { switch self { case .value(let v): return String(format: "%.\(digits)f %@", v, unit); case .unavailable(let w): return "unavailable (\(w))" } }
    public static func of(_ v: Double?, _ why: String) -> Measure { v.map { .value($0) } ?? .unavailable(why) }
}

public struct RunTimings: Codable, Equatable {
    public var promptTokens: Int, promptPerSecond: Double, generatedTokens: Int, generatedPerSecond: Double, wallSeconds: Double
    public init(promptTokens: Int, promptPerSecond: Double, generatedTokens: Int, generatedPerSecond: Double, wallSeconds: Double) { self.promptTokens = promptTokens; self.promptPerSecond = promptPerSecond; self.generatedTokens = generatedTokens; self.generatedPerSecond = generatedPerSecond; self.wallSeconds = wallSeconds }
    /// From one /v1/chat/completions answer of llama-server: its own `timings` object.
    public static func parse(_ body: Data, wall: Double) -> RunTimings? {
        guard let j = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let t = j["timings"] as? [String: Any],
              let pn = t["prompt_n"] as? Int, let pps = (t["prompt_per_second"] as? NSNumber)?.doubleValue,
              let gn = t["predicted_n"] as? Int, let gps = (t["predicted_per_second"] as? NSNumber)?.doubleValue, gn > 0 else { return nil }
        return RunTimings(promptTokens: pn, promptPerSecond: pps, generatedTokens: gn, generatedPerSecond: gps, wallSeconds: wall)
    }
}

public enum Stats {
    public static func median(_ x: [Double]) -> Double? { guard !x.isEmpty else { return nil }; let s = x.sorted(); return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2 }
    public struct Summary: Codable, Equatable { public var median, min, max: Double; public var runs: Int }
    public static func summary(_ x: [Double]) -> Summary? { guard let m = median(x) else { return nil }; return Summary(median: m, min: x.min()!, max: x.max()!, runs: x.count) }
}

public struct BenchReport: Codable, Equatable {
    public struct Hardware: Codable, Equatable { public var model, chip, macOS, utm: String; public var memoryGiB: Double; public init(model: String, chip: String, macOS: String, utm: String, memoryGiB: Double) { self.model = model; self.chip = chip; self.macOS = macOS; self.utm = utm; self.memoryGiB = memoryGiB } }
    public struct Guest: Codable, Equatable { public var guest, recipe, imageDigest, os, llamaBuild: String; public init(guest: String, recipe: String, imageDigest: String, os: String, llamaBuild: String) { self.guest = guest; self.recipe = recipe; self.imageDigest = imageDigest; self.os = os; self.llamaBuild = llamaBuild } }
    public struct Model: Codable, Equatable { public var file, sha256: String; public var bytes: Int; public init(file: String, sha256: String, bytes: Int) { self.file = file; self.sha256 = sha256; self.bytes = bytes } }
    public struct GPU: Codable, Equatable { public var device: String; public var layersOffloaded, layersTotal: Int; public var fullOffload: Bool; public init(device: String, layersOffloaded: Int, layersTotal: Int) { self.device = device; self.layersOffloaded = layersOffloaded; self.layersTotal = layersTotal; fullOffload = layersTotal > 0 && layersOffloaded == layersTotal } }
    public struct Phases: Codable, Equatable {
        public var imageVerification, modelVerification, boot, firstSSH, firstUsefulResponse: Measure
        public init(imageVerification: Measure, modelVerification: Measure, boot: Measure, firstSSH: Measure, firstUsefulResponse: Measure) { self.imageVerification = imageVerification; self.modelVerification = modelVerification; self.boot = boot; self.firstSSH = firstSSH; self.firstUsefulResponse = firstUsefulResponse }
    }
    public struct Resources: Codable, Equatable {
        public var guestMemoryUsedMiB, serverResidentMiB, hostProcessResidentMiB, instanceDiskGiB, networkReceivedKiB, networkSentKiB: Measure
        public init(guestMemoryUsedMiB: Measure, serverResidentMiB: Measure, hostProcessResidentMiB: Measure, instanceDiskGiB: Measure, networkReceivedKiB: Measure, networkSentKiB: Measure) {
            self.guestMemoryUsedMiB = guestMemoryUsedMiB; self.serverResidentMiB = serverResidentMiB; self.hostProcessResidentMiB = hostProcessResidentMiB; self.instanceDiskGiB = instanceDiskGiB; self.networkReceivedKiB = networkReceivedKiB; self.networkSentKiB = networkSentKiB }
    }
    public var schema = 1
    public var tool: String, time: String, instance: String
    public var hardware: Hardware, guest: Guest, model: Model, gpu: GPU
    public var request: [String: String]
    public var runs: [RunTimings]
    public var promptPerSecond, generatedPerSecond: Stats.Summary?
    public var phases: Phases, resources: Resources
    public var passed: Bool

    public init(tool: String, time: String, instance: String, hardware: Hardware, guest: Guest, model: Model, gpu: GPU, request: [String: String], runs: [RunTimings], phases: Phases, resources: Resources) {
        self.tool = tool; self.time = time; self.instance = instance; self.hardware = hardware; self.guest = guest; self.model = model; self.gpu = gpu; self.request = request; self.runs = runs
        promptPerSecond = Stats.summary(runs.map(\.promptPerSecond)); generatedPerSecond = Stats.summary(runs.map(\.generatedPerSecond))
        self.phases = phases; self.resources = resources
        passed = !runs.isEmpty && gpu.fullOffload
    }

    public func json() -> String { let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]; return String(decoding: (try? e.encode(self)) ?? Data(), as: UTF8.self) }

    public func human() -> String {
        func r(_ k: String, _ v: String) -> String { "  " + k.padding(toLength: 30, withPad: " ", startingAt: 0) + v + "\n" }
        func s(_ x: Stats.Summary?) -> String { x.map { String(format: "%.1f tokens/s median (min %.1f, max %.1f, %d runs)", $0.median, $0.min, $0.max, $0.runs) } ?? "no successful run" }
        var o = "utm-cli benchmark · \(instance) · \(time)\n\nSetup\n"
        o += r("Mac", "\(hardware.model), \(hardware.chip), \(String(format: "%.0f", hardware.memoryGiB)) GiB, macOS \(hardware.macOS), UTM \(hardware.utm)")
        o += r("guest", "\(guest.guest) (\(guest.os)), recipe \(guest.recipe)")
        o += r("image", "sha256:\(guest.imageDigest)")
        o += r("llama.cpp", guest.llamaBuild)
        o += r("model", "\(model.file), \(model.bytes) bytes, sha256:\(model.sha256)")
        o += r("request", request.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        o += "\nGPU\n" + r("device", gpu.device) + r("layers offloaded", "\(gpu.layersOffloaded)/\(gpu.layersTotal)\(gpu.fullOffload ? "" : "   NOT a full offload")")
        o += "\nThroughput\n" + r("prompt processing", s(promptPerSecond)) + r("generation", s(generatedPerSecond))
        o += "\nPreparation and verification (not part of start-up)\n" + r("image verification", phases.imageVerification.text("s")) + r("model verification", phases.modelVerification.text("s"))
        o += "\nStart-up, from the start request\n" + r("VM started", phases.boot.text("s")) + r("first SSH, guest ready", phases.firstSSH.text("s")) + r("first useful response", phases.firstUsefulResponse.text("s"))
        o += "\nResources\n" + r("guest memory in use", resources.guestMemoryUsedMiB.text("MiB", digits: 0)) + r("llama-server resident", resources.serverResidentMiB.text("MiB", digits: 0))
        o += r("VM process on the Mac", resources.hostProcessResidentMiB.text("MiB", digits: 0)) + r("instance on disk", resources.instanceDiskGiB.text("GiB", digits: 2))
        o += r("guest network received", resources.networkReceivedKiB.text("KiB", digits: 0)) + r("guest network sent", resources.networkSentKiB.text("KiB", digits: 0))
        o += "\nResult: \(passed ? "pass" : "FAIL")\n"
        return o
    }
}
