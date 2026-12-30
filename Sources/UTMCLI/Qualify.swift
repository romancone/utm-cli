import Foundation
import UTMCore
import StockUTM

// MARK: init and qualify
// Presentation and arguments only. What a run is, how it is judged and where it is kept are UTMCore's.

let qualifyUsage = """
utm-cli init --llama-bench <llama-bench on this Mac> --model <Llama-2-7B-Q4_0.gguf> [--snapshot <file>] [--json]
utm-cli qualify native --llama-bench <path> --model <gguf> [--cpu] [--snapshot <file>] [--json]
utm-cli qualify guest <name> (--llama-bench <path in the guest> | --container-image <image>) --model <path in the guest> [--no-shim] [--cpu] [--json]
utm-cli qualify show [<record>] [--all] [--json]
utm-cli qualify evaluate <record.json> [--json]
utm-cli qualify mlx [<name>] --benchmark <mlx_lm.benchmark> --model <model folder> [--shim] [--json]
"""

/// Every stored run, as `qualify show --all --json` prints it: the reference runs, and the MLX measurements apart.
struct AllRuns: Encodable { let records: [QualificationRecord]; let mlx: [MLXRecord] }

func rate(_ v: Double?) -> String { v.map { String(format: "%.2f", $0) } ?? "-" }

func show(_ record: QualificationRecord, folder: URL?) {
    let i = record.input, result = Qualification.evaluate(i)
    print("\(record.id)  \(result.grade.rawValue.uppercased())\(i.path.qualifies ? (result.qualifies ? "  qualifies" : "  does not qualify") : "  diagnostic control")")
    let h = i.hardware
    print("  Mac        \(h.chip), \(h.gpuCores) GPU cores, \(h.cpuCores) CPU cores, \(h.memoryGiB) GB, \(h.model), \(h.hostOS)\(h.utmVersion.map { ", UTM \($0)" } ?? "")")
    if let g = i.guest {
        print("  guest      \(g.system); base \(g.base) (tree \(g.baseTreeSHA256.prefix(12))…\(g.builderCommit.map { ", builder \($0.prefix(7))" } ?? "")); \(g.cpuCores) cores, \(g.memoryMiB) MiB; \(g.virtualization)")
        if g.kind == .macos {
            print("  shim       mode \(g.shimMode ?? "?"), library \((g.shimRevision ?? "?").prefix(12))…")
            print("  host       override: \(g.hostOverride ?? "?")")
            print("  sign-in    guest console: \(g.guestSignIn ?? "?")")
        }
    }
    print("  model      \(i.workload.modelFile)  sha256 \(i.workload.modelSHA256)")
    print("  tool       \(i.workload.tool)  \(i.workload.toolRevision)  sha256 \(i.workload.toolSHA256)")
    print("  arguments  \(i.workload.arguments.joined(separator: " "))")
    if let b = i.bench {
        print("  settings   backends \(b.backends); GPU \"\(b.gpuInfo)\"; \(b.modelType); threads \(b.settings["n_threads"] ?? "?"), batch \(b.settings["n_batch"] ?? "?")/\(b.settings["n_ubatch"] ?? "?"), flash attention \(b.settings["flash_attn"] ?? "?"), GPU layers asked \(b.gpuLayers)")
        for t in b.tests {
            print("  \(t.promptTokens > 0 ? "PP\(t.promptTokens)" : "TG\(t.generatedTokens)")      \(rate(t.averageRate)) ± \(rate(t.deviation)) t/s   rates \(t.rates.map { String(format: "%.2f", $0) }.joined(separator: " "))")
        }
    }
    for m in result.metrics {
        var line = "  \(m.name)      \(m.grade.rawValue): \(m.reason)"
        if let b = m.baseline { line += "  (baseline \(rate(b)) t/s" + (m.deviationPercent.map { String(format: ", deviation %+.2f%%", $0) } ?? "") + ")" }
        print(line)
    }
    if let r = i.reference {
        print("  reference  \(r.status.rawValue): \(r.reason)")
        for c in r.consulted { print("    \(c)") }
        if let s = r.source { print("    \(s.kind) \(s.location), read \(s.read)\(s.dated.map { ", dated \($0)" } ?? ""), sha256 \(s.bodySHA256.prefix(16))…") }
        if let row = r.row { print("    row: \(row.chip), \(row.bandwidthGBs.map { "\(AppleSilicon.text($0)) GB/s, " } ?? "")\(row.gpuCores) GPU cores, Q4_0 PP \(rate(row.promptRate)), TG \(rate(row.generationRate)), revision \(row.revision ?? "-")") }
    }
    if let b = i.baseline { print("  baseline   native Metal \(b.record): PP \(rate(b.promptRate)), TG \(rate(b.generationRate)) t/s") }
    print("  GPU check  \(result.gpu.status): \(result.gpu.observedBackend)")
    for r in result.gpu.reasons { print("    \(r)") }
    if let p = i.evidence.process { print("    measured: \(p)") }
    for (k, v) in i.memory.sorted(by: { $0.key < $1.key }) where !v.isEmpty { print("  memory     \(k): \(v)") }
    print("  why        \(result.reasons.joined(separator: "\n             "))")
    if let folder { print("  files      \(folder.path) (\(record.files.keys.sorted().joined(separator: ", ")))") }
}

