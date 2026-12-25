# UTMCore as a library

`UTMCore` is the part of utm-cli that decides things: it verifies bases, resolves a plan, gives every instance an identity, prepares it, and runs its lifecycle through an adapter that the caller supplies. The `utm-cli` program is one caller; a host service of your own can be another.

```text
UTMCLI ────────────────> UTMCore
  └──> StockUTM ───────> UTMCore
Your program ──────────> UTMCore
  └──> your adapter ───> UTMCore
```

`UTMCore` depends on neither `UTMCLI` nor `StockUTM`. It parses no command line, prints nothing, opens no window and sends no Apple Event. Its one package dependency is a TOML decoder. It runs on macOS 15 or later on Apple Silicon.

## Use it

Pin the package to an exact revision and take only the library product:

```swift
// Package.swift
dependencies: [.package(url: "https://github.com/romancone/utm-cli", revision: "<full commit>")],
targets: [.target(name: "Host", dependencies: [.product(name: "UTMCore", package: "utm-cli")])]
```

[Tests/UTMCoreConsumer](../Tests/UTMCoreConsumer) is a complete package that does this, with its own adapter, identity registry and command runner. It runs without the CLI, stock UTM or a window session:

```bash
cd Tests/UTMCoreConsumer
swift package show-dependencies
swift test
```

## What the caller supplies

| Part | Protocol or type | Notes |
| --- | --- | --- |
| Execution | `VMAdapter` | Ten operations: `version`, `list`, `start`, `stop`, `delete`, `importBundle`, `addresses`, `removeDrive`, `registeredBundle`, `release`. Each is one operation; the core does the sequencing, waiting and checking. `BuildAdapter` adds what only an image build needs. |
| Identities | `IdentityRegistry` | `reserveOrLoad`, `bindings`, `release`. The registry is the one place an identity is kept first, so a retry or a recovery gets the identity of the first attempt. Without one, files in the data root are used. |
| Storage | `DataRoot` | The folder for instances' state. |
| Processes | `CommandRunner` | The programs the core starts and waits for (`cp`, `hdiutil`, `ssh`, `ssh-keygen`, `unzip`, `zipinfo`, `nc`) go through it, with an argument vector and no shell. It must be safe to call from two threads: a benchmark samples the GPU while it sends requests. |

One program does not go through the runner: the SSH forward for a macOS copy's Screen Sharing keeps running after the call, so `openScreenTunnel` starts it with its `spawn` argument. A caller that intercepts every process passes its own `spawn` there as well.

The core keeps no policy: who may do what, which instance gets the GPU, when to retry or give up, and how long an operation may take are the caller's.

## The flow

```swift
let verifier = ArtifactVerifier(runner: runner)

// 1. A base: compared with its manifest and the caller's pins. Nothing is downloaded.
let checked = try verifier.verifyArchive(zip, manifest: manifestFile, pin: pin)      // before extraction
let base = try verifier.extract(zip, checked: checked, pin: pin, into: folder)       // a read-only bundle and its record
// or, for a base that is already on this Mac (an extracted Ubuntu base, or a macOS base with its build manifest):
let base = try verifier.verifyLocal(bundle: bundleURL, pin: pin)

// 2. A plan: exact, and the same for the same inputs.
let plan = try Planner.plan(name: "lab", base: base, baseResources: resources, application: recipe, settings: ["CONTEXT_SIZE": "8192"])

// 3. An instance, through your adapter and registry.
let instances = CopyManager(runner: runner, vm: adapter, data: DataRoot(folder), registry: registry)
let record = try instances.create(plan: plan, base: base)
let started = try instances.start("lab")
let checks = try instances.diagnose("lab")
let how = try instances.stop("lab")                 // allowForce: true to permit cutting the power
try instances.remove("lab")
```

