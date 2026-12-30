import Foundation
import Testing
@testable import UTMCore

// Hardware qualification: the rules are deterministic, so every case here is a recorded input and the result
// that must follow from it. The fixtures under Tests/fixtures/qualification are real output of the reference
// benchmark on the tested Mac, with local paths and instance names replaced.

enum Q {
    static let fixtures = Fixture.repository.appendingPathComponent("Tests/fixtures/qualification")
    static func text(_ name: String) throws -> String { try String(contentsOf: fixtures.appendingPathComponent(name), encoding: .utf8) }
    static func record(_ name: String) throws -> QualificationRecord { try Files.readJSON(QualificationRecord.self, from: fixtures.appendingPathComponent("records/\(name).json")) }
    /// What "kill -0" says of a process that is not there.
    static let gone = ProcessResult(status: 1, stderr: "kill: 4242: No such process\n")
    static let mac = HostHardware(chip: "M4", gpuCores: 10, cpuCores: 10, memoryGiB: 16, model: "Mac16,1", hostOS: "macOS 27.3 (26C62)")

    /// A run of the reference workload with the given average rates; everything else as a real run has it.
    static func bench(pp: Double, tg: Double, prompt: Int = 512, generated: Int = 128, repetitions: Int = 5, type: String = "llama 7B Q4_0") -> LlamaBenchOutput {
        func test(_ p: Int, _ n: Int, _ rate: Double, tokens: Int) -> LlamaBenchOutput.Test {
            LlamaBenchOutput.Test(promptTokens: p, generatedTokens: n, averageRate: rate, deviation: 0.1, rates: Array(repeating: rate, count: repetitions),
                                  nanoseconds: Array(repeating: Double(tokens) / rate * 1e9, count: repetitions), taken: "2026-12-30T09:00:00Z")
        }
        return LlamaBenchOutput(buildCommit: "d2413cefa", buildNumber: 13526, backends: "MTL,BLAS", gpuInfo: "Apple M4", cpuInfo: "Apple M4", modelType: type, modelSize: 3_791_273_984,
                                gpuLayers: 99, settings: ["n_threads": "4"], tests: [test(prompt, 0, pp, tokens: prompt), test(0, generated, tg, tokens: generated)])
    }
    /// Evidence of a run that really was on the GPU of its path, for the time its tests took.
    static func evidence(_ path: QualificationPath, bench: LlamaBenchOutput) -> WorkloadEvidence {
        let seconds = bench.tests.reduce(0) { $0 + $1.seconds }
        let linux = path.guest?.isLinux == true
        return WorkloadEvidence(layersOnGPU: 33, layersTotal: 33, device: linux ? "using device Vulkan0 (Virtio-GPU Venus (Apple M4))" : "using device MTL0 (Apple M4)",
                                deviceBufferMiB: 3545.33, otherBufferMiB: 70.31, lines: [], shimLoaded: path.guest == .macos ? (path == .macosGuestMetalShim) : nil,
                                process: "llama-bench", gpuProcess: "llama-bench", gpuSeconds: 0.9 * seconds)
    }
    static let workload = WorkloadIdentity(modelFile: ReferenceWorkload.modelFile, modelSHA256: ReferenceWorkload.modelSHA256, tool: "/opt/llama-bench", toolSHA256: String(repeating: "a", count: 64),
                                           toolRevision: "version: 1.2.0-dev (build 13526, commit d2413cefa)", arguments: ReferenceWorkload.arguments())
    static func reference(pp: Double = 200, tg: Double = 20) -> ReferenceSelection {
        ReferenceSelection(status: .found, source: ReferenceSource(kind: "original", location: ReferenceSource.originalURL, read: "2026-12-30T09:00:00Z", bodySHA256: String(repeating: "b", count: 64), dated: nil),
                           consulted: ["original: read"], row: ReferenceRow(chip: "M4", bandwidthGBs: 120, gpuCores: 10, promptRate: pp, generationRate: tg, revision: "8e672ef", marker: "✅"), reason: "the row")
    }
    static func native(pp: Double, tg: Double, reference: ReferenceSelection? = Q.reference()) -> QualificationInput {
        let b = bench(pp: pp, tg: tg)
        return QualificationInput(path: .nativeMetal, taken: "2026-12-30T09:00:00Z", hardware: mac, workload: workload, bench: b, evidence: evidence(.nativeMetal, bench: b), reference: reference)
    }
    static func guest(_ path: QualificationPath, pp: Double, tg: Double, memoryMiB: Int = 8192) -> QualificationInput {
        let b = bench(pp: pp, tg: tg), kind = path.guest!
        return QualificationInput(path: path, taken: "2026-12-30T09:00:00Z", hardware: mac,
                                  guest: GuestConfiguration(kind: kind, system: "guest", base: "base-r1", baseTreeSHA256: String(repeating: "c", count: 64), cpuCores: 4, memoryMiB: memoryMiB,
                                                            virtualization: kind.isLinux ? "qemu-hvf" : "apple-virtualization"),
                                  workload: workload, bench: b, evidence: evidence(path, bench: b),
                                  baseline: NativeBaseline(record: "native-metal-x", hardware: mac, modelSHA256: ReferenceWorkload.modelSHA256, promptRate: 200, generationRate: 20, gpuVerified: true, referenceValid: true))
    }
    static func grade(_ i: QualificationInput) -> QualificationGrade { Qualification.evaluate(i).grade }
}

@Suite struct QualificationThresholdBoundaries {
    @Test func nativeMetalPassesAtNinetyPercentAndWarnsJustBelow() {
        #expect(Q.grade(Q.native(pp: 180, tg: 18)) == .pass)                 // exactly 90% of 200 and of 20
        #expect(Q.grade(Q.native(pp: 179.99, tg: 18)) == .warning)
        #expect(Q.grade(Q.native(pp: 180, tg: 17.999)) == .warning)
    }
    @Test func nativeMetalWarnsFromEightyPercentAndFailsJustBelow() {
        #expect(Q.grade(Q.native(pp: 160, tg: 16)) == .warning)              // exactly 80%
        #expect(Q.grade(Q.native(pp: 159.99, tg: 16)) == .fail)
        #expect(Q.grade(Q.native(pp: 160, tg: 15.999)) == .fail)
    }
    @Test func eachNativeMetricIsGradedByItselfAndTheWorseGradeGoverns() {
        let r = Qualification.evaluate(Q.native(pp: 250, tg: 17))            // 125% and 85%
        #expect(r.metrics.map(\.grade) == [.pass, .warning] && r.grade == .warning && r.qualifies)
        let f = Qualification.evaluate(Q.native(pp: 150, tg: 30))            // 75% and 150%
        #expect(f.metrics.map(\.grade) == [.fail, .pass] && f.grade == .fail && !f.qualifies)
    }
    @Test func aGainAboveOneHundredPercentIsKeptInFull() {
        let r = Qualification.evaluate(Q.native(pp: 254.57, tg: 24.98, reference: Q.reference(pp: 221.29, tg: 24.11)))
        #expect(r.grade == .pass)
        #expect(abs(r.metrics[0].ratioPercent! - 115.0391) < 0.001 && abs(r.metrics[0].deviationPercent! - 15.0391) < 0.001)
        #expect(abs(r.metrics[1].ratioPercent! - 103.6084) < 0.001)
        let g = Qualification.evaluate(Q.guest(.ubuntuGuestVenus, pp: 230, tg: 21))
        #expect(g.grade == .pass && g.metrics[0].ratioPercent == 115 && g.metrics[1].ratioPercent == 105)
    }
    @Test func theMacOSGuestNeedsEightyPercentOfNativeOnBothMetrics() {
        #expect(Q.grade(Q.guest(.macosGuestMetalShim, pp: 160, tg: 16)) == .pass)
        #expect(Q.grade(Q.guest(.macosGuestMetalShim, pp: 159.99, tg: 16)) == .fail)
        #expect(Q.grade(Q.guest(.macosGuestMetalShim, pp: 160, tg: 15.999)) == .fail)
    }
    @Test(arguments: [QualificationPath.ubuntuGuestVenus, .debianGuestVenus])
    func aLinuxGuestNeedsSixtyPercentForPromptsAndEightyForGeneration(path: QualificationPath) {
        #expect(Q.grade(Q.guest(path, pp: 120, tg: 16)) == .pass)
        #expect(Q.grade(Q.guest(path, pp: 119.99, tg: 16)) == .fail)
        #expect(Q.grade(Q.guest(path, pp: 120, tg: 15.999)) == .fail)
        // Between the two minimums: enough for prompts, which would not be enough for generation.
        #expect(Q.grade(Q.guest(path, pp: 130, tg: 20)) == .pass)
    }
    @Test func aThresholdIsAppliedBeforeRounding() {
        // 79.996% would print as 80.00%.
        let r = Qualification.evaluate(Q.guest(.macosGuestMetalShim, pp: 159.992, tg: 20))
        #expect(r.grade == .fail && String(format: "%.2f", r.metrics[0].ratioPercent!) == "80.00")
        #expect(Q.grade(Q.native(pp: 179.9999, tg: 20)) == .warning)
    }
    @Test func aGuestHasNoWarningBand() {
        #expect(Qualification.evaluate(Q.guest(.debianGuestVenus, pp: 121, tg: 16.1)).metrics.allSatisfy { $0.grade == .pass })
    }
}

@Suite struct ReferenceSources {
    static let source = ReferenceSource(kind: "original", location: ReferenceSource.originalURL, read: "2026-12-30T09:00:00Z", bodySHA256: "x", dated: nil)
    static func original() throws -> ReferenceReading { .available(source, body: try Q.text("opening-post-summary.md")) }
    static func snapshot() throws -> ReferenceReading {
        let text = try String(contentsOf: Fixture.repository.appendingPathComponent("docs/llama-bench-4167-2026-12-26.md"), encoding: .utf8)
        return .available(ReferenceSource(kind: "snapshot", location: "docs/llama-bench-4167-2026-12-26.md", read: "2026-12-30T09:00:00Z", bodySHA256: "y", dated: nil), body: text)
    }