func show(_ summary: QualificationSummary) {
    print("hardware qualification of this Mac, by path:")
    for l in summary.lines { print("  \(l.path.rawValue.padding(toLength: 28, withPad: " ", startingAt: 0)) \(l.grade.rawValue.padding(toLength: 11, withPad: " ", startingAt: 0)) \(l.record ?? "-")  \(l.reason)") }
}

func show(_ r: MLXRecord, folder: URL?) {
    print("\(r.id)  MLX, reported apart")
    print("  \(MLXRecord.note)")
    print("  Mac        \(r.hardware.chip), \(r.hardware.gpuCores) GPU cores, \(r.hardware.memoryGiB) GB, \(r.hardware.hostOS)")
    if let g = r.guest { print("  guest      \(g.system); base \(g.base); \(g.cpuCores) cores, \(g.memoryMiB) MiB; shim \(g.shimMode ?? "?"); host override \(g.hostOverride ?? "?"); console \(g.guestSignIn ?? "?")") }
    print("  weights    \(MLXWorkload.weightsFile)  sha256 \(r.weightsSHA256)")
    print("  tool       \(r.tool)  \(r.runtime)  sha256 \(r.toolSHA256)")
    if let o = r.output {
        for (n, t) in o.trials.enumerated() { print("  trial \(n + 1)    prompt \(rate(t.promptRate)) t/s, generation \(rate(t.generationRate)) t/s, peak memory \(rate(t.peakMemoryGB)) GB, \(rate(t.seconds)) s") }
        print("  averages   prompt \(rate(o.promptRate)) t/s, generation \(rate(o.generationRate)) t/s, peak memory \(rate(o.peakMemoryGB)) GB  (\(o.promptTokens) prompt tokens, \(o.generatedTokens) generated)")
    }
    print("  GPU        \(r.gpuProcess ?? "?"): \(r.gpuSeconds.map { String(format: "%.1f s on the GPU", $0) } ?? "not read")")
    let f = r.findings
    print("  findings   \(f.isEmpty ? "the pinned workload, on the GPU" : f.joined(separator: "\n             "))")
    if let folder { print("  files      \(folder.path)") }
}

/// The exit status of a run: a failed check is a failure, an unverified one is a state.
func finish(_ record: QualificationRecord, json: Bool, store: QualificationStore) throws {
    if json { try printJSON(record) } else { show(record, folder: store.folder(record.id)) }
    if record.result.grade == .fail { exit(1) }
}

func initCommand(_ argv: [String]) throws {
    let a = try Arguments(argv, options: ["llama-bench", "model", "snapshot"], flags: ["json"])
    guard a.positional.isEmpty else { throw UTMError("usage: utm-cli \(qualifyUsage.split(separator: "\n")[0])", code: 2) }
    let s = Session()
    let qualifier = Qualifier(runner: s.runner, data: s.data)
    qualifier.progress = say
    // Initialization happens once. Afterwards the records are shown, and any new run is the owner's own choice.
    // A native run that ended without both rates measured nothing: initialization is still owed. One that did
    // measure stands, whatever was run after it.
    if let have = qualifier.store.measuredNative() {
        say("this Mac was initialized: native Metal was measured as \(have.id). A new run is voluntary: utm-cli qualify native …")
        let summary = QualificationSummary.of(latest: qualifier.store.latest())
        if a.flag("json") { try printJSON(summary) } else { show(summary) }
        return
    }
    try requireUTM()
    say("UTM \((try? s.utm.version()) ?? "?") answers; data in \(s.data.root.path)")
    for folder in [s.data.cache, s.data.work, s.data.instances, qualifier.store.directory] { try Files.makeDirectory(folder, mode: 0o755) }
    let record = try qualifier.native(tool: URL(fileURLWithPath: try a.required("llama-bench")), model: URL(fileURLWithPath: try a.required("model")),
                                      reference: ReferenceReader(runner: s.runner, snapshotFile: a.value("snapshot").map { URL(fileURLWithPath: $0) }))
    if a.flag("json") { try printJSON(record) } else {
        show(record, folder: qualifier.store.folder(record.id))
        show(QualificationSummary.of(latest: qualifier.store.latest()))
        say("the guest paths are measured in a running instance: utm-cli qualify guest <name> …")
    }
    if record.result.grade == .fail { exit(1) }
}

