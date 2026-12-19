import Foundation
import CLICore
import Recipes
import StockUTM
import GuestAccess
import Bench

func sysctl(_ name: String) -> String { Shell.run("/usr/sbin/sysctl", ["-n", name]).out }

/// One script per guest that prints key=value facts. It only reads.
func guestFacts(_ p: GuestProfile) -> String {
    if p.guest.hasPrefix("ubuntu") {
        return """
        . /etc/os-release; echo "os=$PRETTY_NAME, kernel $(uname -r)"
        m=$(ls \(p.modelDirectory)/*.gguf 2>/dev/null | head -1); echo "model=$m"; [ -n "$m" ] && echo "model_bytes=$(stat -c %s "$m")"
        awk '/^MemTotal/{t=$2} /^MemAvailable/{a=$2} END{printf "mem_used_mib=%d\\n", (t-a)/1024}' /proc/meminfo
        echo "server_rss_mib=$(ps -o rss= -C llama-server | awk '{s+=$1} END{printf "%d", s/1024}')"
        echo "net_rx=$(cat /sys/class/net/en*/statistics/rx_bytes | head -1) net_tx=$(cat /sys/class/net/en*/statistics/tx_bytes | head -1)"
        """
    }
    return """
    echo "os=macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion))"
    m=$(ls $HOME/\(p.modelDirectory)/*.gguf 2>/dev/null | head -1); echo "model=$m"; [ -n "$m" ] && echo "model_bytes=$(stat -f %z "$m")"
    vm_stat | awk '/page size of/{ps=$8} /Pages active/{a=$3} /Pages wired/{w=$4} /occupied by compressor/{c=$5} END{printf "mem_used_mib=%d\\n", (a+w+c)*ps/1048576}'
    echo "server_rss_mib=$(ps -axo rss=,comm= | awk '/llama-server$/{s+=$1} END{printf "%d", s/1024}')"
    netstat -ibn -I en0 | awk 'NR==2{print "net_rx=" $7 " net_tx=" $10}'
    """
}

func facts(_ c: SSHClient, _ p: GuestProfile) -> [String: String] {
    var d: [String: String] = [:]
    for line in c.run("sh -s", input: guestFacts(p), timeout: 60).stdout.split(separator: "\n") {
        if line.hasPrefix("net_rx=") { for (k, v) in InstanceManager.fields(String(line)) { d[k] = v } }
        else if let e = line.firstIndex(of: "=") { d[String(line[..<e])] = String(line[line.index(after: e)...]) }
    }
    return d
}