    @Test func theOriginalIsUsedWhenItCanBeReadAndTheSnapshotIsNotConsulted() throws {
        var asked = false
        let s = ReferenceSelection.select(chip: "M4", gpuCores: 10, original: try Self.original()) { asked = true; return .unavailable("not asked") }
        #expect(s.status == .found && s.source?.kind == "original" && !asked)
        #expect(s.promptRate == 221.29 && s.generationRate == 24.11 && s.row?.bandwidthGBs == 120 && s.row?.revision == "8e672ef")
        #expect(s.consulted == ["original: read"])
    }
    @Test func theOpeningPostIsReadWithItsCarriageReturnsAndEveryRowOfItsSummary() throws {
        let rows = try #require(ReferenceTable.parseOriginal(try Q.text("opening-post-summary.md")))
        #expect(rows.count == 42)
        #expect(rows.first == ReferenceRow(chip: "M1", bandwidthGBs: 68, gpuCores: 7, promptRate: 107.81, generationRate: 14.19, revision: "8e672ef", marker: "✅"))
        #expect(rows.contains(ReferenceRow(chip: "M5 Pro", bandwidthGBs: 307, gpuCores: 16, promptRate: 1340.44, generationRate: 67.59, revision: "60081bb", marker: "✅")))
        // A row that ends after the core count has no rates.
        #expect(rows.contains(ReferenceRow(chip: "M4", bandwidthGBs: 120, gpuCores: 8, promptRate: nil, generationRate: nil, revision: nil, marker: "🟥")))
    }
    @Test func theSnapshotStandsInOnlyWhenTheOriginalCannotBeRead() throws {
        let s = ReferenceSelection.select(chip: "M4", gpuCores: 10, original: .unavailable("the request failed with status 22"), snapshot: { try! Self.snapshot() })
        #expect(s.status == .found && s.source?.kind == "snapshot" && s.source?.dated == "2026-12-26")
        #expect(s.promptRate == 221.29 && s.generationRate == 24.11)
        #expect(s.consulted == ["original: unavailable (the request failed with status 22)", "snapshot: read, captured 2026-12-26"])
    }
    @Test func theSnapshotHoldsTheSameRatesAsTheOriginal() throws {
        guard case .available(_, let body) = try Self.snapshot() else { return }
        let snapshot = try #require(ReferenceTable.parseSnapshot(body)).rows, original = try #require(ReferenceTable.parseOriginal(try Q.text("opening-post-summary.md")))
        #expect(snapshot.count == original.count)
        for (a, b) in zip(snapshot, original) { #expect(a.chip == b.chip && a.gpuCores == b.gpuCores && a.promptRate == b.promptRate && a.generationRate == b.generationRate) }
    }
    @Test func withBothSourcesUnavailableTheMeasurementsStayAndTheRunIsUnverified() {
        let s = ReferenceSelection.select(chip: "M4", gpuCores: 10, original: .unavailable("no network"), snapshot: { .unavailable("no network") })
        #expect(s.status == .unavailable && s.source == nil && s.promptRate == nil)
        let r = Qualification.evaluate(Q.native(pp: 254, tg: 25, reference: s))
        #expect(r.grade == .unverified && !r.qualifies)
        #expect(r.metrics.map(\.measured) == [254, 25] && r.metrics.allSatisfy { $0.ratioPercent == nil && $0.grade == .unverified })
        #expect(r.reasons.first == "no comparison: neither the original nor the snapshot could be read")
        #expect(r.gpu.status == "verified")
    }
    @Test func anOriginalWithoutTheRowIsTheAnswerAndNeitherTheSnapshotNorASimilarChipStandsIn() throws {
        var asked = false
        // The table has M4 with 10 GPU cores; a Mac with 8 has its own row, which is empty.
        let eight = ReferenceSelection.select(chip: "M4", gpuCores: 8, original: try Self.original()) { asked = true; return try! Self.snapshot() }
        #expect(eight.status == .incomplete && eight.promptRate == nil && !asked)
        // A chip the table does not list at all.
        let none = ReferenceSelection.select(chip: "M7", gpuCores: 10, original: try Self.original()) { asked = true; return try! Self.snapshot() }
        #expect(none.status == .noRow && none.row == nil && !asked)
        #expect(Q.grade(Q.native(pp: 300, tg: 30, reference: none)) == .unverified)
        // The same chip name with another core count is another row.
        #expect(ReferenceSelection.select(chip: "M4 Pro", gpuCores: 18, original: try Self.original(), snapshot: { .unavailable("") }).status == .noRow)
    }
    @Test func aRowWithOnlyOneOfTheTwoRatesIsIncomplete() {
        let body = "  | BW <br> [GB/s] | GPU <br> Cores | Q4_0 PP <br> [t/s] | Q4_0 TG <br> [t/s] | commit\n-- | -- | -- | -- | -- | --\n✅ M9 [^9] | 100 | 10 | 300.5 |  | abc1234\n"
        let s = ReferenceSelection.select(chip: "M9", gpuCores: 10, original: .available(Self.source, body: body), snapshot: { .unavailable("") })
        #expect(s.status == .incomplete && s.row?.promptRate == 300.5 && s.row?.generationRate == nil && s.promptRate == nil)
        #expect(Q.grade(Q.native(pp: 300, tg: 30, reference: s)) == .unverified)
    }
    @Test func anOriginalThatWasReadAndHasNoTableDoesNotFallBackToTheSnapshot() {
        var asked = false
        let s = ReferenceSelection.select(chip: "M4", gpuCores: 10, original: .available(Self.source, body: "The post was edited and holds a picture now.")) { asked = true; return .unavailable("") }
        #expect(s.status == .noTable && !asked && s.source?.kind == "original")
    }
    @Test func aSnapshotWithoutItsCaptureDateOrItsLinkToTheOriginalIsNotUsed() throws {
        guard case .available(let source, let body) = try Self.snapshot() else { return }
        for broken in [body.replacingOccurrences(of: "opening post on 2026-12-26", with: "opening post"), body.replacingOccurrences(of: ReferenceSource.originalURL, with: "the discussion")] {
            let s = ReferenceSelection.select(chip: "M4", gpuCores: 10, original: .unavailable("offline"), snapshot: { .available(source, body: broken) })
            #expect(s.status == .unavailable && s.promptRate == nil)
        }
    }
    @Test func twoRowsForOneChipAndCoreCountAreAmbiguous() {
        let body = "  | BW <br> [GB/s] | GPU <br> Cores | Q4_0 PP <br> [t/s] | Q4_0 TG <br> [t/s] | commit\n✅ M9 | 100 | 10 | 300 | 30 | a\n✅ M9 | 150 | 10 | 310 | 40 | a\n"
        #expect(ReferenceSelection.select(chip: "M9", gpuCores: 10, original: .available(Self.source, body: body), snapshot: { .unavailable("") }).status == .ambiguous)
    }
}

@Suite struct GPUEvidenceRules {
    @Test func aMatchingRunIsVerifiedOnEveryPathFromItsRecordedInput() throws {
        for (name, backend) in [("native-metal", "metal"), ("macos-guest-metal-shim", "metal-shim"), ("ubuntu-guest-vulkan-venus", "vulkan-venus")] {
            let record = try Q.record(name), result = Qualification.evaluate(record.input)
            #expect(result.gpu.status == "verified" && result.gpu.observedBackend == backend && result.grade == .pass && result.qualifies)
            // The stored verdict is what the stored input gives.
            #expect(result == record.result)
        }
    }
    @Test func aRegressionFailsWithTheGPUStillVerifiedAndSaysByHowMuch() {
        let r = Qualification.evaluate(Q.guest(.ubuntuGuestVenus, pp: 100, tg: 20))
        #expect(r.grade == .fail && r.gpu.status == "verified")
        #expect(r.reasons.first == "PP512: 50.00% of native Metal on this Mac, below the minimum of 60%")
        #expect(r.metrics[0].measured == 100 && r.metrics[0].baseline == 200)
    }
    @Test func aMissingReferenceLeavesAVerifiedGPURunUnverifiedAsAQualification() {
        let r = Qualification.evaluate(Q.native(pp: 254, tg: 25, reference: nil))
        #expect(r.grade == .unverified && r.gpu.status == "verified" && r.reasons.first == "no comparison: no reference was looked up")
        var g = Q.guest(.macosGuestMetalShim, pp: 200, tg: 20); g.baseline = nil
        #expect(Qualification.evaluate(g).reasons.first == "no comparison: no native Metal run on this Mac to compare with")
    }
    @Test func aConfigurationMismatchIsNotAReferenceRunWhateverItsSpeed() {
        var other = Q.native(pp: 400, tg: 40); other.workload.modelSHA256 = String(repeating: "0", count: 64)
        #expect(Q.grade(other) == .unverified && Qualification.evaluate(other).reasons[0].hasPrefix("not a reference run: the model is not the reference file"))
        var tokens = Q.native(pp: 400, tg: 40); tokens.bench = Q.bench(pp: 400, tg: 40, generated: 256)
        #expect(Qualification.evaluate(tokens).reasons == ["not a reference run: the generation test produced 256 tokens, not 128"])
        var reps = Q.native(pp: 400, tg: 40); reps.bench = Q.bench(pp: 400, tg: 40, repetitions: 3); reps.evidence = Q.evidence(.nativeMetal, bench: reps.bench!)
        #expect(Qualification.evaluate(reps).reasons.count == 2 && Q.grade(reps) == .unverified)
        var quant = Q.native(pp: 400, tg: 40); quant.bench = Q.bench(pp: 400, tg: 40, type: "llama 7B Q8_0")
        #expect(Q.grade(quant) == .unverified)
        var warm = Q.native(pp: 400, tg: 40); warm.workload.arguments.append("--no-warmup")
        #expect(Q.grade(warm) == .unverified)
        // A guest below 8 GB is never a reference run.
        #expect(Qualification.evaluate(Q.guest(.debianGuestVenus, pp: 200, tg: 20, memoryMiB: 6144)).reasons == ["not a reference run: the guest has 6144 MiB; a reference run needs at least 8192 MiB"])
        // The guest of another kind than the path, another Mac's native run, another model in the native run.
        var kind = Q.guest(.ubuntuGuestVenus, pp: 200, tg: 20); kind.guest?.kind = .debian
        #expect(Q.grade(kind) == .unverified)
        var elsewhere = Q.guest(.ubuntuGuestVenus, pp: 200, tg: 20)
        elsewhere.baseline = NativeBaseline(record: "n", hardware: HostHardware(chip: "M4 Pro", gpuCores: 16, cpuCores: 12, memoryGiB: 24, model: "Mac16,8", hostOS: "macOS 27.3"), modelSHA256: ReferenceWorkload.modelSHA256, promptRate: 200, generationRate: 20, gpuVerified: true, referenceValid: true)
        #expect(Qualification.evaluate(elsewhere).reasons == ["no comparison: the native run was measured on another Mac"])
        var unproven = Q.guest(.ubuntuGuestVenus, pp: 200, tg: 20)
        unproven.baseline = NativeBaseline(record: "n", hardware: Q.mac, modelSHA256: ReferenceWorkload.modelSHA256, promptRate: 200, generationRate: 20, gpuVerified: false, referenceValid: true)
        #expect(Qualification.evaluate(unproven).reasons == ["no comparison: the native run's own GPU check is not verified"])
        // A tool that failed is no run.
        var failed = Q.native(pp: 400, tg: 40); failed.failures = ["llama-bench ended with status 1"]
        #expect(Q.grade(failed) == .unverified)
        var empty = Q.native(pp: 400, tg: 40); empty.bench = nil
        #expect(Qualification.evaluate(empty).reasons.contains("not a reference run: llama-bench gave no result"))
    }
    @Test func ambiguousOrMissingEvidenceLeavesTheGPUClaimUnverifiedAtAnySpeed() {
        func gpu(_ change: (inout WorkloadEvidence) -> Void, path: QualificationPath = .nativeMetal) -> QualificationResult {
            var i = path == .nativeMetal ? Q.native(pp: 400, tg: 40) : Q.guest(path, pp: 400, tg: 40)
            change(&i.evidence)
            return Qualification.evaluate(i)
        }
        for r in [gpu { $0.layersOnGPU = nil }, gpu { $0.device = nil }, gpu { $0.deviceBufferMiB = nil }, gpu { $0.gpuSeconds = nil },
                  gpu { $0.deviceBufferMiB = 1000 },                                    // most of the weights are somewhere else
                  gpu { $0.gpuSeconds = 0.5 },                                          // GPU time far below the measured time
                  gpu { $0.device = "using device Vulkan0 (Some Other GPU)" },           // not the device of the path
                  gpu({ $0.shimLoaded = nil }, path: .macosGuestMetalShim),             // the shim could not be told
                  gpu({ $0.shimLoaded = false }, path: .macosGuestMetalShim),           // ran on stock Metal, not what the path measures
                  gpu({ $0.device = "using device MTL0 (Apple M4)" }, path: .ubuntuGuestVenus)] {
            #expect(r.gpu.status == "unverified" && r.grade == .unverified && !r.qualifies)
            #expect(r.reasons.first?.hasPrefix("GPU use is not verified: ") == true)
            // The measurements are still there.
            #expect(r.metrics.map(\.measured) == [400, 40])
        }
        // A reason is passed on when one is known.
        let noted = gpu { $0.gpuSeconds = nil; $0.gpuNote = "no render-server worker appeared during the run" }
        #expect(noted.gpu.reasons.last == "no render-server worker appeared during the run")
    }
    @Test func aSilentCPUFallbackFailsTheGPUCheckEvenWhenTheSpeedWouldPass() {
        func fallback(_ change: (inout WorkloadEvidence) -> Void) -> QualificationResult { var i = Q.guest(.debianGuestVenus, pp: 400, tg: 40); change(&i.evidence); return Qualification.evaluate(i) }
        let none = fallback { $0.layersOnGPU = 0 }
        #expect(none.grade == .fail && none.gpu.status == "failed" && none.gpu.observedBackend == "cpu" && none.reasons.first == "GPU check failed: CPU fallback: no layer ran on the GPU")
        let part = fallback { $0.layersOnGPU = 20 }
        #expect(part.grade == .fail && part.reasons.first == "GPU check failed: CPU fallback for 13 of 33 layers")
        let software = fallback { $0.device = "using device Vulkan0 (llvmpipe (LLVM 19.1.7, 128 bits))" }
        #expect(software.grade == .fail && software.gpu.observedBackend == "cpu")
        // Every layer "offloaded" and the weights in host memory: what stock Metal does in a macOS guest.
        let repacked = fallback { $0.deviceBufferMiB = 1.3; $0.otherBufferMiB = 3614.62 }
        #expect(repacked.grade == .fail && repacked.gpu.status == "failed" && repacked.gpu.observedBackend == "cpu")
        #expect(repacked.reasons.first == "GPU check failed: CPU fallback: 3615 MiB of the weights are in host memory buffers, not on the device")
        // It fails even when the run was no reference run for another reason too.
        var both = Q.guest(.debianGuestVenus, pp: 400, tg: 40, memoryMiB: 4096); both.evidence.layersOnGPU = 0
        #expect(Q.grade(both) == .fail)
    }
    @Test func aCPUControlIsVerifiedAsCPUAndNeverQualifies() throws {
        let record = try Q.record("native-cpu"), r = Qualification.evaluate(record.input)
        #expect(r.gpu.status == "verified" && r.gpu.observedBackend == "cpu" && r.grade == .unverified && !r.qualifies && r == record.result)
        #expect(r.metrics.allSatisfy { $0.measured != nil && $0.ratioPercent == nil })
        // No layer on the GPU, and yet GPU work of the measured process: that is not a CPU-only run.
        var mixed = record.input; mixed.evidence.gpuSeconds = 14; mixed.evidence.gpuProcess = "render-server worker 7"
        let m = Qualification.evaluate(mixed)
        #expect(m.gpu.status == "unverified" && m.gpu.reasons.last?.hasSuffix("not a CPU-only run") == true && m.grade == .unverified)
        mixed.evidence.gpuSeconds = 1
        #expect(Qualification.evaluate(mixed).gpu.observedBackend == "cpu")
        var stock = Q.guest(.macosGuestStockMetal, pp: 100, tg: 10)
        #expect(Qualification.evaluate(stock).gpu.observedBackend == "metal" && Q.grade(stock) == .unverified)
        stock.evidence.shimLoaded = true
        #expect(Qualification.evaluate(stock).gpu.status == "unverified")
    }
    @Test func theInputIsPreservedThroughItsRecordAndGivesTheSameResultAgain() throws {
        for name in ["native-metal", "native-cpu", "macos-guest-metal-shim", "ubuntu-guest-vulkan-venus"] {
            let record = try Q.record(name)
            let again = try JSONDecoder().decode(QualificationRecord.self, from: try JSONEncoder().encode(record))
            #expect(again == record && Qualification.evaluate(again.input) == record.result)
            #expect(record.input.bench?.tests.allSatisfy { $0.rates.count == 5 && $0.nanoseconds.count == 5 } == true)
            #expect(Names.sha256(record.input.workload.modelSHA256) && Names.sha256(record.input.workload.toolSHA256) && Names.sha256(record.files["bench.json"] ?? ""))
        }
    }
    @Test func aPathWithoutAValidReferenceBenchmarkIsUnverifiedInTheSummary() throws {
        let native = try Q.record("native-metal"), ubuntu = try Q.record("ubuntu-guest-vulkan-venus")
        let s = QualificationSummary.of(latest: [.nativeMetal: native, .ubuntuGuestVenus: ubuntu])
        #expect(s.lines.map(\.path) == QualificationPath.qualifying)
        #expect(s.lines.map(\.grade) == [.pass, .unverified, .pass, .unverified])
        #expect(s.lines[1].reason == "no reference benchmark was recorded for this path" && s.lines[3].record == nil)
        #expect(QualificationSummary.of(latest: [:]).lines.allSatisfy { $0.grade == .unverified })
    }
    @Test func theGuestsOfARecordCarryTheirConfigurationApartFromTheApplication() throws {
        let mac = try #require(try Q.record("macos-guest-metal-shim").input.guest)
        #expect(mac.kind == .macos && mac.memoryMiB == 8192 && mac.virtualization == "apple-virtualization" && mac.shimMode == "on" && Names.sha256(mac.shimRevision ?? ""))
        #expect(mac.hostOverride == "ForceUnrestrictedDeviceFeatureLevel=1" && mac.guestSignIn == "vmuser" && mac.base == "macos-27-arm64-r1")
        let ubuntu = try #require(try Q.record("ubuntu-guest-vulkan-venus").input.guest)
        #expect(ubuntu.kind == .ubuntu && ubuntu.virtualization == "qemu-hvf" && ubuntu.shimMode == nil && Names.sha256(ubuntu.baseTreeSHA256))
        // Nothing of an application, a model choice of the user or an environment is in a record.
        let text = try Q.text("records/macos-guest-metal-shim.json")
        #expect(!text.contains("application") && !text.contains("MODEL_PATH"))
    }
}

@Suite struct QualificationParsers {
    @Test func llamaBenchOutputIsReadAsTheToolWroteIt() throws {
        let b = try LlamaBenchOutput.parse(Data(try Q.text("llama-bench-native-metal.json").utf8))
        #expect(b.buildCommit == "d2413cefa" && b.buildNumber == 13526 && b.backends == "MTL,BLAS" && b.gpuInfo == "Apple M4" && b.modelType == "llama 7B Q4_0" && b.gpuLayers == 99)
        #expect(b.modelSize == 3_791_273_984 && b.tests.count == 2)
        let pp = try #require(b.promptTest), tg = try #require(b.generationTest)
        #expect(pp.promptTokens == 512 && tg.generatedTokens == 128 && pp.rates.count == 5 && tg.rates.count == 5)
        #expect(abs(pp.averageRate - pp.rates.reduce(0, +) / 5) < 0.5 && pp.seconds > 9 && tg.seconds > 20)
        #expect(b.settings["n_threads"] == "4" && b.settings["flash_attn"] == "-1" && b.settings["no_kv_offload"] == "false" && b.settings["n_batch"] == "2048")
        let v = try LlamaBenchOutput.parse(Data(try Q.text("llama-bench-ubuntu-guest-vulkan-venus.json").utf8))
        #expect(v.backends == "Vulkan" && v.gpuInfo == "Virtio-GPU Venus (Apple M4)" && v.buildCommit == "79513e8fb")
        #expect(throws: UTMError.self) { try LlamaBenchOutput.parse(Data("not json".utf8)) }
        #expect(throws: UTMError.self) { try LlamaBenchOutput.parse(Data("[{\"build_commit\":\"x\"}]".utf8)) }
    }
    @Test func theToolsLogSaysWhereTheLayersAndTheWeightsAre() throws {
        let native = WorkloadEvidence.fromLog(try Q.text("llama-bench-native-metal.log"))
        #expect(native.layersOnGPU == 33 && native.layersTotal == 33 && native.device?.contains("using device MTL0 (Apple M4)") == true && native.shimLoaded == nil)
        #expect(abs(native.deviceBufferMiB! - 3545.33) < 0.01 && abs(native.otherBufferMiB! - 70.31) < 0.01)
        let venus = WorkloadEvidence.fromLog(try Q.text("llama-bench-ubuntu-guest-vulkan-venus.log"))
        // "Vulkan_Host" is the guest's own memory, not the device.
        #expect(venus.layersOnGPU == 33 && venus.device?.contains("Virtio-GPU Venus (Apple M4)") == true && abs(venus.deviceBufferMiB! - 3545.33) < 0.01 && abs(venus.otherBufferMiB! - 70.31) < 0.01)
        let shim = WorkloadEvidence.fromLog(try Q.text("llama-bench-macos-guest-metal-shim.log"))
        #expect(shim.shimLoaded == true && shim.device?.contains("Apple Paravirtual device") == true && shim.layersOnGPU == 33)
        // The launcher's probe alone says nothing about the tool.
        #expect(WorkloadEvidence.fromLog("x [LumeMetalCapabilities] Enabled for metal-capabilities (appleFamilyMax=1009)").shimLoaded == nil)
        let cpu = WorkloadEvidence.fromLog(try Q.text("llama-bench-native-cpu.log"))
        #expect(cpu.layersOnGPU == 0 && cpu.layersTotal == 33 && cpu.deviceBufferMiB == 0 && cpu.otherBufferMiB! > 70)
        #expect(WorkloadEvidence.fromLog("nothing of the kind") == WorkloadEvidence())
    }
    @Test func gpuTimeIsReadForEachProcessFromTheRegistrysClientList() {
        let listing = """
        +-o AGXDeviceUserClient  <class AGXDeviceUserClient, id 0x1, !registered, !matched, active, busy 0, retain 6>
            {
              "AppUsage" = ({"API"="Metal","lastSubmittedTime"=532920443420791,"accumulatedGPUTime"=13273053708},{"API"="Metal","lastSubmittedTime"=0,"accumulatedGPUTime"=428385083})
              "IOUserClientCreator" = "pid 960, llama-bench"
            }
        +-o AGXDeviceUserClient  <class AGXDeviceUserClient, id 0x2>
            {
              "IOUserClientCreator" = "pid 421, WindowServer"
              "AppUsage" = ()
            }
        +-o AGXDeviceUserClient  <class AGXDeviceUserClient, id 0x3>
            {
              "IOUserClientCreator" = "pid 960, llama-bench"
              "AppUsage" = ({"API"="Metal","lastSubmittedTime"=1,"accumulatedGPUTime"=1000000000})
            }
        """
        let seconds = GPUClients.parse(listing)
        #expect(abs(seconds[960]! - 14.701438791) < 1e-6 && seconds[421] == 0 && seconds.count == 2)
        #expect(GPUClients.parse("").isEmpty)
    }
    @Test func aLinuxGuestsGPUWorkIsFoundInTheRenderWorkersOfItsOwnQEMU() {
        let listing = """
        100 1 /Applications/UTM.app/Contents/XPCServices/QEMUHelper.xpc/Contents/MacOS/QEMULauncher.app/Contents/MacOS/QEMULauncher /x/qemu -name a -uuid D6B82014-2A56-4DDA-AF05-A83280E133D5 -device virtio-rng-pci
        101 100 /Applications/UTM.app/Contents/XPCServices/QEMUHelper.xpc/Contents/MacOS/QEMURenderServer.app/Contents/MacOS/QEMURenderServer --socket-fd 28
        102 101 /Applications/UTM.app/Contents/XPCServices/QEMUHelper.xpc/Contents/MacOS/QEMURenderServer.app/Contents/MacOS/QEMURenderServer --worker
        200 1 /Applications/UTM.app/Contents/XPCServices/QEMUHelper.xpc/Contents/MacOS/QEMULauncher.app/Contents/MacOS/QEMULauncher /x/qemu -name b -uuid 11111111-2222-3333-4444-555555555555
        201 200 /Applications/UTM.app/Contents/XPCServices/QEMUHelper.xpc/Contents/MacOS/QEMURenderServer.app/Contents/MacOS/QEMURenderServer --socket-fd 28
        202 201 /Applications/UTM.app/Contents/XPCServices/QEMUHelper.xpc/Contents/MacOS/QEMURenderServer.app/Contents/MacOS/QEMURenderServer --worker
        """
        let mine = CopyManager.renderWorkers(of: "d6b82014-2a56-4dda-af05-a83280e133d5", in: listing)
        #expect(mine.qemu == 100 && mine.workers == [101, 102])
        #expect(CopyManager.renderWorkers(of: "99999999-0000-0000-0000-000000000000", in: listing).qemu == nil)
    }
    @Test func mlxBenchmarkOutputIsReadAndItsRecordNeverQualifies() throws {
        let text = """
        Running warmup..
        Timing with prompt_tokens=512, generation_tokens=128, batch_size=1.
        Trial 1:  prompt_tps=243.729, generation_tps=20.130, peak_memory=4.429, total_time=8.478
        Trial 2:  prompt_tps=240.956, generation_tps=21.401, peak_memory=4.429, total_time=8.122
        Trial 3:  prompt_tps=231.422, generation_tps=21.444, peak_memory=4.429, total_time=8.196
        Trial 4:  prompt_tps=228.555, generation_tps=22.034, peak_memory=4.429, total_time=8.065
        Trial 5:  prompt_tps=228.451, generation_tps=22.527, peak_memory=4.429, total_time=7.939
        Averages: prompt_tps=234.622, generation_tps=21.507, peak_memory=4.429
        """
        let o = try MLXBenchOutput.parse(text)
        #expect(o.promptTokens == 512 && o.generatedTokens == 128 && o.batchSize == 1 && o.trials.count == 5 && o.promptRate == 234.622 && o.generationRate == 21.507 && o.peakMemoryGB == 4.429)
        #expect(o.trials[4] == MLXBenchOutput.Trial(promptRate: 228.451, generationRate: 22.527, peakMemoryGB: 4.429, seconds: 7.939))
        #expect(throws: UTMError.self) { try MLXBenchOutput.parse("Running warmup..") }
        func record(weights: String = MLXWorkload.weightsSHA256, gpu: Double? = 35) -> MLXRecord {
            MLXRecord(id: "mlx-native-x", taken: "t", hardware: Q.mac, guest: nil, weightsSHA256: weights, tool: "mlx_lm.benchmark", toolSHA256: "t", runtime: "mlx 0.33.0 | mlx-lm 0.32.2",
                      arguments: MLXWorkload.arguments, output: o, gpuProcess: "p", gpuSeconds: gpu, files: [:], failures: [])
        }
        #expect(record().findings.isEmpty)
        #expect(record(weights: String(repeating: "0", count: 64)).findings.count == 1 && record(gpu: 1).findings.count == 1 && record(gpu: nil).findings.count == 1)
        // An MLX record is another type: nothing takes it for a qualification.
        #expect(QualificationSummary.of(latest: [:]).lines.count == 4 && MLXRecord.note.contains("qualifies nothing"))
    }
}

@Suite struct QualificationRuns {
    /// This Mac and the tool, as a scripted system: llama-bench writes the recorded output of a real run.
    static func system(bench: String, log: String, gpuSeconds: Double, original: String?, status: String = "0") -> ScriptedRunner {
        ScriptedRunner { executable, arguments in
            switch executable {
            case "/usr/sbin/sysctl":
                return ProcessResult(status: 0, stdout: ["machdep.cpu.brand_string": "Apple M4", "hw.memsize": "17179869184", "hw.ncpu": "10", "hw.model": "Mac16,1", "vm.swapusage": "total = 0.00M"][arguments.last ?? ""] ?? "")
            case "/usr/bin/sw_vers": return ProcessResult(status: 0, stdout: arguments == ["-productVersion"] ? "27.3" : "26C62")
            case "/usr/bin/memory_pressure": return ProcessResult(status: 0, stdout: "System-wide memory free percentage: 70%")
            case "/usr/sbin/ioreg":
                if arguments.contains("AGXAccelerator") { return ProcessResult(status: 0, stdout: "    \"gpu-core-count\" = 10\n") }
                return ProcessResult(status: 0, stdout: "+-o client\n  \"IOUserClientCreator\" = \"pid 4242, llama-bench\"\n  \"AppUsage\" = ({\"API\"=\"Metal\",\"accumulatedGPUTime\"=\(Int(gpuSeconds * 1e9))})\n")
            case "/usr/bin/curl":
                if arguments.last == ReferenceSource.originalAPI, let original {
                    let object: [String: Any] = ["body": original, "updated_at": "2026-12-12T20:30:21Z"]
                    return ProcessResult(status: 0, stdout: String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self))
                }
                return ProcessResult(status: 22, stderr: "curl: (22) The requested URL returned error: 503")
            case "/bin/bash":
                // "bash -c <script> bash <tool> <model> <folder> <arguments…>"
                let folder = URL(fileURLWithPath: arguments[5])
                try! Data(bench.utf8).write(to: folder.appendingPathComponent("bench.json")); try! Data(log.utf8).write(to: folder.appendingPathComponent("bench.log"))
                try! Data("4242\n".utf8).write(to: folder.appendingPathComponent("pid"))
                Thread.sleep(forTimeInterval: 1.5)      // long enough for one reading of the GPU clients
                try! Data("\(status)\n".utf8).write(to: folder.appendingPathComponent("status"))
                return ProcessResult(status: 0)
            default:
                return executable.hasSuffix("llama-bench") ? ProcessResult(status: 0, stdout: "version: 1.2.0-dev (build 13526, commit d2413cefa)\nbuilt with AppleClang") : nil
            }
        }
    }
    static func files(_ root: URL) throws -> (tool: URL, model: URL) {
        let tool = root.appendingPathComponent("llama-bench"), model = root.appendingPathComponent(ReferenceWorkload.modelFile)
        try Data("tool".utf8).write(to: tool); try Data("not the model".utf8).write(to: model)
        return (tool, model)
    }