func qualifyCommand(_ argv: [String]) throws {
    guard let verb = argv.first else { throw UTMError("usage:\n\(qualifyUsage)", code: 2) }
    let rest = Array(argv.dropFirst())
    let s = Session()
    let qualifier = Qualifier(runner: s.runner, data: s.data)
    qualifier.progress = say
    switch verb {
    case "native":
        let a = try Arguments(rest, options: ["llama-bench", "model", "snapshot"], flags: ["json", "cpu"])
        let record = try qualifier.native(tool: URL(fileURLWithPath: try a.required("llama-bench")), model: URL(fileURLWithPath: try a.required("model")), cpu: a.flag("cpu"),
                                          reference: ReferenceReader(runner: s.runner, snapshotFile: a.value("snapshot").map { URL(fileURLWithPath: $0) }))
        try finish(record, json: a.flag("json"), store: qualifier.store)
    case "guest":
        let a = try Arguments(rest, options: ["llama-bench", "container-image", "model"], flags: ["json", "cpu", "no-shim"])
        let name = try one(a, "qualify guest <name> …")
        let tool: GuestTool
        switch (a.value("llama-bench"), a.value("container-image")) {
        case (let p?, nil): tool = .program(p)
        case (nil, let i?): tool = .container(i)
        default: throw UTMError("name the tool with --llama-bench <path in the guest> or --container-image <image>, one of the two", code: 2)
        }
        try requireUTM()
        let record = try s.copies.qualify(name, tool: tool, model: try a.required("model"), shim: !a.flag("no-shim"), cpu: a.flag("cpu"), qualifier: qualifier)
        try finish(record, json: a.flag("json"), store: qualifier.store)
    case "show":
        let a = try Arguments(rest, options: [], flags: ["json", "all"])
        if let id = a.positional.first {
            // The result is calculated again from the stored input, for a person and for a program alike.
            let stored = try qualifier.store.load(id), record = QualificationRecord(id: stored.id, input: stored.input, files: stored.files)
            if a.flag("json") { try printJSON(record) } else { show(record, folder: qualifier.store.folder(id)) }
        } else if a.flag("all") {
            let all = qualifier.store.all().map { QualificationRecord(id: $0.id, input: $0.input, files: $0.files) }
            if a.flag("json") { try printJSON(AllRuns(records: all, mlx: qualifier.store.mlx())) } else {
                for r in all { let again = Qualification.evaluate(r.input); print("\(r.id)  \(again.grade.rawValue)  \(again.reasons.first ?? "")") }
                for m in qualifier.store.mlx() { print("\(m.id)  mlx  prompt \(rate(m.output?.promptRate)) t/s, generation \(rate(m.output?.generationRate)) t/s") }
            }
        } else {
            let latest = qualifier.store.latest(), summary = QualificationSummary.of(latest: latest)
            if a.flag("json") { try printJSON(summary) } else {
                show(summary)
                for path in QualificationPath.qualifying { if let r = latest[path] { print(""); show(r, folder: qualifier.store.folder(r.id)) } }
                if let m = qualifier.store.mlx().last { print(""); show(m, folder: qualifier.store.folder(m.id)) }
            }
        }
    case "evaluate":
        let a = try Arguments(rest, options: [], flags: ["json"])
        let file = try one(a, "qualify evaluate <record.json>")
        let record = try Files.readJSON(QualificationRecord.self, from: URL(fileURLWithPath: file))
        // Calculated again from the recorded input; the verdict in the file is not read.
        let result = Qualification.evaluate(record.input)
        if a.flag("json") { try printJSON(result) } else { show(QualificationRecord(id: record.id, input: record.input, files: record.files), folder: nil) }
        if result != record.result { say("note: the file's own verdict differs from this calculation") }
    case "mlx":
        let a = try Arguments(rest, options: ["benchmark", "model"], flags: ["json", "shim"])
        let record: MLXRecord
        if let name = a.positional.first {
            try requireUTM()
            record = try s.copies.mlxBenchmark(name, benchmark: try a.required("benchmark"), model: try a.required("model"), shim: a.flag("shim"), qualifier: qualifier)
        } else {
            record = try qualifier.mlxNative(benchmark: URL(fileURLWithPath: try a.required("benchmark")), model: URL(fileURLWithPath: try a.required("model")))
        }
        if a.flag("json") { try printJSON(record) } else { show(record, folder: qualifier.store.folder(record.id)) }
        if !record.failures.isEmpty { exit(1) }
    default: throw UTMError("usage:\n\(qualifyUsage)", code: 2)
    }
}