| Operation | What it guarantees |
| --- | --- |
| `create(plan:base:)` | The base is only read. The identity is kept in the registry before anything is cloned. The same call again finishes an interrupted creation with the same identity, or returns the finished instance. Other inputs under the same name fail with `conflictingInputs`. A missing, inherited or reused identity fails with `identityConflict` before the adapter is asked. A creation that fails removes only what it made. |
| `start` | Succeeds when the instance already runs. Before a boot the identity is checked again against the registry and against the configuration the adapter holds. The first start confirms that the guest booted as this instance; no later start repeats first boot. |
| `stop` | Asks the guest, then the adapter, and succeeds only when the adapter reports the machine stopped. Without `allowForce` a guest that does not shut down fails with `notPermitted` and keeps running. Succeeds when already stopped. |
| `restart` | `stop`, the confirmed stop, then `start`. |
| `shutdownAndRelease` | `stop`, the confirmed stop, then the adapter's `release`. The instance and its identity stay. |
| `observe`, `discover`, `reconcile` | Read only. A machine the adapter holds that no instance owns is reported and left alone. Nothing is repaired or deleted. |
| `remove` | Only a stopped instance, and only if the machine under its identifier still has its name and its identity. Deletes the machine, the instance's folder and its registry entry; never the base or anything outside the instance. |
| `diagnose` | Seven checks, each on its own: `boot`, `connectivity`, `ssh`, `storage`, `service`, `acceleration`, `benchmark`. A check that could not be made is `untested`, not `failed`. Which checks make an instance ready is the caller's decision. |
| `benchmark` | One declared request, once cold and several times warm, with the workload's identity and the Mac's GPU load. A failed request is a failure in the report; the workload is never changed. |

## Failures

Every failure the core raises itself is a `UTMError` with a `kind`, a message for a person and an exit status. An error of the system, such as a folder that cannot be created, can pass through as it is, without a kind; treat it like `other`:

```swift
do { try instances.start("lab") }
catch let failure as UTMError { react(to: failure.kind) }
catch { react(to: .other) }
```

Decide by the kind:

| Kind | Meaning |
| --- | --- |
| `invalidInput` | A name, an argument or a document of the wrong form |
| `missingData` | A file, a manifest, a record or a pin that is not there |
| `digestMismatch` | Bytes that are not the pinned ones |
| `incompatible` | Guest, architecture, compute backend or application that do not go together |
| `identityConflict` | A missing, inherited or reused identity |
| `conflictingInputs` | The same name with other inputs than it was created with |
| `state` | The instance is not in the state the operation needs |
| `notPermitted` | An action that needs explicit permission, such as a forced shutdown |
| `adapter` | The adapter failed or refused |
| `guest` | The guest did not answer, or answered with a failure |
| `other` | Anything else |

## Formats

These are plain files. [Tests/fixtures](../Tests/fixtures) holds an example of each, and the tests check that the examples are what the library reads and writes.

| Format | Example | Notes |
| --- | --- | --- |
| Recipe catalog | `catalog/` | The layout of [utm-recipes](https://github.com/romancone/utm-recipes). `base-image/ubuntu/sources` has lines `<release>-arm64-r<N>=<serial> <url> sha256:<digest>`; `base-image/macos/sources` is TOML with one table for each base. An application is a folder `apps/<os>/<name>/<revision>/` of at most three files. |
| Release manifest | `contracts/release-manifest.json` | The public manifest of an Ubuntu archive: `os`, `release`, `arch`, `revision`, `built_utc`, `sha256`, `recipe.commit`, `recipe.source_sha256`, `recipe.cloud_init_sha256`, `builder.commit`. Any other key is an error. |
| Verified base | `contracts/verified-base.json` | Written next to an extracted Ubuntu bundle as `<base>.verified.json`: the pins, the archive and bundle digests, what was compared and what was not. |
| Launch plan | `contracts/launch-plan.json` | The base, resources, first-boot options, the application with the digests of its files, and the overridden settings. |
| Identity binding | `contracts/identity-binding.json` | The UTM identifier, hardware addresses, first-boot instance identifier, first-boot drive and, for Ubuntu, the loopback SSH port. A macOS binding also holds the Apple machine identifier. |
| Observation | `contracts/observation.json` | One instance as the record and the adapter show it. |
| Diagnostics | `contracts/diagnostics.json` | The seven checks with `passed`, `failed` or `untested`. |
| Failure kinds | `contracts/failure-kinds.json` | The values of `kind`. |

## What a stand-in adapter proves

The consumer package and the repository's own tests run against stand-in adapters. They prove the core's decisions: what is verified, refused, retried and cleaned up. They say nothing about a real virtual machine. Stock UTM is qualified on a Mac with real guests, and an adapter of your own needs its own qualification.
