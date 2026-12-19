import Foundation
import CLICore

/// The result of the guest's own check (llama-verify): one real completion and what the server logged about the GPU.
public struct WorkloadResult: Codable, Equatable {
    public var guest = "", build = "", http = "", answer = "", device = "", offload = "", failure = ""
    public var tokensPerSecond: Double?
    public var guestReady = false
    public var answerCorrect: Bool { http == "200" && answer.contains("42") }
    public func deviceOK(_ prefix: String) -> Bool { device.hasPrefix(prefix) }
    /// "offloaded N/M layers to GPU" with N == M > 0. Anything else, including a CPU fallback, is not a pass.
    public var layers: (offloaded: Int, total: Int)? {
        guard let r = offload.range(of: "offloaded ") else { return nil }
        let p = offload[r.upperBound...].split(separator: " ").first?.split(separator: "/").compactMap { Int($0) } ?? []
        return p.count == 2 ? (p[0], p[1]) : nil
    }
    public var allLayersOnGPU: Bool { if let l = layers { return l.total > 0 && l.offloaded == l.total }; return false }
    public func passed(_ profile: GuestProfile) -> Bool { answerCorrect && deviceOK(profile.devicePrefix) && allLayersOnGPU }

    public static func parse(_ text: String) -> WorkloadResult {
        var w = WorkloadResult()
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard let k = parts.first else { continue }
            let v = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
            switch k {
            case "guest": w.guest = v
            case "llama.cpp": w.build = v
            case "guest_ready": w.guestReady = v == "yes"
            case "http": w.http = v
            case "answer": w.answer = v
            case "tokens_per_second": w.tokensPerSecond = Double(v)
            case "device": w.device = v
            case "offload": w.offload = v
            case "FAIL": w.failure = v
            default: break
            }
        }
        return w
    }
    public static func check(_ ssh: SSHClient, _ profile: GuestProfile) -> (WorkloadResult, String) {
        let r = ssh.run(profile.verify, timeout: 300)
        return (parse(r.stdout), r.stdout + (r.stderr.isEmpty ? "" : "\n[stderr] " + r.stderr))
    }
}
