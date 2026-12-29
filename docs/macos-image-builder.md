# macOS image builder

`utm-cli build macos` turns Apple's official macOS 27 restore image into one sealed, powered-off base for stock [UTM](https://mac.getutm.app/) on Apple Silicon. `utm-cli copy` makes independent working copies of that base without repeating the restore, and `utm-cli verify macos` tests the base with disposable copies.

Everything stays on the Mac that built it. Apple's licence does not allow a macOS image to be passed on, so the builder writes no archive and nothing here is meant for publication: keep the restore image and every VM bundle private.

`utm-cli` is a Swift program built with Swift Package Manager. The builder needs no catalog, no checkout of this repository, no remote service, no account and asks no questions: the restore image, the revision and the output folder are explicit values, and what the builder adds to macOS is pinned in one file, `build.toml`. Its one dependency is the TOML decoder that reads that file ([TOMLDecoder](https://github.com/dduan/TOMLDecoder) 0.4.5, MIT, pinned in `Package.resolved`).

| Part | Where | What it does |
| --- | --- | --- |
| Commands | `Sources/UTMCLI/` | Reads the arguments and prints the result. |
| Host logic | `Sources/UTMCore/` | The build configuration, digests, restore, provisioning, SSH, seeds, the Screen Sharing step, the seal record, manifests, copies and their state, the workspace, verification. Every decision, wait, retry and cleanup is here. |
| UTM adapter | `Sources/StockUTM/` | Stock UTM through its [scripting interface](https://docs.getutm.app/scripting/scripting/), one Apple Event exchange per operation. The host logic knows only the adapter protocols (`VMAdapter`, `BuildAdapter`, `ConsoleInput`). |
| Guest helpers | `Sources/UTMCore/Resources/macos/` | The shell scripts and settings that run inside the guest: first boot, prepare, seal, firewall, launcher, workspace. They only act in the guest. |

The guest helpers are compiled into the `UTMCore` library, so the installed `utm-cli` builds a base without a checkout and without a resource bundle next to it. In the repository each helper carries the prefix `macos-` in its file name; staging gives it back its guest name and mode. `build.toml` is not part of this repository: it is an input, kept in the [recipe catalog](https://github.com/romancone/utm-recipes) under `base-image/macos/27/<revision>/`.

The host logic runs system tools (`ssh`, `hdiutil`, `diskutil`, `git`, `curl`) and the shim's own upstream build scripts as single operations. The same program builds the Linux bases ([Linux image builder](linux-image-builder.md)).

## Requirements

| Item | Notes |
| --- | --- |
| Apple Silicon Mac with macOS 27 | Guest Provisioning needs macOS 27 on the Mac. The guest cannot be newer than the Mac. |
| Stock UTM 5.0.9 or later in `/Applications` | The first run asks to allow the terminal to control UTM (Apple Events). Allow it. |
| Command Line Tools | `xcode-select --install`. They build `utm-cli` itself (Swift 6) and the Metal capability shim (`xcrun clang`), so no copy ever needs a compiler. `git` comes with them. |
| macOS tools | `osascript`, `hdiutil`, `diskutil`, `ssh`, `scp`, `ssh-keygen`, `curl`, `nc`, `codesign`, `lipo`. All ship with macOS. |
| A person, once per build | A short step at the build machine's window to switch Screen Sharing on, so that Screen Sharing has its macOS permission in every copy; see [The Screen Sharing step](#the-screen-sharing-step). `--automate-consent` lets the build do it for you, and `--no-screen-sharing` skips it. |
| Memory | The base and every copy use 6 GiB by default. Run one machine at a time on a 16 GB Mac. |
| Disk | 26 GB for the restore image, about 35 GB for the base. A copy is a clone and takes only what it changes. |
| Licence | Apple's licence allows two macOS virtual machines to run at once on a Mac. |

Use an installed `utm-cli` 0.5.0 or later, or build the program from this repository:

```bash
git clone https://github.com/romancone/utm-cli.git
cd utm-cli
B=$(mktemp -d)
swift build -c release --scratch-path "$B" --manifest-cache none
"$B/release/utm-cli" version
```

The version, the exact commit and the clean state of the program are fixed when it is compiled; `utm-cli version` prints them and the manifest of every build records them. A build folder inside the checkout counts as an uncommitted change, so `--scratch-path` names a folder outside it, and `--manifest-cache none` keeps SwiftPM from reusing an answer of an earlier state of the checkout. The examples below call the program as `utm-cli`.

## Build

With explicit values:

```bash
utm-cli build macos \
  --source-url https://updates.cdn-apple.com/2026FallFCS/4686dae0-e307-41d0-91de-505318423d84/UniversalMac_27.3_26C62_Restore.ipsw \
  --build 26C62 \
  --sha256 4a7db30fe135832b8955753c21722894324640f6cf772a5cb7522cda31d9cb87 \
  --input path/to/build.toml \
  --revision r1 \
  --output ~/utm-data/images/macos-27-arm64/r1
```

Or let the command read the same values from the recipe catalog:

```bash
utm-cli build --base macos-27-arm64-r1 --output ~/utm-data/images/macos-27-arm64/r1
```

`--base` takes the restore image's address, build and SHA-256 and the revision from `base-image/macos/sources` of the catalog, and `build.toml` from `base-image/macos/27/<revision>/`. It then hands them to the same builder as explicit values; the builder itself reads no catalog. `--catalog <folder>` reads a local checkout of the catalog and `--catalog-commit <sha>` another published commit. With `--base`, none of `--source-url`, `--build`, `--sha256`, `--input` and `--revision` may be given as well.

`utm-cli --help` lists every option. The restore image is downloaded once into `~/utm-data/cache` (26 GB; an interrupted download resumes) and the workspace is in `~/utm-data/work`. `UTM_DATA` names another data folder; it moves the cache, the workspaces and the copies together. `--work` names another workspace for one build. The workspace is removed after a successful build (`--keep-work` keeps it), so `--work` must name a folder that does not exist yet or is empty, and the workspace and `--output` must be separate folders, neither inside the other; the build refuses anything else before it starts. It takes the workspace for itself before it downloads anything, and refuses one that another build holds. A restore image that is already in the cache under its file name is used after its digest is checked. Builds with different workspaces share the cache: they take turns at each file of it, so a second build waits for the first one's download and then uses the finished file. `--check-inputs` checks the arguments, `build.toml` and the folders and then stops; `--check-source` downloads and verifies the restore image and then stops.

### The input contract

A build has three kinds of input, and each comes from one place:

| Input | Where it comes from |
| --- | --- |
| Which macOS is installed: Apple's restore image, its build and its SHA-256 | `--source-url`, `--build`, `--sha256` |
| What the builder adds to macOS: `mise`, `uv`, the Metal capability shim source and the workspace, each pinned | One file, `build.toml` (`--input <file>`) |
| The builder itself | The `utm-cli` that runs, with the commit compiled into it. The manifest records it |

The revision (`--revision`) and where the result goes (`--output`) are explicit as well. `build.toml` holds exactly these values, and the build refuses a document with any other key, a missing value or the same value twice:

```toml
[tools.mise]
version = "2026.12.14"
url = "https://github.com/jdx/mise/releases/download/v2026.12.14/mise-v2026.12.14-macos-arm64.tar.gz"
sha256 = "57ee48b83441b48cecab84b88037f114621befa97ec0b67eba05d10a63155548"
archive_binary = "mise/bin/mise"

[tools.uv]
version = "0.14.0"
url = "https://github.com/astral-sh/uv/releases/download/0.14.0/uv-aarch64-apple-darwin.tar.gz"
sha256 = "9f29a3f22aff771cb5695eb5e3f77e359177e6d09ea0278b0aa3928ec6b63fb1"
archive_binary = "uv-aarch64-apple-darwin/uv"

[metal_shim]
repository = "https://github.com/trycua/cua"
commit = "043f13c29d1dd501f59e678696ab408d76ecd3e3"
path = "libs/lume/metal-capability-shim"

[workspace]
jupyterlab = "4.7.0"
python = "3.12.16"
```

The file names no restore image, no macOS build and no builder commit: whoever starts a build supplies those. Each tool is one binary taken from its release archive after the archive's SHA-256 matched. The shim is pinned by its full commit. `[workspace]` names the exact versions of JupyterLab and of the Python it runs on; see [Workspace](#workspace). A `build.toml` without `[workspace]`, written for an earlier version, is refused with the reason. The build records the catalog commit the file comes from when it knows it: the catalog read with `--base`, `--recipe-commit <sha>`, or the commit of the Git checkout the file is committed in (uncommitted changes to the file are refused). The manifest records the restore image as given, the digest of `build.toml` and the builder's version, commit and clean state.

### What it does

1. **Source.** Requires the restore image's SHA-256 to equal `--sha256`. Then it requires [Apple's restore catalog](https://mesu.apple.com/assets/macos/com_apple_macOSIPSW/com_apple_macOSIPSW.xml) to list `--build` at `--source-url` for virtual Macs (`VirtualMac2,1`) and the image's SHA-1 to equal the one listed for that address. Nothing is installed before both match. Apple lists only its current build, so an older image needs `--no-publisher-check`; the manifest says which check ran. `--check-source` stops here.
2. **Tools.** Downloads the pinned `mise` and `uv` archives once and checks their digests.
3. **Metal capability shim.** Fetches the pinned commit, runs the source's own `Scripts/build.sh` and `Scripts/verify.sh` on the Mac, and keeps the two libraries, the capability probe, their `SHA256SUMS`, the `LICENSE` and a `SOURCE` note. See [Metal capability shim](#metal-capability-shim).
4. **Restore.** UTM creates an Apple virtual machine (4 cores, 6 GiB, 64 GiB disk by default) and installs macOS from the restore image.
5. **Provisioning.** UTM's Guest Provisioning creates the console account `vmuser` with a throwaway 12-character password, automatic login and Remote Login, so Setup Assistant never appears. The build installs a throwaway SSH key and requires the guest to report `--build`.
6. **Prepare.** Installs the first-boot service of the copies and its helpers, the guest firewall, `mise`, `uv` and the shim. With the pinned `uv` it installs JupyterLab and its own Python at the versions of `[workspace]` into `/usr/local/lib/utm-base/workspace`, and installs the workspace's LaunchAgent disabled. The build requires the guest to report exactly those versions and the disabled LaunchAgent. It moves the account's secure token to a hidden, disabled helper account, so that each copy can give `vmuser` its own password. It turns off the lock after automatic login, the idle lock and sleep, and marks Setup Assistant seen.
7. **Shim in the guest.** The library in the guest must have the digest of the one built in step 3. The capability probe runs without the shim and through the launcher; both answers go into the manifest. A failed probe is a warning, not a build failure, because it depends on [a setting of the Mac](#what-the-shim-needs-from-the-mac).
8. **Self-test.** Runs the real first-boot service with a test seed, logs in with the test key through the real SSH server, requires a password login to be refused, and removes what it created.
9. **The Screen Sharing step.** See below.
10. **Seal.** Checks that the secure token was moved, that automatic login leaves the desktop unlocked, that nothing in the account's home belongs to root and that the SSH rules of the copies are in effect. It stops the workspace and keeps its LaunchAgent disabled. Then, detached from the SSH session, it gives `vmuser` and the helper random passwords nobody keeps, closes the helper, removes the build key, SSH host keys, keychains, histories and logs, removes every trace of a workspace session (token, Jupyter and IPython state, the `workspace` folder, its log) and requires JupyterLab installed, its LaunchAgent disabled and no notebook, checkpoint or cookie secret in the account's home, and shuts the guest down. A system log that cannot be erased fails the seal like any other step. After each step that succeeded it appends a `sealed <item>` line to `/var/db/utm-base/seal.txt` in the guest, and `seal=complete` after the last; the first failed step ends it with `seal=failed`. The build deletes its password and key files.
11. **Bundle.** UTM exports the machine. A stopped machine is not proof of a finished seal, so the build attaches the exported disk read-only on the Mac and reads the seal record from it. Unless every item and the completion line are there, nothing reaches the output folder and the build fails. A failed build removes its build machine from UTM; pass `--keep-failed` before the build to keep the machine for inspection. Then the bundle gets its final name, loses UTM's screenshot and is made read-only in the output folder.
12. **Record.** Writes the manifest, then reads the bundle again and compares it with the manifest.

### The Screen Sharing step

macOS grants Screen Sharing its screen and input permissions only when the switch is used at the machine itself. Screen Sharing in a copy needs them. There are three ways through this step:

| Option | What happens |
| --- | --- |
| none | The build pauses once and a person does the step at the build machine's window, as below. |
| `--automate-consent` | Your explicit authorization for the build to do the step for you. If it stops, the step is a person's, as without the option. |
| `--no-screen-sharing` | The step is skipped. The base then has no Screen Sharing permission. |

`--automate-consent` and `--no-screen-sharing` cannot be given together.

**By hand.** The build prints:

```text
ACTION NEEDED in the UTM window of build-macos-27-arm64-r1-<time> (logged in as "UTM guest"):
  1. Open System Settings > General > Sharing and switch Screen Sharing on.
  2. If it asks for a password: click the password field, press Cmd-V, then Return.
```

The build password is on the guest's own clipboard while the build waits, and is cleared afterwards. The build continues by itself when the guest reports the permission, and waits up to 45 minutes. The manifest records the step under `manual_actions`.

**With `--automate-consent`.** The build does the same thing a person does, in the guest's own System Settings, through stock UTM's input commands (`input mouse click` and `input keystroke`). Nothing in the guest is edited to grant the permission. Each input is one operation, and the build looks before each one:

1. It reads the permission, the console user and whether the machine runs with its UTM window open. It opens the Sharing pane over SSH with its settings link; this is no input yet.
2. It reads the guest's window list over SSH: the screen size and every window's position and owner, without titles. It goes on only when exactly one System Settings window of the expected size is in front and has come to rest.
3. It dismisses notification banners that would cover the switch, at most eight.
4. It clicks the switch, only if no other window covers that point and System Settings is still in front.
5. If macOS shows its authorization dialog, recognised by its size and place over the window, it pastes the build password from the guest's clipboard (Command-V) and presses Return. If the dialog stays open, it presses Escape and stops.
6. It waits for the guest to report the permission, and checks that no other sharing service changed.

It stops whenever what it sees is not what it expects: another console user, no UTM window, two settings windows, a covered switch, a change of focus, no dialog and no permission after the click, a refused password, or another service that changed. It then says why and how many inputs reached the guest, and the build falls back to the step by hand. The positions it uses are those of System Settings in the tested macOS build; on another build it may stop.

Either way the seal switches Screen Sharing off again; the permission stays, so every copy has it without anyone at its console. With `--no-screen-sharing` the build never pauses, and each copy needs the same step at its own console before Screen Sharing shows its screen.

### Output

| File | Content |
| --- | --- |
| `macos-27-arm64-r1.utm/` | The sealed base, read-only. Never import it into UTM; make copies with `utm-cli create` or `utm-cli copy create`. |
| `macos-27-arm64-r1.manifest.json` | Restore image URL, build, SHA-256 and which checks ran; the digest of `build.toml`, the pinned tools and the recipe commit, if known; builder version, commit, clean state and the digest of every guest helper; host tool versions and the compiler; guest version and seal result; the shim's source, source file digests, installed files with digests, paths and probe results; the workspace; what every copy is; timings, interventions and manual actions; hardware; bundle files with digests and the tree digest. |
| `logs/` | Build log, prepare and seal output, shim build and verification, probe answers, self-tests. |

The bundle digest (`bundle.tree_sha256`) is the SHA-256 of the sorted `<sha256>  ./<path>` lines of its files.

Three parts of the manifest describe the build itself:

| Key | Content |
| --- | --- |
| `workspace` | The JupyterLab and Python versions the guest reported, the disk use of the installation, its place and the LaunchAgent, installed and disabled. |
| `timings` | Seconds for each phase: `source`, `shim and tools`, `restore`, `provisioning`, `prepare`, `self-test`, `guest consent`, `seal`, `export`. |
| `interventions` | What a person did or was asked, by kind: `host_authorization` (macOS asks once, on first use, whether the program may control UTM), `restore`, `guest_consent` (automated with the owner's authorization and how long it took; automation stopped, after how many inputs and why; done by a person and how long the build waited; or skipped) and `sign_in` (no Apple Account is signed in). |

The manifest is always written. It stays on the Mac with the base; there is no public manifest and no archive for macOS.

## What a copy contains

There is one macOS base and one kind of copy. Every copy has the same contents:

| Part | In every copy |
| --- | --- |
| Account | `vmuser`, an administrator of the guest from the first boot, with the copy's own password (`utm-cli copy credential <name>`): System Settings and `sudo` accept it. One `sudo` rule needs no password: the Screen Sharing switch |
| Desktop | The native macOS desktop: `vmuser` logs in automatically to an unlocked session that never sleeps |
| Metal capability shim | Installed, with its launcher `utm-metal-shim`; see [Metal capability shim](#metal-capability-shim) |
| Screen Sharing | Off. Switched on and off over SSH when wanted (`utm-cli copy screen <name>`, `--off`), for `vmuser` only, reached through SSH |
| Workspace | JupyterLab, installed and off; see [Workspace](#workspace) |

Developer tools (the Command Line Tools, Xcode) are not part of this builder yet. Administrator rights in the guest give no access to the Mac.

- **Tools.** `/usr/local/bin/mise` and `/usr/local/bin/uv` at the pinned versions. No compiler, Homebrew, Xcode, application or model.
- **Applications.** `utm-app-select <folder>` installs a folder holding a `mise.toml` (with `install` and `start` tasks) for the account and starts it at login through one LaunchAgent; `utm-app-start` runs it without a desktop session. The base ships no application.
- **Sign-in.** Every copy logs in automatically to an unlocked desktop that never sleeps. The account's password is made by the copy at its first boot (8 hexadecimal characters, in `/var/db/utm-base/credential`, readable by the account only). Installation never needs it: SSH with the copy's key is enough. It is needed only to sign in at the console after a logout or through Screen Sharing.
- **Network.** SSH is the only port reachable from outside the guest. It accepts the copy's one key and no password. The guest firewall (`/usr/local/libexec/utm-base/guard.pf.conf`) also keeps the guest from reaching private and link-local addresses, IPv4 and IPv6, except name service, address assignment and IPv6 neighbour discovery on its own network; an ICMPv6 echo to such an address is blocked like any other traffic. Application ports answer on the guest's loopback; reach them through an SSH forward.
- **Firewall first.** SSH and Screen Sharing stay disabled in launchd, so macOS never starts them by itself. A root job at every boot loads the firewall and only then opens SSH, and Screen Sharing where it is switched on, for that boot. If the firewall cannot be loaded after five tries, it opens neither, closes any that runs and writes the reason to `/var/log/utm-base.log`; the copy is then reachable at its console only, and a restart tries again. System Settings therefore shows Remote Login and Screen Sharing as off; Screen Sharing is a setting of the copy, switched over SSH: `sudo /usr/local/libexec/utm-base/utm-base-desktop enable` or `disable`, which is what `utm-cli copy screen` runs. The account's `sudo` rule (`/etc/sudoers.d/utm-base-screen-sharing`) allows exactly that helper with `enable`, `disable` and `status`. `enable` starts the service only while the firewall is loaded; otherwise it records the switch, says so, and the boot job starts the service at the next start. The setting holds across restarts until it is switched off.

### Workspace

Every base built with this version carries JupyterLab, and carries it off.

| Path in every copy | Content |
| --- | --- |
| `/usr/local/lib/utm-base/workspace/` | JupyterLab and its own Python, installed with the pinned `uv` at the versions of `[workspace]`. Nothing of it is in the account's home or in an application's environment |
| `/usr/local/bin/utm-workspace` | The helper: `on`, `off`, `status`, `token`, `kernel` |
| `/Library/LaunchAgents/org.utm.base.workspace.plist` | The LaunchAgent that runs JupyterLab in the account's session. Disabled in the base and in every new copy |

`utm-cli workspace <name> web` enables the LaunchAgent in the copy and opens an SSH forward to JupyterLab, which listens on the copy's loopback address only; `utm-cli workspace <name> cli` disables it again. The token is made in the copy on first use, differs for every copy and is kept there in a file only the account can read. Files are in `~/workspace` of the copy. `utm-cli workspace <name> kernel <kernel> --python <interpreter>` adds a notebook kernel that runs on an interpreter of the copy, for example an application's own: `ipykernel` goes into a folder of its own, so nothing is installed into the application's environment. A macOS copy has no `--service` kernel, because its applications run natively. [The walkthrough](walkthrough.md#7-workspace) shows the commands.

The seal removes everything a session leaves, so no copy inherits a token, a notebook or a kernel of the build.

### Metal capability shim

On the guest's paravirtual GPU, stock Metal reports fewer Apple GPU families than the hardware supports. Some software then keeps its data in CPU memory and runs far slower than on the CPU alone. The [Lume Metal capability shim](https://github.com/trycua/cua/tree/043f13c29d1dd501f59e678696ab408d76ecd3e3/libs/lume/metal-capability-shim) (MIT licence) raises those answers inside one process.

| Path in every copy | Content |
| --- | --- |
| `/usr/local/lib/utm-base/metal-shim/LumeMetalCapabilities-arm64.dylib` | The library (`-arm64e.dylib` next to it) |
| `/usr/local/lib/utm-base/metal-shim/metal-capabilities` | The capability probe |
| `/usr/local/lib/utm-base/metal-shim/{SHA256SUMS,LICENSE,SOURCE}` | Digests of the three binaries, the licence, and the repository, commit and path they were built from |
| `/usr/local/bin/utm-metal-shim` | The launcher |

```bash
utm-metal-shim probe                         # prints the probe's answers; exit 0 when the shim is effective
utm-metal-shim run llama-server --model ...  # the same check, then the program with the shim loaded
```

- `run` loads the shim into the named program only (`DYLD_INSERT_LIBRARIES` set for that one `exec`). Nothing in the base loads it for other processes, and no file such as a launchd environment or shell profile sets it. The program must be a real executable: macOS drops the variable for its own protected binaries, including `/bin/sh`, so wrap the application binary itself, not a script.
- It never falls back. **Exit 69** with `the Metal capability shim is not installed` when the library or probe is missing. **Exit 70** with `the capability probe failed` unless the library reports itself active in the probe and the Metal device then answers for the requested Apple GPU family. In both cases the program is not started.
- `UTM_METAL_APPLE_FAMILY_MAX` sets the ceiling (default `1009`, Apple GPU family 9, the tested value). The library accepts 1001 to 1999 and stays inactive for anything else, which the probe reports as a failure. To run on stock Metal, start the program without the launcher.
- Starting needs no compiler, no administrator and no download.

#### What the shim needs from the Mac

The shim changes answers; the paravirtual device must also accept the work. On the tested Mac that requires `ForceUnrestrictedDeviceFeatureLevel` in the Mac's `com.apple.gpusw.ParavirtualizedGraphics` domain. The builder reads it and never changes it:

```bash
defaults read com.apple.gpusw.ParavirtualizedGraphics ForceUnrestrictedDeviceFeatureLevel
```

The manifest records the value and both probe answers at build time (`metal_shim.verification`). Without the setting the probe fails and `utm-metal-shim run` refuses with exit 70.

## Copies

A copy of the base is an instance like any other: `utm-cli create <name> --base <bundle.utm or macos-27-arm64-r1>`, `start`, `status`, `stop`, `restart` and `remove` work for it as [the walkthrough](walkthrough.md) describes, with resources and an application chosen at creation. The `copy` commands below are the earlier spelling of the same operations, plus the three that only a macOS copy has: `credential`, `screen` and `drop-seed`.

```bash
B=~/utm-data/images/macos-27-arm64/r1/macos-27-arm64-r1.utm
utm-cli copy create "$B" demo             # add --key <key.pub>
utm-cli copy start demo                   # first start: setup, one restart, then SSH
utm-cli copy ssh demo                     # a shell, or: utm-cli copy ssh demo <command>
utm-cli copy credential demo              # the copy's own password
utm-cli copy screen demo                  # switch Screen Sharing on over SSH and open it through an SSH forward
utm-cli copy screen demo --off            # close the forward and switch it off again
utm-cli copy stop demo                    # add --force to allow cutting the power
utm-cli copy drop-seed demo               # detach the seed disk, and only it, after the first start
utm-cli copy remove demo
utm-cli copy list
```

- **Names and state.** `create` reserves the name by creating its state folder (`~/utm-data/instances/<name>/`), which only one caller can do, and writes the copy's record there at once: its whole identity, in state `creating`. A name that is taken, by a copy or by any other folder, is refused and left as it is. One process at a time creates, finishes or removes the copy of a name: each holds a lock for that name (`~/utm-data/instances/.locks/<name>.lock`) from its first step to its last, so a removal and a creation of the same name never run side by side.
- **The base is only read.** `create` compares the base with its manifest (this reads the whole disk and takes about two minutes; `--skip-base-check` leaves it out), clones it (an APFS clone, so it is quick and small) and makes the clone writable before UTM sees it. A read-only bundle is never imported. Nothing is set up in the base again.
- **Every copy is a different Mac.** It gets its own UTM identifier, hardware addresses and Apple Virtualization machine identifier, so its serial number and platform UUID differ from the base's and from every other copy's. This is not optional. The identity is decided once, before anything is cloned, and compared with the base's and with every other copy's; a reused identifier is refused.
- **Identity records.** Every identity is kept in `~/utm-data/instances/.identities/<name>.json` before anything is cloned, and stays there until the copy is removed. The comparison needs every other copy's record. A folder in `~/utm-data/instances` whose record is missing, damaged or names another copy may hold any identity, so while one exists `create` and `start` refuse and name it; `copy list` shows it. Repair the record or remove the folder. The same holds when `~/utm-data/instances` itself cannot be listed. A record that names another copy than its folder is not acted on at all: the copy is not started, stopped or removed on its word.
- **What UTM registered is checked before every boot.** UTM keeps its own copy of the bundle, and that is what the machine boots with. Before a copy is called ready, and again before every start, `utm-cli` asks UTM where that bundle is, reads its configuration (read only) and requires its UTM identifier, hardware addresses and Apple machine identifier to be the ones in the copy's record. Every network adapter counts: one with no hardware address, or an invalid one, is refused like a changed one. A changed, reused or unreadable configuration is refused and the machine is not started.
- **Failed and interrupted creation.** If a step of a new creation fails, `create` removes what the copy consists of: its machine in UTM, if UTM holds it under this copy's identifier and name, and only then its folder. If UTM cannot be asked, refuses the deletion or still lists the machine afterwards, the folder and its record stay, the error says so, and `copy remove` can try again: the record is what names the machine. If `create` is interrupted (the process is killed, the Mac loses power), the record stays. The same `create` command again finishes that creation with the recorded identifier, hardware addresses, machine identifier, instance ID and SSH key. If UTM already holds the machine it is kept and not imported a second time; a clone that never reached UTM is made again from the base, since it was never started. If finishing fails, nothing is removed: the record and the machine UTM holds stay for the next try. A key given with `--key` is recorded, so the retry completes whichever of its two steps is missing (the copied public key, the link to its private key) and refuses another key. An interrupted copy cannot be started; for another base its name is refused; `copy remove` discards it.
- **A replacement is a new Mac.** A copy created under the name of a removed one gets a new identity, instance ID and key; nothing of the removed copy is reused. `verify` shows this with a real replacement.
- **Seed.** The seed is four lines of data: a format name, an instance ID, the host name and one Ed25519 public key. At first boot the copy's own service reads them as data, refuses a malformed seed or more than one seed disk, sets the host name, SSH host keys and the account password, makes the account an administrator of the copy, and restarts once. A step that fails is tried again every 30 seconds, and the copy counts as set up only when all of them succeeded. Without `--key` the copy gets a new SSH key.
- **Start.** `start` waits until the copy accepts its key on SSH and only then calls it ready; otherwise it fails and says so. Then it minimizes the copy's UTM window. The window is the VM's display, and the display is its GPU: do not close it and do not run the copy headless. `--show` leaves it open.
- **Stop.** `stop` asks the copy to shut down over SSH with its owner's rights, then through UTM, and reports success only once UTM shows it stopped. A copy that does not shut down keeps running and `stop` fails; `utm-cli stop <name> --force` may then cut its power. It prints which of these happened.
- **Remove.** `remove` deletes the machine in UTM only if UTM's machine with the recorded identifier still has the copy's name, checks that UTM no longer lists it, and then removes the state folder. It reports success only when the folder is gone; any failure on the way is an error and leaves the record.
- **Seed disk.** `drop-seed` detaches one drive: the one whose identifier the copy's record names as its seed, found in the configuration UTM holds. Every other drive stays attached. It refuses a copy that has not finished its first start, a running copy, and any layout in which the seed cannot be told apart for certain (more than one such drive, the first drive, or a writable one). If the machine has no drive with that identifier any more, only the record is brought up to date.
- **Screen Sharing.** `screen` switches Screen Sharing on in the running copy over SSH and counts it as on only when the guest reports the service running. It reports four things apart: the service listens; macOS's permission for it is granted in the copy, or is missing (a base built with `--no-screen-sharing`: the viewer then connects and shows no desktop until a person allows it once at the copy's window, as in [The Screen Sharing step](#the-screen-sharing-step)); Screen Sharing answers through an `ssh` forward from a loopback port of the Mac; and the viewer was started. A viewer that cannot be started is an error and leaves the forward open. What the viewer shows is for the person to see: the command does not claim it. The forward is recorded with its process identifier and start time, so stopping the copy later ends that process and never another one that got the same identifier. `screen --off` switches Screen Sharing off in the copy and ends the forward; it says the forward is closed only when its process was seen to end, and says so when none was running. Sign in with `vmuser` and the password from `copy credential`.

## Verify on this Mac

```bash
utm-cli verify macos --base ~/utm-data/images/macos-27-arm64/r1/macos-27-arm64-r1.utm
```

1. Checks that the base matches its manifest and has no writable file. If either fails it stops there: no copy is created from such a base. It also records whether the base's own build passed the capability probe; a base whose build did not is unqualified for GPU work.
2. Makes three copies, one at a time: two for isolation, and a replacement, created under the name of the first after that one was removed. Each is created and started, which includes the check of what UTM registered.
3. For each copy it checks that its UTM identifier, hardware address and Apple machine identifier differ from the base's, that the machine UTM registered has the identity in the copy's record, that the guest's adapter has the copy's hardware address and that the guest was set up from this copy's seed. It checks the host name, the owner's administrator rights (in the `admin` group from the first boot, `sudo` refused without a password and running as root with the copy's own password, again after a restart; one `sudo` rule without a password for the Screen Sharing helper's three commands), the refused password login, the unlocked desktop session after automatic login and the pinned tools. For a base whose manifest records the workspace it checks that JupyterLab is installed at the base's version and off, that its LaunchAgent is disabled, that no token, session, notebook or log of an earlier session is in the account's home and that nothing listens on its port.
4. Compares each copy with every copy before it, the removed one it replaces included: UTM identifier, hardware address, Apple machine identifier, platform UUID, serial number, SSH host key, instance ID and account password must differ, and the earlier copy's key must be refused. It looks for the earlier copies' markers on the disk before the copy writes its own.
5. Checks the shim in every copy: its digest against the manifest, `SHA256SUMS`, signature and notices, no compiler in the copy, and the capability probe with and without it. The GPU check passes only when the probe passes in the copy and passed at the build: two failed probes are not a match. A probe counts as passed or failed only by the launcher's own exit status (0 or 70); an SSH failure is an error, never a failed probe. With a ceiling the library does not accept the launcher must refuse (exit 70). The refusal without the library (exit 69) is covered by the offline tests, which run the real launcher: a copy's account cannot remove the library.
6. Checks the guest firewall: the installed ruleset has the manifest's digest, the boot job reports it loaded before it opened SSH, a listener in the guest on another port is first seen listening, then does not answer from the Mac and does answer on the guest's loopback, SSH is reachable, name service and a public HTTPS address work. In a new copy nothing may answer for Screen Sharing. On the second copy it is switched on over SSH: the guest must report it running and, when the build had the manual step, its permission granted; it must answer in the guest, not from the Mac, and give its protocol greeting through the SSH forward.
7. Restarts the copy, records how it stopped, and checks that its host key, platform UUID, serial number, instance, data and probe result are unchanged. On the second copy Screen Sharing must still be on after the restart and reachable through the forward only, tried at the address the copy has after the restart; then it is switched off over SSH, nothing may answer, the forward's process must have ended and its port on the Mac must no longer listen. Then it removes the copy. It stops and removes only copies this run created, and counts only those when it checks that none is left; the results are written even when the run ends on an error. With `--keep-failed` a copy stays in UTM when one of its checks failed or the run ended on an error; if that is the first copy, the replacement under its name is recorded as not exercised and the kept copy is left as it is.
8. Checks that the base still matches its manifest and that no machine of the run is left in UTM.

What needs root in the guest is checked at the build, in the build machine: the loaded firewall rules. The boot job's handling of a firewall that cannot be loaded is not exercised by `verify`, because a copy's account cannot run it.

Results are in `results.tsv`, `shutdowns.txt` and `verify.log` in the report folder (`--report`, by default `~/utm-data/work/verify-<name>-<time>`). `verify` runs no application; test a GPU workload on a copy with `utm-metal-shim run`.

## Limits

- **Private image.** The base holds macOS; keep it and its copies on the Mac that built it.
- **Host setting.** The shim is effective only with the Mac's setting described [above](#what-the-shim-needs-from-the-mac). The builder does not change it.
- **Private interfaces.** The shim relies on Metal implementation details that Apple may change in any release. Test each macOS version of the Mac and of the guest before relying on it.
- **Restore catalog.** Apple lists only the current build. Later builds of the same image need `--no-publisher-check` and rely on `--sha256` alone.
- **Compiler.** The shim's bytes depend on the Mac's compiler, so its digest differs between Macs with different Command Line Tools. The manifest records the compiler, the source digests and the result.
- **Copies stop hard.** See `stop` above.
- **Administrator without a secure token.** The owner's account is an administrator but holds no secure token: the build moves it away so that every copy can be given its own password. What macOS reserves for a volume owner (for example installing a system update or changing startup security) is therefore not available in a copy. Apple's developer tools are not installed.
- **Registered identity.** The check before boot reads the bundle UTM keeps in its own container. If macOS denies the program that runs `utm-cli` access to another application's data, the check fails and the copy is not started.
- **Console access.** Anyone who can open the copy's UTM window, or who has root in the guest, can use its desktop.

## Tests

```bash
swift test
```

The tests need no virtual machine, no UTM and no network. They cover the input contract of `build.toml`, the embedded guest helpers (the same bytes as the files of the repository, names and modes after staging, shell syntax), the automated Screen Sharing step against a stand-in guest and console (the dialog, every reason to stop, no input into an unexpected window), the workspace's cleanup in the seal, the restore identity and Apple's catalog, unsafe workspace and output paths, a wrong restore image digest, the seal record (complete, a machine stopped before the seal ran, a seal interrupted halfway, a failed credential replacement), the password helper's exit status, SSH failures against program results, probe outcomes, the launcher's refusal without the shim, owned processes, the seed and the guest's reader of it, copy creation (own identity, conflicting names, failed creation and what it removes, a tampered base), the identity gate before boot (reused identifiers, unreadable identity records, a registered machine whose identity changed), creation interrupted at three points and finished with the same identity, storage and seed, a replacement under a used name, cleanup that checks ownership, stop outcomes, and the UTM adapter's argument passing. A change to the build or the guest files also needs a real build and `utm-cli verify macos` on an Apple Silicon Mac.