    @Test func initializationMeasuresNativeMetalRecordsItAndComparesWithTheOriginal() throws {
        let root = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let runner = Self.system(bench: try Q.text("llama-bench-native-metal.json"), log: try Q.text("llama-bench-native-metal.log"), gpuSeconds: 34, original: try Q.text("opening-post-summary.md"))
        let qualifier = Qualifier(runner: runner, data: DataRoot(root))
        let (tool, model) = try Self.files(root)
        let record = try qualifier.native(tool: tool, model: model, reference: ReferenceReader(runner: runner))
        // The measurement, the evidence and the reference are all there; the file that stands in for the model is
        // not the reference model, and that alone keeps the run from qualifying.
        #expect(record.input.path == .nativeMetal && record.input.hardware == Q.mac)
        #expect(record.input.bench?.promptTest?.rates.count == 5 && record.input.evidence.gpuSeconds == 34 && record.input.evidence.layersOnGPU == 33)
        #expect(record.input.reference?.status == .found && record.input.reference?.promptRate == 221.29 && record.input.reference?.source?.kind == "original")
        #expect(record.input.workload.modelSHA256 == Digest.sha256(Data("not the model".utf8)) && record.input.workload.toolSHA256 == Digest.sha256(Data("tool".utf8)))
        #expect(record.input.workload.toolRevision == "version: 1.2.0-dev (build 13526, commit d2413cefa)" && record.input.workload.arguments == ["-p", "512", "-n", "128", "-r", "5", "-ngl", "99", "--delay", "30", "-o", "json", "-v"])
        #expect(record.result.grade == .unverified && record.result.gpu.status == "verified" && record.result.reasons[0].hasPrefix("not a reference run: the model is not the reference file"))
        // It is kept with the tool's own output, and found again.
        #expect(qualifier.store.latest()[.nativeMetal] == record && Set(record.files.keys) == ["bench.json", "bench.log"])
        #expect(Files.text(qualifier.store.folder(record.id).appendingPathComponent("bench.json")) == (try Q.text("llama-bench-native-metal.json")))
        // With the reference model's digest the same input passes: 113.99% and 100.84% of the reference.
        var real = record.input; real.workload.modelSHA256 = ReferenceWorkload.modelSHA256
        let result = Qualification.evaluate(real)
        #expect(result.grade == .pass && result.qualifies && String(format: "%.2f", result.metrics[0].ratioPercent!) == "113.99" && String(format: "%.2f", result.metrics[1].ratioPercent!) == "100.84")
    }
    @Test func theSnapshotIsReadOnlyWhenTheOriginalIsUnavailableAndTheSourceIsRecorded() throws {
        let root = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let runner = Self.system(bench: try Q.text("llama-bench-native-metal.json"), log: try Q.text("llama-bench-native-metal.log"), gpuSeconds: 34, original: nil)
        let (tool, model) = try Self.files(root)
        let snapshot = Fixture.repository.appendingPathComponent("docs/llama-bench-4167-2026-12-26.md")
        let record = try Qualifier(runner: runner, data: DataRoot(root)).native(tool: tool, model: model, reference: ReferenceReader(runner: runner, snapshotFile: snapshot))
        let reference = try #require(record.input.reference)
        #expect(reference.status == .found && reference.source?.kind == "snapshot" && reference.source?.dated == "2026-12-26" && reference.source?.location == snapshot.path)
        #expect(reference.consulted.count == 2 && reference.consulted[0].hasPrefix("original: unavailable") && reference.promptRate == 221.29)
        // Neither source: the pinned snapshot's address is asked after the original and fails as well.
        let neither = try Qualifier(runner: runner, data: DataRoot(root)).native(tool: tool, model: model, reference: ReferenceReader(runner: runner))
        #expect(neither.input.reference?.status == .unavailable && neither.input.bench != nil)
        #expect(runner.calls.filter { $0.0 == "/usr/bin/curl" }.map { $0.1.last! }.suffix(2) == [ReferenceSource.originalAPI, ReferenceReader.snapshotURL])
    }
    @Test func aToolThatFailsOrACPURunIsRecordedAsWhatItWas() throws {
        let root = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let (tool, model) = try Self.files(root)
        let broken = Self.system(bench: "", log: "error: failed to load model", gpuSeconds: 0, original: try Q.text("opening-post-summary.md"), status: "1")
        let failed = try Qualifier(runner: broken, data: DataRoot(root)).native(tool: tool, model: model, reference: ReferenceReader(runner: broken))
        #expect(failed.input.bench == nil && failed.input.failures == ["llama-bench ended with status 1"] && failed.result.grade == .unverified)
        let cpu = Self.system(bench: try Q.text("llama-bench-native-cpu.json"), log: try Q.text("llama-bench-native-cpu.log"), gpuSeconds: 0, original: nil)
        let control = try Qualifier(runner: cpu, data: DataRoot(root)).native(tool: tool, model: model, cpu: true, reference: ReferenceReader(runner: cpu))
        #expect(control.input.path == .nativeCPU && control.input.reference == nil && control.result.gpu.observedBackend == "cpu" && !control.result.qualifies)
        #expect(control.input.workload.arguments == ["-p", "512", "-n", "128", "-r", "5", "-ngl", "0", "-dev", "none", "--delay", "30", "-o", "json", "-v"] && cpu.called("/usr/bin/curl") == 0)
        // A missing tool or model is an error before anything runs.
        #expect(throws: UTMError.self) { try Qualifier(runner: cpu, data: DataRoot(root)).native(tool: root.appendingPathComponent("absent"), model: model, reference: ReferenceReader(runner: cpu)) }
    }
    @Test func theStoreKeepsEveryRunAndGivesTheLatestOfEachPathAndTheNativeBaseline() throws {
        let root = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let store = QualificationStore(DataRoot(root))
        #expect(store.all().isEmpty && store.baseline() == nil)
        let native = try Q.record("native-metal"), ubuntu = try Q.record("ubuntu-guest-vulkan-venus")
        try store.save(native); try store.save(ubuntu)
        var older = native.input; older.taken = "2026-12-01T00:00:00Z"
        try store.save(QualificationRecord(id: "native-metal-20261201T000000Z", input: older, files: [:]))
        #expect(store.all().count == 3 && store.latest()[.nativeMetal]?.id == native.id && store.latest()[.debianGuestVenus] == nil)
        let baseline = try #require(store.baseline())
        #expect(baseline.record == native.id && baseline.gpuVerified && baseline.promptRate == native.input.bench?.promptTest?.averageRate)
        #expect(throws: UTMError.self) { try store.load("absent") }
    }
}

