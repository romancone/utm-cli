# Fixtures

Plain files that show the formats `UTMCore` reads and writes. They are data, not Swift: any program can read them, and the tests of this repository and of the external consumer in `Tests/UTMCoreConsumer/` read the same files. [docs/library.md](../../docs/library.md) describes each format.

| Path | What it is |
| --- | --- |
| `catalog/` | A small recipe catalog laid out like `romancone/utm-recipes`: one Ubuntu, one Debian and one macOS base, and one application for Linux and one for macOS. Each `base-image/<os>/sources` is TOML with one `["<release>-arm64-r<N>"]` table holding `build`, `url` and one digest (`sha512` for Debian, `sha256` otherwise); the Linux applications are in `apps/linux/`. The digests and addresses are made up. |
| `contracts/release-manifest.json` | The public manifest of a released Linux archive: exactly ten values. This one is of an Ubuntu base; a Debian one holds `recipe.source_sha512` in place of `recipe.source_sha256`. |
| `contracts/verified-base.json` | The record kept next to a base that was extracted from a verified archive. |
| `contracts/launch-plan.json` | A resolved plan, as `LaunchPlan` is written. |
| `contracts/identity-binding.json` | One instance's identity, as an identity registry keeps it. |
| `contracts/observation.json` | One instance as observed. |
| `contracts/diagnostics.json` | The independent readiness checks of one instance. |
| `contracts/failure-kinds.json` | Every kind a failure can have. |
| `qualification/records/*.json` | Records of the reference benchmark as `QualificationRecord` is written: native Metal, native CPU, a macOS guest with the capability shim and an Ubuntu guest on Vulkan through Venus. Real runs on an Apple M4; local paths and instance names are replaced. |
| `qualification/llama-bench-*.json`, `*.log` | What `llama-bench -o json -v` printed in those runs: the JSON whole, and of the log the lines that place the layers, name the device and list the buffers. |
| `qualification/opening-post-summary.md` | The summary table of the llama.cpp developers' discussion #4167 as GitHub served the opening post on 2026-12-30, with its carriage returns: the first 61 lines of the post. |
| `backend/*.log` | Excerpts of real llama.cpp server logs: a macOS guest with the Metal capability shim, on stock Metal and on its CPU, and an Ubuntu guest on Vulkan through Venus. |
| `notebook-app/` | An application folder for `--app-dir` on a Linux guest: a Python workload on the GPU in a container, used to check a notebook kernel in an application's own environment. It builds its image in the guest, so it is a test application, not a catalog recipe. |