func cmdBench(_ a: Args) throws -> Int32 {
    let m = InstanceManager(home: home, host: UTMApp())
    let i = try m.get(try a.arg(0, "instance name")), p = try m.profile(i)
    let runs = Int(a.option("runs") ?? "3") ?? 3, maxTokens = Int(a.option("max-tokens") ?? "128") ?? 128
    guard (1...50).contains(runs), (16...2048).contains(maxTokens) else { throw CLIError("--runs is 1 to 50, --max-tokens 16 to 2048") }
    func note(_ s: String) { if !a.flag("json") { FileHandle.standardError.write(Data((s + "\n").utf8)) } }

    // Preparation and verification, timed apart from start-up.
    var imageVerify = Measure.unavailable("the image is not registered any more")
    if let img = ImageRegistry(home).find(i.image) {
        note("verifying the image (hashing \(img.package))"); let t = Date()
        let v = ImageRegistry.verify(package: URL(fileURLWithPath: img.package), expectDigest: i.imageDigest)
        guard v.ok else { throw CLIError("the image no longer verifies: \(v.detail)") }
        imageVerify = .value(Date().timeIntervalSince(t))
    }
    var boot = Measure.unavailable("not measured: run with --cold"), firstSSH = boot, firstUseful = boot
    if a.flag("cold") {
        note("cold start: stopping the instance"); _ = try m.stop(i)
        let t0 = Date(); try m.start(i); boot = .value(Date().timeIntervalSince(t0))
        let (c0, _) = try m.waitReady(i); firstSSH = .value(Date().timeIntervalSince(t0))
        let end = Date().addingTimeInterval(300)
        while Date() < end { let (w, _) = WorkloadResult.check(c0, p); if w.passed(p) { firstUseful = .value(Date().timeIntervalSince(t0)); break }; usleep(1_000_000) }
        if case .unavailable = firstUseful { firstUseful = .unavailable("no passing response within 300 s after start") }
    }
    let c = try m.ssh(i)
    guard c.pinHostKeyIfAbsent(), m.readiness(c, p).ready else { throw CLIError("instance \(i.name) is not started and ready") }
    let before = facts(c, p)
    guard let modelPath = before["model"], !modelPath.isEmpty else { throw CLIError("the guest has no model. Add one: utm-cli model add \(i.name) <file.gguf>") }
    note("verifying the model in the guest"); let tm = Date()
    let sha = c.run("\(p.sha256) '\(modelPath)' | cut -d' ' -f1", timeout: 600).out
    let modelVerify = Measure.value(Date().timeIntervalSince(tm))
    let (w, _) = WorkloadResult.check(c, p)
    guard w.passed(p) else { throw CLIError("the workload check did not pass (device \"\(w.device)\", \(w.offload)). A CPU fallback is a failure; nothing was measured") }

    // The measured request: fixed prompt, fixed seed, temperature 0, so every run does the same work.
    let prompt = "Explain in plain words how a hash table stores and finds a value, including what happens when two keys collide. Write about one hundred and fifty words."
    let body: [String: Any] = ["model": "bench", "messages": [["role": "user", "content": prompt]], "temperature": 0, "seed": 42, "max_tokens": maxTokens, "cache_prompt": false, "stream": false]
    let payload = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    var results: [RunTimings] = []
    for n in 1...runs {
        note("run \(n) of \(runs)"); let t = Date()
        let r = c.run("curl -s -m 600 -H 'Content-Type: application/json' --data-binary @- http://127.0.0.1:\(p.apiPort)/v1/chat/completions", input: payload, timeout: 660)
        if let x = RunTimings.parse(Data(r.stdout.utf8), wall: Date().timeIntervalSince(t)) { results.append(x) } else { note("run \(n): no usable answer") }
    }
    let after = facts(c, p)
    func delta(_ k: String) -> Measure { if let x = Double(before[k] ?? ""), let y = Double(after[k] ?? "") { return .value((y - x) / 1024) }; return .unavailable("the guest did not report interface counters") }
    var hostRSS = Measure.unavailable("the VM runs in a system service whose process cannot be attributed to one instance")
    if p.backend == "QEMU" {
        let pkg = m.paths(i.name).package.path
        let rss = Shell.run("/bin/ps", ["-axo", "rss=,args="]).stdout.split(separator: "\n").filter { $0.contains(pkg) }.compactMap { Double($0.split(separator: " ").first ?? "") }.reduce(0, +)
        hostRSS = rss > 0 ? .value(rss / 1024) : .unavailable("no process of the Mac has this instance open")
    }
    let du = Shell.run("/usr/bin/du", ["-sk", m.paths(i.name).package.path]).out.split(separator: "\t").first.flatMap { Double($0) }
    let layers = w.layers ?? (0, 0)
    let report = BenchReport(tool: "utm-cli \(version)", time: Clock.iso(), instance: i.name,
        hardware: .init(model: sysctl("hw.model"), chip: sysctl("machdep.cpu.brand_string"), macOS: Shell.run("/usr/bin/sw_vers", ["-productVersion"]).out, utm: UTMApp.installedVersion ?? "?", memoryGiB: (Double(sysctl("hw.memsize")) ?? 0) / 1073741824),
        guest: .init(guest: i.guest, recipe: i.recipe, imageDigest: i.imageDigest, os: after["os"] ?? "", llamaBuild: w.build),
        model: .init(file: URL(fileURLWithPath: modelPath).lastPathComponent, sha256: sha, bytes: Int(after["model_bytes"] ?? "") ?? 0),
        gpu: .init(device: w.device, layersOffloaded: layers.0, layersTotal: layers.1),
        request: ["max_tokens": String(maxTokens), "seed": "42", "temperature": "0", "prompt_sha256": PackageDigest.sha256(prompt).prefix(16).description, "cache_prompt": "false"],
        runs: results,
        phases: .init(imageVerification: imageVerify, modelVerification: modelVerify, boot: boot, firstSSH: firstSSH, firstUsefulResponse: firstUseful),
        resources: .init(guestMemoryUsedMiB: .of(Double(after["mem_used_mib"] ?? ""), "not reported by the guest"), serverResidentMiB: .of(Double(after["server_rss_mib"] ?? ""), "not reported by the guest"),
                         hostProcessResidentMiB: hostRSS, instanceDiskGiB: .of(du.map { $0 / 1048576 }, "du failed"), networkReceivedKiB: delta("net_rx"), networkSentKiB: delta("net_tx")))
    out(a.flag("json") ? report.json() : report.human())
    return report.passed ? 0 : 1
}