@Suite struct QualificationReviewCorrections {
    // MARK: whose GPU time it is
    @Test func severalNewRenderWorkersLeaveALinuxGuestsGPUClaimUnverifiedHoweverBusyOneWas() {
        var two = Q.guest(.ubuntuGuestVenus, pp: 400, tg: 40)
        two.evidence.gpuCandidates = 2; two.evidence.gpuNote = "2 render-server workers of demo's QEMU appeared during the run (101, 102), so GPU work cannot be tied to the measured process"
        let r = Qualification.evaluate(two)
        #expect(r.gpu.status == "unverified" && r.grade == .unverified && !r.qualifies && r.gpu.reasons.last == two.evidence.gpuNote)
        two.evidence.gpuCandidates = 1; two.evidence.gpuNote = nil
        #expect(Qualification.evaluate(two).gpu.status == "verified")
        // A CPU control is not shown either while another process's work could be mistaken for its own.
        var control = Q.guest(.debianGuestCPU, pp: 80, tg: 17); control.evidence.layersOnGPU = 0; control.evidence.gpuSeconds = 0; control.evidence.gpuCandidates = 3
        #expect(Qualification.evaluate(control).gpu.status == "unverified")
    }
    @Test func aCPUControlWithoutAGPUTimeReadingIsNotVerified() throws {
        var control = try Q.record("native-cpu").input
        #expect(Qualification.evaluate(control).gpu.status == "verified" && control.evidence.gpuSeconds! < 0.001)      // a reading, of next to nothing
        control.evidence.gpuSeconds = nil; control.evidence.gpuNote = "the system's GPU client list could not be read while the tool ran"
        let r = Qualification.evaluate(control)
        #expect(r.gpu.status == "unverified" && r.gpu.observedBackend == "unverified" && r.gpu.reasons.last == control.evidence.gpuNote)
    }
    @Test func aFailedGPUClientQueryIsRecordedAsMissingEvidenceNotAsZero() throws {
        let root = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let (tool, model) = try QualificationRuns.files(root)
        for (name, cpu) in [("llama-bench-native-metal", false), ("llama-bench-native-cpu", true)] {
            let inner = QualificationRuns.system(bench: try Q.text(name + ".json"), log: try Q.text(name + ".log"), gpuSeconds: 0, original: nil).handler
            // The registry answers for the GPU's cores and fails for its client list.
            let runner = ScriptedRunner { executable, arguments in
                executable == "/usr/sbin/ioreg" && arguments.contains("IOGPUDeviceUserClient") ? ProcessResult(status: 1, stderr: "ioreg: timed out") : inner(executable, arguments)
            }
            let record = try Qualifier(runner: runner, data: DataRoot(root)).native(tool: tool, model: model, cpu: cpu, reference: ReferenceReader(runner: runner))
            #expect(record.input.evidence.gpuSeconds == nil && record.input.evidence.gpuNote == "the system's GPU client list could not be read while the tool ran")
            #expect(record.result.gpu.status == "unverified")
        }
    }

