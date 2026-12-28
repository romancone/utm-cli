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
| Processes | `CommandRunner` | The programs the core starts and waits for go through it, each with an argument vector that no shell interprets. It must be safe to call from two threads: a benchmark samples the GPU while it sends requests. |

Which programs those are depends on what is called:

| Part of the core | Programs |
| --- | --- |
| Instances: verification, creation, lifecycle, readiness | `zipinfo`, `unzip`, `cp`, `hdiutil`, `ssh-keygen`, `ssh`, `scp`, `nc`, `ps` |
| Benchmark | `ssh`, and `ioreg` for the GPU's load. A runner that does not run `ioreg` gets a benchmark with a recorded failure, and no GPU backend can be verified in it; a workload whose log places no layer on a GPU is still reported as `cpu` |
| macOS image build and `Verifier` | also `curl`, `git`, `sw_vers`, `sysctl`, `defaults`, `xcrun`, `xattr`, `diskutil`, `pfctl`, and `/bin/sh` and `/bin/bash`, which run the upstream shim's own build and check scripts and the guest scripts: those are explicit shell invocations of script files, not command lines assembled by the core |

One program does not go through the runner: the SSH forward for a macOS copy's Screen Sharing keeps running after the call, so `openScreenTunnel` starts it with its `spawn` argument. A caller that intercepts every process passes its own `spawn` when it calls `openScreenTunnel` itself. `Verifier` opens that forward on its own and takes no such argument: a verification run starts one real `ssh` for it.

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
| `remove` | Only a stopped instance, and only once the machine under its identifier was read and seen to have its name and its identity. A configuration that cannot be read or holds another identity fails with `identityConflict`: the adapter gets no delete request, and the record and the registry entry stay for another try. Deletes the machine, the registry entry and the instance's folder, in that order; never the base or anything outside the instance. If the adapter no longer lists a machine under the recorded identifier, there is nothing to verify and nothing to delete there: the registry entry and the folder are removed and the adapter is not asked. A listing that fails is an error, never "absent". |
| `replace` | A new instance from another plan in place of an existing one. Refused before anything is made when the old instance has a drive attached that is neither its base's nor its first-boot disk (`notPermitted`: attached data is not handed over), or when the plan declares a `tcp` interface or has autostart off, neither of which can be verified. The replacement's name is locked from before it is made until the operation ends. The replacement is kept only when every interface is `verified`; otherwise it is stopped and removed and the original is started again, but only once the replacement is confirmed stopped. Before the original is removed, what is under the replacement's name is checked, under its lock, to be the machine that was verified. |
| `connections` | Each declared interface with its `state`: `unreachable`, `failing` (a server error, or the caller's check did not pass), `reachable` (it answered; nothing shows that it works) or `verified` (a 2xx answer at the declared address or at the caller's check; for a WebSocket the switch of protocols). The core knows no application: a check is a path the caller names, kept with the instance. |
| `LaunchInputs.prepare`, `Planner.plan` | A secret is a name and a mark. A value for a marked name fails with `invalidInput` before there is a plan, in the environment file, in an override and in a plan a caller built or changed; `create` checks again before it reserves the name. No value of a marked name is kept, handed to a guest or carried to a replacement: the environment file a guest gets has no line for it, the recipe's default included. A setting that holds an interface's port cannot be marked. |
| `Compatibility.evaluate` | `verified` only for a record whose application files, base inputs, runtime and GPU path are the ones in hand; the same names with other content are `untested`, and so is a record that does not name every input of the base. The records are the caller's: `CatalogSnapshot.tested()` reads a catalog's `docs/results/tested.toml`. |
| `diagnose` | Seven checks, each on its own: `boot`, `connectivity`, `ssh`, `storage`, `service`, `acceleration`, `benchmark`. A check that could not be made is `untested`, not `failed`. Which checks make an instance ready is the caller's decision. |
| `benchmark` | One declared request, once cold and several times warm, with the workload's identity and the Mac's GPU load. A failed request is a failure in the report; the workload is never changed. The report's `backend` is what the workload was seen to run on, see below. |

**One operation at a time.** `create`, `start`, `stop`, `restart`, `shutdownAndRelease`, `replace`, `remove`, `benchmark` and the macOS desktop operations each hold a lock on the instance's name from their first step to their last; `restart` holds it from the request to shut down until the guest accepts its key again. A second operation on the same name, from this process or another, fails at once with `state` and changes nothing. Each operation reads the instance's record after it holds the lock, so none works from what an earlier one left behind. The read-only calls (`observe`, `discover`, `reconcile`, `diagnose`) take no lock.

**Offered and observed backend.** A guest offers a GPU path: Vulkan through Venus in Ubuntu, Metal with the capability shim in macOS. That is `LaunchPlan.computeBackend` and the `acceleration` check, and it says nothing about a workload. A benchmark reports separately what the measured workload ran on, as `backend.observed` with the observations it rests on in `backend.basis`:

| `observed` | Seen |
| --- | --- |
| `cpu` | The server's log places no layer on a GPU device |
| `vulkan-venus` | Layers placed on the Venus device, and the Mac's GPU busy during the warm requests |
| `metal-shim` | Layers placed on a Metal device, the serving process started with the shim, and the Mac's GPU busy |
| `metal` | Layers placed on a Metal device by a process without the shim, and the Mac's GPU busy: stock Metal |
| `unverified` | Anything less: the address is not one inside the guest, it is served by another process than the instance's application, the log says nothing about placement, the shim or the GPU load could not be read, or the GPU was idle |

The evidence comes only from the process that answers the measured address: the one container (Ubuntu) or process (macOS) with a TCP listener on that port and loopback address. It must be the same run before the requests, after them and after its log was read, and only what its current start logged counts. The log is read for what a llama.cpp server says when it loads a model (`offloaded N/M layers`, `using device …`). If that process cannot be singled out or identified, or its log says nothing of the kind, the result is `unverified`, never a guess.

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
| Server logs | `backend/*.log` | Excerpts of real server logs for the four ways a workload ran, which the backend tests read. |

## What a stand-in adapter proves

The consumer package and the repository's own tests run against stand-in adapters. They prove the core's decisions: what is verified, refused, retried and cleaned up. They say nothing about a real virtual machine. Stock UTM is qualified on a Mac with real guests, and an adapter of your own needs its own qualification.
