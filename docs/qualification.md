# Hardware qualification

`utm-cli` measures this Mac with one reference benchmark and says, by fixed rules, what the measurement shows: how fast the GPU path is against a known rate, and whether the measured process really ran on the GPU. It records the evidence and the reason for every result. What to do with a result (admit a Mac, rank it, certify it, check it again later) is the caller's business; none of that is here.

- A configuration without a valid reference benchmark is **unverified**. Nothing is assumed for it.
- The benchmark runs once, at initialization. Any later run is your own choice.
- `create`, `start`, `replace` and every other instance command never run a benchmark and never need one.

## The reference benchmark

| | |
| --- | --- |
| Tool | upstream [`llama-bench`](https://github.com/ggml-org/llama.cpp/tree/master/tools/llama-bench), any build; its revision and the SHA-256 of its program file are recorded |
| Model | [`Llama-2-7B-Q4_0.gguf`](https://huggingface.co/ggml-org/Llama-2-7B-GGUF/tree/89336df15f5c87d43a345a4830e4b6a97a0001b4), SHA-256 `1f85eb184e6a4e531e1419fe1a9c43dd4914ebadf4452c6b1f2cc829679fe8f4`, 3.8 GB |
| Tests | prompt processing of 512 tokens (PP512) and generation of 128 tokens (TG128), measured apart, 5 repetitions each, with the tool's standard warm-up |
| Arguments | `-p 512 -n 128 -r 5 -ngl 99 --delay 30 -o json -v`: the method of the developers' [discussion #4167](https://github.com/ggml-org/llama.cpp/discussions/4167) |
| Statistic | the tool's own average over the repetitions, for the measurement and for what it is compared with |

The tool and the model are yours. `utm-cli` downloads neither, installs nothing and manages no models; it verifies the model's digest and records the tool. A run with another model, other token counts, fewer repetitions or the warm-up switched off is recorded and is not a reference run.

## The four paths

| Path | Measured where | Compared with | PP512 minimum | TG128 minimum |
| --- | --- | --- | ---: | ---: |
| `native-metal` | this Mac, Metal | the developers' Q4_0 rates for exactly this chip and GPU core count | 90% | 90% |
| `macos-guest-metal-shim` | a macOS instance, Metal with the capability shim | native Metal measured on this Mac | 80% | 80% |
| `ubuntu-guest-vulkan-venus` | an Ubuntu instance, Vulkan through Venus | native Metal measured on this Mac | 60% | 80% |
| `debian-guest-vulkan-venus` | a Debian instance, Vulkan through Venus | native Metal measured on this Mac | 60% | 80% |

- A ratio is `100 × measured / baseline`. It is compared with its minimum before any rounding. A gain is reported in full, above 100%.
- **Native Metal** is graded for each metric by itself: at least 90% passes, from 80% to below 90% is a warning, below 80% fails. The worse of the two grades is the path's. The deviation `100 × (measured / reference − 1)` is reported for both.
- **A guest** fails when either ratio is below its minimum. It has no warning band.
- Each path is reported by itself. Ubuntu and Debian share thresholds; each needs its own run and its own GPU evidence.
- CPU runs (`--cpu`: `-ngl 0 -dev none`, no layer on the GPU and no GPU device at all) and a macOS guest on stock Metal (`--no-shim`) are diagnostic controls: measured, shown and never a qualification. A CPU control whose process still shows GPU time is not accepted as one.

These are the thresholds of the first version.

## The reference rates

The rates come from the opening post of discussion #4167, read at every native run from GitHub's public interface, without an account.

1. The original is read first, always.
2. The [snapshot of 2026-12-26](llama-bench-4167-2026-12-26.md) is read only when the original cannot be read at all. `--snapshot <file>` names another snapshot; it must state its capture date and link the original.
3. The row is the one for exactly this chip and GPU core count. If the source that was read has no such row, or the row lacks one of the two Q4_0 rates, the run stays unverified: the other source does not stand in, and neither does a similar chip.
4. The row must list this Mac's memory bandwidth. The bandwidth of each Apple Silicon variant, by chip and GPU core count, is a table in the library; a row with another bandwidth or with none is not this Mac's row, and a variant the table does not know cannot be checked. Either way the run stays unverified.
5. If neither source can be read, the run stays unverified with its measurements kept.

The record names the source used, when it was read, its digest and date, the row, and what became of each source that was tried.

## The GPU check

Speed never shows GPU use. The GPU check looks at the measured process only:

| Evidence | From | Rule |
| --- | --- | --- |
| Layer placement | the tool's own log: `offloaded 33/33 layers to GPU` | every layer on a GPU device. None, or only some, is a CPU fallback and **fails** |
| Device | the tool's own log: `using device …` | a Metal device natively and in a macOS guest; `Virtio-GPU Venus` in a Linux guest. A software renderer fails |
| Device buffers | the tool's own log: `… model buffer size` | at least 90% of the model's weights in buffers of that device. Weights in host memory buffers instead are a CPU fallback and **fail**, even when every layer is reported on the device |
| Capability shim | the shim's own line in the tool's log, else the process's environment | a macOS guest's shim path must run with it; the stock Metal control without it |
| GPU time of the process | the system's GPU client list (`ioreg`, no privileges) | at least 25% of the measured time |

The GPU time is read for the tool's own process: on this Mac for a native run, in the guest's own client list for a macOS guest, and for a Linux guest from the render-server worker of that instance's QEMU that appeared during the run. Each guest process that opens the GPU gets a worker of its own, so exactly one new worker must appear: with two or more, none can be tied to the tool and the GPU claim stays unverified. On the tested Mac a GPU run spends about 90% to 105% of the measured time on the GPU and a CPU run 0%.

Missing or ambiguous evidence leaves the GPU claim **unverified**, at any speed. A GPU client list that could not be read is missing evidence, not a reading of zero: a CPU control is not accepted without a reading either. A silent CPU fallback **fails**, at any speed.

## Commands

```sh
# Once: measure native Metal and compare it with the developers' rates.
utm-cli init --llama-bench ~/llama/llama-bench --model ~/models/Llama-2-7B-Q4_0.gguf

# A guest: the same benchmark in a running instance of at least 8192 MiB. The tool and the model are already in it.
utm-cli create mac --base macos-27-arm64-r1 --memory-mib 8192
utm-cli start mac
utm-cli put mac ~/models/Llama-2-7B-Q4_0.gguf /Users/vmuser/models/Llama-2-7B-Q4_0.gguf
utm-cli qualify guest mac --llama-bench /Users/vmuser/llama/llama-bench --model /Users/vmuser/models/Llama-2-7B-Q4_0.gguf

# A Linux guest can run the tool from a container image of upstream's server builds, which carry it.
utm-cli qualify guest ubuntu --container-image ghcr.io/ggml-org/llama.cpp@sha256:<digest> --model /home/vmuser/models/Llama-2-7B-Q4_0.gguf

utm-cli qualify show                      # every path's grade, measurements, evidence and reasons
utm-cli qualify show <record>             # one run
utm-cli qualify show --all                # every run that was recorded
utm-cli qualify native --llama-bench … --model …          # a voluntary new native run
utm-cli qualify native --cpu --llama-bench … --model …    # the CPU control
utm-cli qualify evaluate <record.json>    # the result calculated again from a record's inputs
```

Add `--json` for the record itself; `qualify show --all --json` prints `records` and, apart from them, `mlx`. A run ends with status 1 when its grade is `fail`; `unverified` is a state, not an error.

**Before a guest run starts**, nothing is started when a check fails. Every guest run, controls and the MLX comparison included, needs an instance that has at least 8192 MiB now: the allocation UTM holds for it, and a guest that reports about that much. When that allocation cannot be read, nothing is assumed: the guest itself must report at least 8192 MiB. A run on one of the three qualifying guest paths also needs a recorded native Metal run of this Mac that is itself a valid reference run (GPU verified, compared with the developers' rates, not failed); the CPU controls and the stock Metal control are compared with nothing and need none. A guest's record keeps that fact about its baseline; without it a guest result is unverified. A benchmark that exceeds its time limit of one hour is ended, on this Mac and in the guest, before its record is written: asked to end, then killed, and looked at again after each. One that cannot be ended, or of which it cannot be found out whether it still runs, is reported in the record, and its process identifier is kept (`leftover-pid` in the run's folder on this Mac; the run's folder under `~/.cache/utm-cli/qualification` in the guest).

**What you need.** `llama-bench` for this Mac (upstream's macOS ARM64 release archive holds it), the model file, and for a guest the same two inside it: upstream's macOS archive in a macOS guest, the image of an upstream `server-vulkan` build in a Linux guest. Stop an instance's application before you measure the instance: it would share the GPU and the memory, and it is not part of the measured configuration.

**What a run prints**, shortened:

```text
native-metal-20261230T085848Z  PASS  qualifies
  Mac        M4, 10 GPU cores, 10 CPU cores, 16 GB, Mac16,1, macOS 27.3 (26C62)
  model      Llama-2-7B-Q4_0.gguf  sha256 1f85eb18…
  tool       …/llama-bench  version: 1.2.0-dev (build 13526, commit d2413cefa)  sha256 4693c5c8…
  PP512      252.26 ± 0.39 t/s   rates 251.69 252.43 252.14 252.28 252.74
  TG128      24.31 ± 0.11 t/s   rates 24.12 24.35 24.38 24.40 24.33
  PP512      pass: 113.99% of the reference, at least 90%  (baseline 221.29 t/s, deviation +13.99%)
  TG128      pass: 100.84% of the reference, at least 90%  (baseline 24.11 t/s, deviation +0.84%)
  reference  found: the row for M4 with 10 GPU cores in the original
  GPU check  verified: metal
    the tool placed 33 of 33 layers on a GPU device
    3545 MiB of the model's 3616 MiB are in buffers of the GPU device
    llama-bench (process 81067) spent 34.1 s on the GPU; the measured tests took 36.5 s
```

## What a record holds

Each run is a folder under `qualification/` of the data root, named by path, time and eight random characters: `record.json`, and the tool's own output as it wrote it (`bench.json`, `bench.log`).

- **The Mac:** chip, GPU and CPU cores, memory, model identifier, macOS version and build, and the UTM version for a guest.
- **The guest:** kind, system, base name and tree digest, the builder commit where the base records one, assigned cores and memory, the virtualization path. For macOS, each on its own: the shim's library digest and its mode, the host override `ForceUnrestrictedDeviceFeatureLevel`, and who is signed in at the guest's console.
- **The workload:** the model's name and SHA-256, how the tool was started, its revision and its program file's SHA-256, the arguments.
- **The measurement:** every repetition's rate and time, the tool's averages and deviations, and every setting the tool reports (threads, batch sizes, flash attention, GPU layers).
- **The evidence** of the GPU check, the reference or the native baseline, memory, pressure and swap before, during and after, and anything that failed.
- **The result:** grade, both ratios, the GPU check with its observations, and the reasons.

The instance's application, your own model choices and your environment values are not in a record.

`QualificationRecord`, `Qualification.evaluate` and `QualificationSummary` are in the `UTMCore` library. A consumer evaluates a recorded input with the library alone and gets the same grade and the same reasons; see [the library reference](library.md#hardware-qualification).

## The additional MLX measurement

```sh
utm-cli qualify mlx --benchmark <environment>/bin/mlx_lm.benchmark --model ~/models/llama-2-7b-4bit          # on this Mac
utm-cli qualify mlx mac --benchmark <path in the guest>/mlx_lm.benchmark --model /Users/vmuser/models/llama-2-7b-4bit
```

`mlx_lm.benchmark` with [Llama 2 7B 4-bit](https://huggingface.co/shashikanth-a/llama-2-7b-4bit/tree/e5e31a5f7bdbd7b705eac8c82d99161ec990e49b) (`model.safetensors` SHA-256 `fd58496f4de0a62fa4703c4f5fa0151ba26266b7b9ec32e161c4ff9ae9bea3fb`), 512 prompt tokens, 128 generated, 5 trials. It is reported apart, with every trial, the runtime versions and the process's GPU time. It is not the reference benchmark and qualifies nothing.

## The HTTP benchmark is something else

[`utm-cli bench`](walkthrough.md) measures one request to an application's HTTP interface. It stays as it is, for applications that have such an interface. Its timings say whether an application works and how long a request takes; they never qualify hardware, and a hardware grade never says that an application works. Earlier results with a 2B model, over HTTP or with 256 generated tokens are other workloads and are not comparable with the reference benchmark.

## Limits

- The reference table is the developers' community measurement. A Mac whose chip and GPU core count it does not list with both rates cannot be compared and stays unverified.
- A guest is measured with the memory it has; nothing below 8192 MiB is a reference run. Which allocation is the smallest that works is found by measuring instances of different sizes; the tool does not resize an instance.
- The GPU time of a Linux guest is the render-server worker's, on this Mac. Another guest process that opens the GPU during the run gets a worker of its own; the run's GPU claim is then unverified and has to be measured again with nothing else using the GPU.
- GPU time is cumulative time of the process's GPU clients as the system lists it, read once a second (every three seconds in a macOS guest). A process that ends between two readings counts with the last value seen.
- The thresholds are initial values.