    // MARK: the native run a guest is compared with
    @Test func aGuestIsNotQualifiedAgainstANativeRunThatIsNotItselfAValidReferenceRun() {
        func against(_ valid: Bool?) -> QualificationResult {
            var g = Q.guest(.macosGuestMetalShim, pp: 200, tg: 20)
            g.baseline = NativeBaseline(record: "native-metal-x", hardware: Q.mac, modelSHA256: ReferenceWorkload.modelSHA256, promptRate: 200, generationRate: 20, gpuVerified: true, referenceValid: valid)
            return Qualification.evaluate(g)
        }
        #expect(against(true).grade == .pass && against(true).qualifies)
        #expect(against(false).grade == .unverified && against(false).reasons == ["no comparison: the native run is not a valid reference run: it was not compared with the developers' rates, or it failed"])
        // A record written before this was kept does not say; that is not a yes.
        #expect(against(nil).grade == .unverified && against(nil).reasons == ["no comparison: the record does not say whether the native run was itself a valid reference run"])
        #expect(against(nil).metrics.map(\.measured) == [200, 20])
        // A native rate of zero is nothing to divide by.
        var zero = Q.guest(.ubuntuGuestVenus, pp: 200, tg: 20)
        zero.baseline = NativeBaseline(record: "n", hardware: Q.mac, modelSHA256: ReferenceWorkload.modelSHA256, promptRate: 0, generationRate: 20, gpuVerified: true, referenceValid: true)
        #expect(Q.grade(zero) == .unverified)
    }
    @Test func theStoresBaselineSaysWhetherTheNativeRunWasComparedAndNotFailed() throws {
        let root = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let store = QualificationStore(DataRoot(root))
        var native = try Q.record("native-metal").input
        try store.save(QualificationRecord(id: "native-metal-a", input: native, files: [:]))
        #expect(store.baseline()?.referenceValid == true && store.baseline()?.gpuVerified == true)
        // The same run with no reference to compare with, and one that fails against it.
        native.taken = "2027-01-01T00:00:00Z"; native.reference = nil
        try store.save(QualificationRecord(id: "native-metal-b", input: native, files: [:]))
        #expect(store.baseline()?.record == "native-metal-b" && store.baseline()?.referenceValid == false && store.baseline()?.gpuVerified == true)
        native.taken = "2027-01-02T00:00:00Z"; native.reference = Q.reference(pp: 1000, tg: 100)
        try store.save(QualificationRecord(id: "native-metal-c", input: native, files: [:]))
        #expect(store.baseline()?.referenceValid == false)
    }
    @Test func nothingIsStartedInAGuestThatIsTooSmallOrHasNoValidNativeRunToCompareWith() throws {
        let valid = NativeBaseline(record: "native-metal-x", hardware: Q.mac, modelSHA256: ReferenceWorkload.modelSHA256, promptRate: 200, generationRate: 20, gpuVerified: true, referenceValid: true)
        func check(_ path: QualificationPath = .ubuntuGuestVenus, assigned: Int? = 8192, reported: Int = 7910, baseline: NativeBaseline? = valid) throws {
            try CopyManager.qualificationPreflight("demo", path: path, assignedMiB: assigned, reportedMiB: reported, hardware: Q.mac, baseline: baseline)
        }
        try check()
        try check(assigned: 16384, reported: 15900)
        // The assigned memory decides; the guest reports a little less than it was given.
        #expect(throws: UTMError.self) { try check(assigned: 8191) }
        #expect(throws: UTMError.self) { try check(assigned: 6144, reported: 5930) }
        // An allocation that could not be read is never taken to be the minimum: the guest's own figure must reach it.
        try check(assigned: nil, reported: 8192)
        #expect(throws: UTMError.self) { try check(assigned: nil, reported: 8191) }
        #expect(throws: UTMError.self) { try check(assigned: nil, reported: 7910) }
        #expect(throws: UTMError.self) { try check(assigned: nil, reported: 0) }
        do { try check(assigned: nil, reported: 7910); Issue.record("let through") } catch let e as UTMError {
            #expect(e.kind == .invalidInput && e.code == 2 && e.message == "demo reports 7910 MiB, and the memory it is given could not be read; the reference benchmark is never run in a guest with less than 8192 MiB. Nothing was started")
        }
        // The allocation alone is not enough when the running guest has far less: a change that the guest has not taken.
        #expect(throws: UTMError.self) { try check(assigned: 8192, reported: 3900) }
        #expect(throws: UTMError.self) { try check(assigned: 16384, reported: 5930) }
        do { try check(assigned: 16384, reported: 5930); Issue.record("let through") } catch let e as UTMError {
            #expect(e.message == "demo is given 16384 MiB and its guest reports 5930 MiB; the reference benchmark is never run in a guest with less than 8192 MiB. Nothing was started")
        }
        // A guest whose own figure could not be read is judged by its allocation.
        try check(assigned: 8192, reported: 0)
        // A control is held to the same minimum.
        #expect(throws: UTMError.self) { try check(.debianGuestCPU, assigned: 4096, baseline: nil) }
        do { try check(assigned: 6144); Issue.record("a guest of 6144 MiB was let through") } catch let e as UTMError {
            #expect(e.kind == .invalidInput && e.code == 2 && e.message == "demo has 6144 MiB; the reference benchmark is never run in a guest with less than 8192 MiB. Nothing was started")
        }
        // No native run, one of another Mac, one whose GPU is not verified, one that was not compared or failed.
        #expect(throws: UTMError.self) { try check(baseline: nil) }
        for broken in [NativeBaseline(record: "n", hardware: HostHardware(chip: "M4 Pro", gpuCores: 16, cpuCores: 12, memoryGiB: 24, model: "Mac16,8", hostOS: "macOS 27.3"), modelSHA256: "m", promptRate: 1, generationRate: 1, gpuVerified: true, referenceValid: true),
                       NativeBaseline(record: "n", hardware: Q.mac, modelSHA256: "m", promptRate: 1, generationRate: 1, gpuVerified: false, referenceValid: true),
                       NativeBaseline(record: "n", hardware: Q.mac, modelSHA256: "m", promptRate: 1, generationRate: 1, gpuVerified: true, referenceValid: false),
                       NativeBaseline(record: "n", hardware: Q.mac, modelSHA256: "m", promptRate: 1, generationRate: 1, gpuVerified: true, referenceValid: nil)] {
            #expect(throws: UTMError.self) { try check(baseline: broken) }
        }
        // A diagnostic control is compared with nothing and needs no native run.
        try check(.ubuntuGuestCPU, baseline: nil)
        try check(.macosGuestStockMetal, reported: 8192, baseline: nil)
    }

