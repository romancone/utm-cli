# Fixtures

Plain files that show the formats `UTMCore` reads and writes. They are data, not Swift: any program can read them, and the tests of this repository and of the external consumer in `Tests/UTMCoreConsumer/` read the same files. [docs/library.md](../../docs/library.md) describes each format.

| Path | What it is |
| --- | --- |
| `catalog/` | A small recipe catalog laid out like `romancone/utm-recipes`: one Ubuntu, one Debian and one macOS base, and one application for Linux and one for macOS. The digests and addresses are made up. |
| `contracts/release-manifest.json` | The public manifest of a released Linux archive: exactly ten values. This one is of an Ubuntu base; a Debian one holds `recipe.source_sha512` in place of `recipe.source_sha256`. |
| `contracts/launch-plan.json` | A resolved plan, as `LaunchPlan` is written. |
| `contracts/identity-binding.json` | One instance's identity, as an identity registry keeps it. |
| `contracts/observation.json` | One instance as observed. |
| `contracts/diagnostics.json` | The independent readiness checks of one instance. |
| `contracts/failure-kinds.json` | Every kind a failure can have. |
| `backend/*.log` | Excerpts of real llama.cpp server logs: a macOS guest with the Metal capability shim, on stock Metal and on its CPU, and an Ubuntu guest on Vulkan through Venus. |
