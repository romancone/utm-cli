# Contributing

Thank you for helping. Contributions are accepted under the [Apache-2.0 license](LICENSE).

## Before you open a pull request

- Run the offline tests: `swift test`. They need no virtual machine, no UTM and no network. `--scratch-path <folder outside the checkout>` keeps the build folder out of the checkout.
- A change to the library's public interface, to the guest helpers or to the fixtures also needs the external consumer: `cd Tests/UTMCoreConsumer && UTM_CLI_URL=<path to a clone named utm-cli> swift test`. See [its README](Tests/UTMCoreConsumer/README.md).
- A change that affects a build machine, a guest helper, the seal or the archive also needs a real build and its verification on an Apple Silicon Mac with stock UTM: `utm-cli verify linux` for each Linux distribution it touches, `utm-cli verify macos` for macOS. Build the program for that from a clean commit, as [docs/release.md](docs/release.md) shows, so the records name it. Say in the pull request which UTM and macOS versions you used and paste the `PASS` line and, for Linux, the archive SHA-256.
- Everything that runs on the Mac is Swift: decisions, order, waits, retries, cleanup and records. Shell is for what runs inside a guest. A new guest helper is a file in `Sources/UTMCore/Resources/linux/` or `Sources/UTMCore/Resources/macos/`, named with the prefix `linux-` or `macos-`, and an entry with its guest name and mode in `Sources/UTMCore/GuestAssets.swift`.
- Prefer established tools and formats (cloud-init, NoCloud, UTM's scripting interface, ZIP, TOML) over new ones. Explain any custom format or protocol in the pull request.

## Keep out of the repository

- VM bundles, archives, disk images, models, logs and build folders.
- Keys, tokens, passwords and real environment files.
- Host names, user names, home-folder paths and other details of your machine, in code, tests, docs and commit messages.

## Layout

| Path | Content |
| --- | --- |
| `Package.swift` | The targets, and the builder's identity: the commit and clean state compiled into the program. |
| `Sources/UTMCLI/` | The `utm-cli` program: arguments in, results out. |
| `Sources/UTMCore/` | The library: the builders of the three bases, verification, catalog and plans, identities, instances and their lifecycle, the workspace, readiness and benchmark. |
| `Sources/UTMCore/Resources/linux/`, `Sources/UTMCore/Resources/macos/` | The guest helpers, compiled into the library. Ubuntu and Debian share `linux/`. |
| `Sources/StockUTM/` | The adapter to stock UTM through its scripting interface. |
| `Tests/UTMCoreTests/` | Tests that run without a virtual machine. |
| `Tests/UTMCoreConsumer/` | A package of its own that uses only the library product. |
| `Tests/fixtures/` | Plain files in the formats the library reads and writes. |
| `docs/` | Guides. |