    // MARK: the reference row
    @Test func theGuestIsRecordedWithTheMemoryItWasLetThroughWith() throws {
        let valid = NativeBaseline(record: "native-metal-x", hardware: Q.mac, modelSHA256: ReferenceWorkload.modelSHA256, promptRate: 200, generationRate: 20, gpuVerified: true, referenceValid: true)
        func accepted(_ assigned: Int?, _ reported: Int) throws -> Int {
            try CopyManager.qualificationPreflight("demo", path: .debianGuestVenus, assignedMiB: assigned, reportedMiB: reported, hardware: Q.mac, baseline: valid)
        }
        #expect(try accepted(8192, 7910) == 8192 && accepted(16384, 15900) == 16384 && accepted(nil, 12000) == 12000)
        // The record holds the accepted figure, which the check after the run accepts as well. An unknown allocation
        // is never rounded up: such a guest is not let through at all.
        #expect(Qualification.mismatches(Q.guest(.debianGuestVenus, pp: 160, tg: 18, memoryMiB: try accepted(8192, 7910))).allSatisfy { !$0.contains("MiB") })
        #expect(throws: UTMError.self) { _ = try accepted(nil, 7910) }
    }
    @Test func anMLXGuestRunIsHeldToTheSameMinimumBeforeItStarts() throws {
        func accepted(_ assigned: Int?, _ reported: Int) throws -> Int {
            try CopyManager.guestMemoryPreflight("mac", assignedMiB: assigned, reportedMiB: reported, benchmark: "mlx_lm.benchmark")
        }
        #expect(try accepted(8192, 7900) == 8192 && accepted(nil, 8192) == 8192 && accepted(12288, 0) == 12288)
        for (assigned, reported) in [(6144, 6000), (8192, 3900), (nil, 8000), (nil, 0)] as [(Int?, Int)] {
            #expect(throws: UTMError.self) { _ = try accepted(assigned, reported) }
        }
        do { _ = try accepted(6144, 0); Issue.record("let through") } catch let e as UTMError {
            #expect(e.kind == .invalidInput && e.code == 2 && e.message == "mac has 6144 MiB; mlx_lm.benchmark is never run in a guest with less than 8192 MiB. Nothing was started")
        }
        do { _ = try accepted(nil, 0); Issue.record("let through") } catch let e as UTMError {
            #expect(e.message == "mac has a memory that could not be read; mlx_lm.benchmark is never run in a guest with less than 8192 MiB. Nothing was started")
        }
    }
    @Test func aNativeRunWithoutBothRatesDoesNotCountAsInitialization() throws {
        let root = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let store = QualificationStore(DataRoot(root))
        #expect(store.measuredNative() == nil)
        var failed = Q.native(pp: 200, tg: 20)
        failed.bench = nil; failed.failures = ["llama-bench ended with status 1"]
        try store.save(QualificationRecord(id: "native-metal-a", input: failed, files: [:]))
        #expect(store.latest()[.nativeMetal]?.id == "native-metal-a" && store.measuredNative() == nil)
        var measured = Q.native(pp: 120, tg: 12)   // far below the reference, but measured
        measured.taken = "2027-01-01T00:00:00Z"
        try store.save(QualificationRecord(id: "native-metal-b", input: measured, files: [:]))
        #expect(store.measuredNative()?.id == "native-metal-b")
        // A later run that failed without rates does not undo it; the baseline is still the latest run's matter.
        failed.taken = "2027-01-02T00:00:00Z"
        try store.save(QualificationRecord(id: "native-metal-c", input: failed, files: [:]))
        #expect(store.latest()[.nativeMetal]?.id == "native-metal-c" && store.baseline() == nil && store.measuredNative()?.id == "native-metal-b")
    }
    @Test func nothingIsMeasuredNativelyWhileAnEarlierRunsProcessMayStillRun() throws {
        let root = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let files = try QualificationRuns.files(root)
        var state = ProcessResult(status: 0)           // what "kill -0" answers
        let runner = ScriptedRunner { executable, arguments in executable == "/bin/kill" ? state : (executable == "/bin/bash" ? ProcessResult(status: 1) : nil) }
        let qualifier = Qualifier(runner: runner, data: DataRoot(root))
        let folder = qualifier.store.folder("native-metal-old"), mark = folder.appendingPathComponent("leftover-pid")
        try Files.makeDirectory(folder, mode: 0o755); try Files.write("4242\n", to: mark, mode: 0o644)
        #expect(qualifier.store.leftovers().map(\.pid) == [4242])
        // Still there, not to be told, refused for a process that exists, or failed with no word about the process.
        #expect(Qualifier.seen(ProcessResult(status: 0)) == .alive && Qualifier.seen(Q.gone) == .gone)
        #expect(Qualifier.seen(ProcessResult(status: 1, stderr: "kill: 4242: Operation not permitted\n")) == .alive)
        #expect(Qualifier.seen(ProcessResult(status: 1)) == .unknown && Qualifier.seen(ProcessResult(status: -1, local: .timedOut)) == .unknown)
        for answer in [ProcessResult(status: 0), ProcessResult(status: -1, local: .timedOut), ProcessResult(status: 1, stderr: "kill: 4242: Operation not permitted\n"), ProcessResult(status: 1)] {
            state = answer
            do { _ = try qualifier.native(tool: files.tool, model: files.model, reference: ReferenceReader(runner: runner)); Issue.record("started") } catch let e as UTMError {
                #expect(e.kind == .state && e.message.contains("process 4242") && e.message.hasSuffix("Nothing was started"))
            }
            #expect(runner.called("/bin/bash") == 0 && Files.exists(mark))
        }
        // A process that is gone is forgotten, and the run goes on.
        state = Q.gone
        _ = try? qualifier.native(tool: files.tool, model: files.model, reference: ReferenceReader(runner: runner))
        #expect(!Files.exists(mark) && runner.called("/bin/bash") == 1)
    }
    @Test func aBandwidthIsShownAsItIsStoredSoThatARejectedRowDoesNotReadLikeThisMacs() {
        #expect(AppleSilicon.text(120) == "120" && AppleSilicon.text(119.9) == "119.9" && AppleSilicon.text(.infinity) == "inf" && AppleSilicon.text(.nan) == "nan")
        let source = ReferenceSource(kind: "original", location: ReferenceSource.originalURL, read: "t", bodySHA256: "b", dated: nil)
        let row = ReferenceRow(chip: "M4", bandwidthGBs: 119.9, gpuCores: 10, promptRate: 200, generationRate: 20, revision: "8e672ef", marker: "✅")
        let near = Qualification.evaluate(Q.native(pp: 254, tg: 25, reference: ReferenceSelection(status: .found, source: source, consulted: ["original: read"], row: row, reason: "the row")))
        #expect(near.reasons == ["no comparison: the reference row lists a memory bandwidth of 119.9 GB/s, and M4 with 10 GPU cores has 120 GB/s: it is not this Mac's row"])
    }
    @Test func aShimCountThatCouldNotBeTakenSaysNothing() {
        #expect(CopyManager.shimObserved("1") == true && CopyManager.shimObserved("0") == false)
        #expect(CopyManager.shimObserved("unknown") == nil && CopyManager.shimObserved("") == nil)
    }
    @Test func workersCannotBeCalledNewWhenTheListBeforeTheRunCouldNotBeRead() {
        let machine = "d6b82014-2a56-4dda-af05-a83280e133d5"
        let listing = """
        100 1 /Applications/UTM.app/Contents/XPCServices/QEMUHelper.xpc/Contents/MacOS/QEMULauncher.app/Contents/MacOS/QEMULauncher /x/qemu -name a -uuid D6B82014-2A56-4DDA-AF05-A83280E133D5
        101 100 /Applications/UTM.app/Contents/XPCServices/QEMUHelper.xpc/Contents/MacOS/QEMURenderServer.app/Contents/MacOS/QEMURenderServer --socket-fd 28
        """
        #expect(CopyManager.renderWorkersBefore(of: machine, listing: ProcessResult(status: 0, stdout: listing)) == [101])
        #expect(CopyManager.renderWorkersBefore(of: machine, listing: ProcessResult(status: 1, stdout: "")) == nil)
        #expect(CopyManager.renderWorkersBefore(of: machine, listing: ProcessResult(status: -1, local: .timedOut)) == nil)
        // A list that was read and does not show this instance's QEMU says nothing about its workers either.
        #expect(CopyManager.renderWorkersBefore(of: machine, listing: ProcessResult(status: 0, stdout: "1 0 /sbin/launchd")) == nil)
    }
    @Test func aGuestIsRecordedWithWhatItIsGivenNowAndASessionlessConsoleIsNoSignIn() {
        #expect(CopyManager.guestResources(heldCores: 6, heldMiB: 8192, reportedCores: 4, reportedMiB: 6100) == (6, 8192, 6100))
        #expect(CopyManager.guestResources(heldCores: nil, heldMiB: nil, reportedCores: 4, reportedMiB: 8100) == (4, 8100, 8100))
        #expect(CopyManager.guestResources(heldCores: 0, heldMiB: 0, reportedCores: 4, reportedMiB: 8100) == (4, 8100, 8100))
        #expect(CopyManager.consoleSignIn("root") == "none" && CopyManager.consoleSignIn("vmuser") == "vmuser")
    }
    @Test func aShimStateThatWasNotObservedIsUnknownNotARunWithoutTheShim() {
        var unknown = Q.guest(.macosGuestMetalShim, pp: 180, tg: 19)
        unknown.evidence.shimLoaded = nil
        let seen = Qualification.evaluate(unknown).gpu
        #expect(seen.status == "unverified" && seen.reasons.contains("it could not be found out whether the measured process ran with the capability shim"))
        #expect(!seen.reasons.contains("the measured process ran without the capability shim"))
    }
    @Test func theReferenceRowMustCarryThisMacsMemoryBandwidth() throws {
        func native(bandwidth: Double?, chip: String = "M4", cores: Int = 10, hardware: HostHardware = Q.mac) -> QualificationResult {
            let source = ReferenceSource(kind: "original", location: ReferenceSource.originalURL, read: "t", bodySHA256: "b", dated: nil)
            let row = ReferenceRow(chip: chip, bandwidthGBs: bandwidth, gpuCores: cores, promptRate: 200, generationRate: 20, revision: "8e672ef", marker: "✅")
            var i = Q.native(pp: 254, tg: 25, reference: ReferenceSelection(status: .found, source: source, consulted: ["original: read"], row: row, reason: "the row"))
            i.hardware = hardware
            return Qualification.evaluate(i)
        }
        #expect(native(bandwidth: 120).grade == .pass)
        let other = native(bandwidth: 100)
        #expect(other.grade == .unverified && other.reasons == ["no comparison: the reference row lists a memory bandwidth of 100 GB/s, and M4 with 10 GPU cores has 120 GB/s: it is not this Mac's row"])
        #expect(other.metrics.map(\.measured) == [254, 25] && other.gpu.status == "verified")
        #expect(native(bandwidth: nil).reasons == ["no comparison: the reference row lists no memory bandwidth, so it cannot be checked against this Mac's 120 GB/s"])
        // A variant this version does not know cannot be checked, whatever the row says.
        let unknown = HostHardware(chip: "M7", gpuCores: 10, cpuCores: 10, memoryGiB: 16, model: "Mac18,1", hostOS: "macOS 28")
        #expect(native(bandwidth: 200, chip: "M7", hardware: unknown).reasons == ["no comparison: the memory bandwidth of M7 with 10 GPU cores is not known to this version, so the reference row cannot be checked"])
        // The same chip name with two bandwidths: the GPU core count decides which one is this Mac's.
        #expect(AppleSilicon.bandwidthGBs(chip: "M4 Max", gpuCores: 32) == 410 && AppleSilicon.bandwidthGBs(chip: "M4 Max", gpuCores: 40) == 546 && AppleSilicon.bandwidthGBs(chip: "M4 Max", gpuCores: 36) == nil)
        // Every row of the developers' table carries the bandwidth this version knows for it.
        let rows = try #require(ReferenceTable.parseOriginal(try Q.text("opening-post-summary.md")))
        for row in rows { #expect(AppleSilicon.bandwidthGBs(chip: row.chip, gpuCores: row.gpuCores) == row.bandwidthGBs, "\(row.chip) \(row.gpuCores)") }
    }
    @Test func aReferenceRowOfOtherHardwareIsNotAcceptedForThisMac() {
        var i = Q.native(pp: 254, tg: 25)                                   // the row is M4 with 10 GPU cores
        i.hardware = HostHardware(chip: "M4 Pro", gpuCores: 16, cpuCores: 12, memoryGiB: 24, model: "Mac16,8", hostOS: "macOS 27.3")
        let r = Qualification.evaluate(i)
        #expect(r.grade == .unverified && r.reasons == ["no comparison: the reference row is for M4 with 10 GPU cores, and this Mac is M4 Pro with 16"])
        i.hardware = HostHardware(chip: "M4", gpuCores: 8, cpuCores: 10, memoryGiB: 16, model: "Mac16,2", hostOS: "macOS 27.3")
        #expect(Q.grade(i) == .unverified)
    }
    @Test func aRateOfZeroIsNoRateAndAnUnverifiedMetricNeverBecomesAPass() {
        let body = "  | BW <br> [GB/s] | GPU <br> Cores | Q4_0 PP <br> [t/s] | Q4_0 TG <br> [t/s] | commit\n✅ M4 | 120 | 10 | 0 | 24.11 | a\n"
        let s = ReferenceSelection.select(chip: "M4", gpuCores: 10, original: .available(ReferenceSources.source, body: body), snapshot: { .unavailable("") })
        #expect(s.status == .incomplete && s.promptRate == nil)
        // A caller-built selection that claims "found" with a zero rate: one metric cannot be compared, so nothing passes.
        let forged = ReferenceSelection(status: .found, source: ReferenceSources.source, consulted: [], row: ReferenceRow(chip: "M4", bandwidthGBs: 120, gpuCores: 10, promptRate: 0, generationRate: 20, revision: nil, marker: nil), reason: "the row")
        let r = Qualification.evaluate(Q.native(pp: 254, tg: 25, reference: forged))
        #expect(r.grade == .unverified && !r.qualifies && r.metrics.map(\.grade) == [.unverified, .pass] && r.reasons.first?.hasPrefix("no comparison: PP512: ") == true)
    }

    // MARK: incomplete measurements
    @Test func aTestWithoutATimeForEachRepetitionIsNoReferenceRunAndGivesNoGPUEvidence() throws {
        var i = try Q.record("native-metal").input
        let b = try #require(i.bench), pp = try #require(b.promptTest), tg = try #require(b.generationTest)
        func with(_ times: [Double]) -> LlamaBenchOutput {
            let cut = LlamaBenchOutput.Test(promptTokens: pp.promptTokens, generatedTokens: 0, averageRate: pp.averageRate, deviation: pp.deviation, rates: pp.rates, nanoseconds: times, taken: pp.taken)
            return LlamaBenchOutput(buildCommit: b.buildCommit, buildNumber: b.buildNumber, backends: b.backends, gpuInfo: b.gpuInfo, cpuInfo: b.cpuInfo, modelType: b.modelType, modelSize: b.modelSize, gpuLayers: b.gpuLayers, settings: b.settings, tests: [cut, tg])
        }
        // 7 s of GPU time is under a quarter of the whole 36 s and over a quarter of the generation test alone.
        i.bench = with([]); i.evidence.gpuSeconds = 7
        let r = Qualification.evaluate(i)
        #expect(r.grade == .unverified && r.gpu.status == "unverified" && r.reasons == ["not a reference run: the prompt test has 0 times for its 5 repetitions"])
        var whole = try Q.record("native-metal").input; whole.evidence.gpuSeconds = 7
        #expect(Qualification.evaluate(whole).gpu.status == "unverified" && Qualification.measuredSeconds(whole)! > 30)
        // A time that is not a positive number is no time.
        i.bench = with([1e9, 1e9, 0, 1e9, 1e9])
        #expect(Qualification.evaluate(i).reasons == ["not a reference run: the prompt test has a rate or a time that is not a positive number"])
    }

    // MARK: runs
    @Test func twoRunsOfOnePathInTheSameSecondGetFoldersOfTheirOwn() {
        let now = Date()
        let a = QualificationStore.identifier(.ubuntuGuestVenus, now), b = QualificationStore.identifier(.ubuntuGuestVenus, now)
        #expect(a != b && a.hasPrefix("ubuntu-guest-vulkan-venus-\(Stamp.compact(now))-") && a.count == b.count)
        #expect(a.range(of: "-[0-9a-f]{8}$", options: .regularExpression) != nil)
    }
    @Test func aNativeBenchmarkThatRunsIntoItsTimeLimitIsEndedBeforeItsRecordIsWritten() throws {
        let root = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let (tool, model) = try QualificationRuns.files(root)
        let inner = QualificationRuns.system(bench: "", log: "", gpuSeconds: 0, original: nil).handler
        var alive = 2       // the left-over process answers two more signals, then it is gone
        var signals: [[String]] = []
        let runner = ScriptedRunner { executable, arguments in
            if executable == "/bin/bash" {
                try! Data("4242\n".utf8).write(to: URL(fileURLWithPath: arguments[5]).appendingPathComponent("pid"))
                return ProcessResult(status: 124, stderr: "[timed out after 1 s]", local: .timedOut)
            }
            if executable == "/bin/kill" { signals.append(arguments); if arguments.first == "-0" { alive -= 1; return alive >= 0 ? ProcessResult(status: 0) : Q.gone }; return ProcessResult(status: 0) }
            return inner(executable, arguments)
        }
        let qualifier = Qualifier(runner: runner, data: DataRoot(root)); qualifier.timeoutSeconds = 1
        let record = try qualifier.native(tool: tool, model: model, reference: ReferenceReader(runner: runner))
        // Only the one recorded process is signalled, never a group.
        #expect(signals.first == ["-0", "4242"] && signals.contains(["4242"]) && signals.allSatisfy { $0.last == "4242" })
        #expect(record.input.failures.first == "llama-bench was still running after its time limit and was ended (process 4242)" && record.result.grade == .unverified)
        // A run that ended by itself signals nothing.
        let clean = QualificationRuns.system(bench: try Q.text("llama-bench-native-metal.json"), log: try Q.text("llama-bench-native-metal.log"), gpuSeconds: 34, original: nil)
        _ = try Qualifier(runner: clean, data: DataRoot(root)).native(tool: tool, model: model, reference: ReferenceReader(runner: clean))
        #expect(clean.called("/bin/kill") == 0)
    }
    @Test func aGuestBenchmarkLeftRunningIsEndedByItsContainerOrItsOneProcessAndTheEndIsConfirmed() {
        let program = CopyManager.endGuestBenchmarkCommand(remote: ".cache/utm-cli/qualification/x", container: nil)
        #expect(program.hasPrefix("r=none; p=$(cat .cache/utm-cli/qualification/x/pid 2>/dev/null); ") && program.hasSuffix("echo \"state=$r\""))
        // Asked to end, killed, and looked at again after each; only the one process, never a group or a name.
        #expect(program.contains("kill \"$p\" 2>/dev/null; for i in") && program.contains("then kill -9 \"$p\" 2>/dev/null; for i in") && program.contains("if kill -0 \"$p\" 2>/dev/null; then r=running; elif [ \"$r\" = none ]; then r=ended; fi"))
        #expect(!program.contains("docker") && !program.contains("pkill") && !program.contains("kill -- -"))
        let container = CopyManager.endGuestBenchmarkCommand(remote: ".cache/utm-cli/qualification/x", container: "utm-qualification-1a2b3c4d")
        // The container is removed and looked for again: one that is still listed is still running.
        let listing = "c=$(docker ps -q --filter name=^utm-qualification-1a2b3c4d$) || r=unknown"
        #expect(container.hasPrefix("r=none; \(listing); if [ \"$r\" = none ] && [ -n \"$c\" ]; then docker rm -f utm-qualification-1a2b3c4d >/dev/null 2>&1; \(listing); if [ \"$r\" = none ]; then if [ -n \"$c\" ]; then r=running; else r=ended; fi; fi; fi; p=$(cat"))
        #expect(container.hasSuffix(String(program.dropFirst("r=none; ".count))))
    }
    @Test func whatBecameOfAGuestBenchmarkDecidesWhetherItsFolderWithTheProcessIdentifierGoes() {
        typealias Stop = CopyManager.GuestStop
        #expect(Stop.from(.exited(status: 0, stdout: "state=none\n", stderr: "")) == .nothingRan)
        #expect(Stop.from(.exited(status: 0, stdout: "state=ended\n", stderr: "")) == .ended)
        #expect(Stop.from(.exited(status: 0, stdout: "state=running\n", stderr: "")) == .stillRunning)
        #expect(Stop.from(.exited(status: 0, stdout: "state=unknown\n", stderr: "")) == .unknown("docker could not list the container"))
        // A guest that could not be asked, or an answer that is not one, is not "nothing ran".
        #expect(Stop.from(.transport("ssh: connect to host 127.0.0.1 port 2200: Connection refused")) == .unknown("ssh: connect to host 127.0.0.1 port 2200: Connection refused"))
        #expect(Stop.from(.exited(status: 1, stdout: "", stderr: "sh: docker: not found")) == .unknown("sh: docker: not found"))
        #expect(Stop.from(.exited(status: 0, stdout: "", stderr: "")) == .unknown("the answer was not understood"))
        #expect(Stop.nothingRan.folderMayGo && Stop.ended.folderMayGo && !Stop.stillRunning.folderMayGo && !Stop.unknown("x").folderMayGo)
        #expect(Stop.nothingRan.failure == nil && Stop.ended.failure?.hasSuffix("was ended") == true)
        #expect(Stop.stillRunning.failure?.contains("could not be ended; its folder with the process identifier is kept") == true)
        #expect(Stop.unknown("no route").failure?.contains("(no route); its folder with the process identifier is kept") == true)
    }
    @Test func aProcessThatSurvivesIsKilledAndOneThatSurvivesThatIsReportedWithItsIdentifierKept() throws {
        let root = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: root) }
        func run(survivesKill: Bool) throws -> (said: String?, signals: [[String]], folder: URL) {
            let folder = root.appendingPathComponent(survivesKill ? "stubborn" : "killed")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("4242\n".utf8).write(to: folder.appendingPathComponent("pid"))
            var killed = false, signals: [[String]] = []
            let runner = ScriptedRunner { executable, arguments in
                guard executable == "/bin/kill" else { return nil }
                signals.append(arguments)
                if arguments.first == "-9" { killed = true }
                // It ignores the request to end; whether the kill ends it is the case.
                return arguments.first == "-0" && killed && !survivesKill ? Q.gone : ProcessResult(status: 0)
            }
            let qualifier = Qualifier(runner: runner, data: DataRoot(root)); qualifier.pause = { _ in }
            return (qualifier.endLeftover(folder, "llama-bench"), signals, folder)
        }
        let killed = try run(survivesKill: false)
        #expect(killed.said == "llama-bench was still running after its time limit and was ended (process 4242)")
        #expect(killed.signals.contains(["4242"]) && killed.signals.contains(["-9", "4242"]) && killed.signals.last == ["-0", "4242"])
        #expect(!Files.exists(killed.folder.appendingPathComponent("leftover-pid")))
        let stubborn = try run(survivesKill: true)
        #expect(stubborn.said == "llama-bench was still running after its time limit and could not be ended: process 4242 is still there, and the files of this run may still change")
        #expect(Files.text(stubborn.folder.appendingPathComponent("leftover-pid")) == "4242\n" && stubborn.signals.last == ["-0", "4242"])
        // Nothing recorded, or nothing left: nothing is signalled.
        let quiet = ScriptedRunner { e, a in e == "/bin/kill" ? Q.gone : nil }
        #expect(Qualifier(runner: quiet, data: DataRoot(root)).endLeftover(killed.folder, "llama-bench") == nil && quiet.calls.map(\.1) == [["-0", "4242"]])
        #expect(Qualifier(runner: quiet, data: DataRoot(root)).endLeftover(root.appendingPathComponent("absent"), "llama-bench") == nil)
    }
    @Test func aFailedQueryOfAMacOSGuestsGPUClientListIsNoReadingWhateverItPrinted() {
        let listing = "+-o AGXDeviceUserClient  <class AGXDeviceUserClient>\n  \"IOUserClientCreator\" = \"pid 960, llama-bench\"\n  \"AppUsage\" = ({\"API\"=\"Metal\",\"accumulatedGPUTime\"=2000000000})\n"
        let whole = "pid 960\n1\nSystem-wide memory free percentage: 85%\n" + listing
        let reading = CopyManager.guestClientReading(.exited(status: 0, stdout: whole, stderr: ""), extraLines: 2)
        #expect(reading?.pid == 960 && reading?.seconds == 2 && reading?.extra == ["1", "System-wide memory free percentage: 85%"])
        // The same text from a query that ended with an error: partial output is not a listing.
        #expect(CopyManager.guestClientReading(.exited(status: 1, stdout: whole, stderr: "ioreg: error"), extraLines: 2) == nil)
        #expect(CopyManager.guestClientReading(.transport("timed out"), extraLines: 2) == nil)
        // A listing that was read and has no client of the tool is a reading, of nothing.
        let empty = CopyManager.guestClientReading(.exited(status: 0, stdout: "pid 960\n0\nmemory\n+-o Root\n", stderr: ""), extraLines: 2)
        #expect(empty?.pid == 960 && empty?.seconds == nil)
        // No process yet, or no listing at all.
        #expect(CopyManager.guestClientReading(.exited(status: 0, stdout: "", stderr: ""), extraLines: 2) == nil)
        #expect(CopyManager.guestClientReading(.exited(status: 0, stdout: "pid 960\n0\nmemory\n", stderr: ""), extraLines: 2) == nil)
        // The MLX reading has no lines between the process and the listing.
        #expect(CopyManager.guestClientReading(.exited(status: 0, stdout: "pid 960\n" + listing, stderr: ""), extraLines: 0)?.seconds == 2)
    }
    @Test func theStopCommandTellsAContainerThatIsGoneFromOneThatCannotBeListed() throws {
        // The command itself, run by the system's shell with a stand-in "docker" whose answers the case sets.
        let root = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin"); try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        // "docker ps" prints what the file "listed" holds, or fails when "broken" is there; "docker rm -f" empties
        // the listing unless "stubborn" is there, and breaks the next listing when "breaks" is there.
        try Data("#!/bin/sh\ncd \"$(dirname \"$0\")\"\ncase $1 in\n  ps) [ -e broken ] && exit 1; cat listed 2>/dev/null; exit 0 ;;\n  rm) [ -e breaks ] && touch broken; [ -e stubborn ] || : > listed; exit 0 ;;\nesac\n".utf8).write(to: bin.appendingPathComponent("docker"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("docker").path)
        let remote = root.appendingPathComponent("run").path
        try FileManager.default.createDirectory(atPath: remote, withIntermediateDirectories: true)
        let command = CopyManager.endGuestBenchmarkCommand(remote: remote, container: "utm-qualification-1a2b3c4d")
        func state(listed: Bool, _ marks: [String] = [], pid: String? = nil) throws -> CopyManager.GuestStop {
            for f in ["listed", "broken", "breaks", "stubborn"] { try? FileManager.default.removeItem(at: bin.appendingPathComponent(f)) }
            if listed { try Data("abc123\n".utf8).write(to: bin.appendingPathComponent("listed")) }
            for m in marks { try Data().write(to: bin.appendingPathComponent(m)) }
            try? FileManager.default.removeItem(atPath: remote + "/pid")
            if let pid { try Data((pid + "\n").utf8).write(to: URL(fileURLWithPath: remote + "/pid")) }
            let r = SystemRunner().run("/bin/sh", ["-c", command], input: nil, timeout: 60, environment: ["PATH": "\(bin.path):/usr/bin:/bin"], directory: nil)
            return CopyManager.GuestStop.from(RemoteOutcome.classify(r))
        }
        #expect(try state(listed: false) == .nothingRan)
        #expect(try state(listed: true) == .ended)                                 // removed, and no longer listed
        #expect(try state(listed: true, ["stubborn"]) == .stillRunning)             // still listed after the removal
        // A listing that fails is not an empty one, before the removal or after it.
        #expect(try state(listed: true, ["broken"]) == .unknown("docker could not list the container"))
        #expect(try state(listed: true, ["breaks"]) == .unknown("docker could not list the container"))
        // And a recorded process that is gone does not turn "unknown" into "ended".
        #expect(try state(listed: true, ["broken"], pid: "999999") == .unknown("docker could not list the container"))
        #expect(try state(listed: false, pid: "999999") == .nothingRan)
        // A process that really runs is ended and seen gone.
        let sleeper = Process(); sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep"); sleeper.arguments = ["120"]; try sleeper.run()
        #expect(try state(listed: false, pid: "\(sleeper.processIdentifier)") == .ended)
        sleeper.waitUntilExit()
        #expect(sleeper.terminationReason == .uncaughtSignal)
    }
    @Test func aLookAtTheLeftoverProcessThatCouldNotBeTakenIsNotTakenForGone() throws {
        let root = try Fixture.temporary(); defer { try? FileManager.default.removeItem(at: root) }
        func run(_ name: String, failAfter looks: Int) throws -> (said: String?, folder: URL, calls: [[String]]) {
            let folder = root.appendingPathComponent(name); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("4242\n".utf8).write(to: folder.appendingPathComponent("pid"))
            var seen = 0
            let runner = ScriptedRunner { executable, arguments in
                guard executable == "/bin/kill" else { return nil }
                guard arguments.first == "-0" else { return ProcessResult(status: 0) }
                seen += 1
                // "kill" itself cannot be started from this look on: that says nothing about the process.
                return seen > looks ? ProcessResult(status: 127, stderr: "cannot run /bin/kill", local: .notStarted) : ProcessResult(status: 0)
            }
            let qualifier = Qualifier(runner: runner, data: DataRoot(root)); qualifier.pause = { _ in }
            return (qualifier.endLeftover(folder, "llama-bench"), folder, runner.calls.map(\.1))
        }
        // The very first look fails: nothing is signalled, the run is not called clean, and the identifier is kept.
        let first = try run("first", failAfter: 0)
        #expect(first.said == "it could not be found out whether llama-bench (process 4242) still runs after its time limit: the files of this run may still change")
        #expect(first.calls == [["-0", "4242"]] && Files.text(first.folder.appendingPathComponent("leftover-pid")) == "4242\n")
        // It was alive, was signalled, and then could not be looked at any more: not "ended".
        let later = try run("later", failAfter: 1)
        #expect(later.said == first.said && later.calls.contains(["4242"]) && Files.exists(later.folder.appendingPathComponent("leftover-pid")))
        // The same for a look that was ended at its own time limit.
        let timed = ScriptedRunner { e, a in e == "/bin/kill" ? ProcessResult(status: 124, local: .timedOut) : nil }
        #expect(Qualifier(runner: timed, data: DataRoot(root)).endLeftover(first.folder, "llama-bench") == first.said)
    }
    @Test func aNumberThatNoIntegerHoldsIsRefusedOrPrintedAndNeverStopsTheProgram() throws {
        // A bandwidth of 1e100 in a record: an unverified comparison, with the figure in its reason.
        let source = ReferenceSource(kind: "original", location: ReferenceSource.originalURL, read: "t", bodySHA256: "b", dated: nil)
        let row = ReferenceRow(chip: "M4", bandwidthGBs: 1e100, gpuCores: 10, promptRate: 200, generationRate: 20, revision: nil, marker: nil)
        let r = Qualification.evaluate(Q.native(pp: 254, tg: 25, reference: ReferenceSelection(status: .found, source: source, consulted: [], row: row, reason: "the row")))
        #expect(r.grade == .unverified && r.reasons.first?.hasPrefix("no comparison: the reference row lists a memory bandwidth of 1") == true && r.reasons.first?.hasSuffix("has 120 GB/s: it is not this Mac's row") == true)
        // Counts in the tool's output that are no whole numbers an Int holds.
        let good = try Q.text("llama-bench-native-metal.json")
        _ = try LlamaBenchOutput.parse(Data(good.utf8))
        for (was, now) in [("\"n_prompt\": 512", "\"n_prompt\": 1e100"), ("\"build_number\": 13526", "\"build_number\": 1.5"), ("\"model_size\": 3791273984", "\"model_size\": 1e300")] {
            #expect(good.contains(was))
            #expect(throws: UTMError.self) { try LlamaBenchOutput.parse(Data(good.replacingOccurrences(of: was, with: now).utf8)) }
        }
        #expect(throws: UTMError.self) { try MLXBenchOutput.parse("Timing with prompt_tokens=1e100, generation_tokens=128, batch_size=1.\nTrial 1:  prompt_tps=1, generation_tps=1, peak_memory=1, total_time=1\nAverages: prompt_tps=1, generation_tps=1, peak_memory=1") }
    }
}
