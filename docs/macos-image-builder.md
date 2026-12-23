# macOS image builder

`builder/macos/build` turns Apple's official macOS 27 restore image into one sealed, powered-off base for stock [UTM](https://mac.getutm.app/) on Apple Silicon. `builder/macos/copy` makes independent working copies of that base without repeating the restore, and `builder/macos/verify` tests the base with disposable copies.

Everything stays on the Mac that built it. Apple's licence does not allow a macOS image to be passed on, so the builder writes no archive and nothing here is meant for publication: keep the restore image and every VM bundle private.

The builder drives stock UTM through its [AppleScript interface](https://docs.getutm.app/scripting/scripting/) and Apple's Guest Provisioning. It holds no catalog: the restore image, the pinned tools and the revision are inputs on the command line. `builder/build macos` and `builder/build ubuntu` are the common entry point; each runs the builder of that system with the same options ([Ubuntu](ubuntu-image-builder.md)).

## Requirements

| Item | Notes |
| --- | --- |
| Apple Silicon Mac with macOS 27 | Guest Provisioning needs macOS 27 on the Mac. The guest cannot be newer than the Mac. |
| Stock UTM 5.0.9 or later in `/Applications` | The first run asks to allow the terminal to control UTM (Apple Events). Allow it. |
| Command Line Tools | `xcode-select --install`. The build compiles the Metal capability shim on the Mac with `xcrun clang`, so no copy ever needs a compiler. `git` and `swift` come with them. |
| macOS tools | `bash`, `osascript`, `hdiutil`, `ssh`, `shasum`, `plutil`, `jq`, `curl`, `tar`, `openssl`, `codesign`, `lipo`. All ship with macOS. |
| A person, once per build | About a minute at the build machine's window to switch Screen Sharing on; see [The one manual step](#the-one-manual-step). `--no-screen-sharing` skips it. |
| Memory | The base and every copy use 6 GiB by default. Run one machine at a time on a 16 GB Mac. |
| Disk | 26 GB for the restore image, about 35 GB for the base. A copy is a clone and takes only what it changes. |
| Licence | Apple's licence allows two macOS virtual machines to run at once on a Mac. |

## Build

```bash
git clone https://github.com/romancone/utm-cli.git
cd utm-cli
builder/build macos \
  --source-url https://updates.cdn-apple.com/2026FallFCS/4686dae0-e307-41d0-91de-505318423d84/UniversalMac_27.3_26C62_Restore.ipsw \
  --build 26C62 \
  --sha256 4a7db30fe135832b8955753c21722894324640f6cf772a5cb7522cda31d9cb87 \
  --inputs path/to/inputs.json \
  --revision r1 \
  --output ~/utm-data/images/macos-27-arm64/r1
```

`builder/macos/build --help` lists every option. The restore image is downloaded once into `~/utm-data/cache` (26 GB; an interrupted download resumes) and the workspace is in `~/utm-data/work`; set `UTM_DATA` or pass `--cache` and `--work` to use other folders. A restore image that is already in the cache under its file name is used after its digest is checked.

### The inputs document

One JSON file pins what the build adds to macOS. It holds exactly these values:

```json
{
  "tools": {
    "mise": {
      "version": "2026.12.14",
      "url": "https://github.com/jdx/mise/releases/download/v2026.12.14/mise-v2026.12.14-macos-arm64.tar.gz",
      "sha256": "57ee48b83441b48cecab84b88037f114621befa97ec0b67eba05d10a63155548",
      "archive_binary": "mise/bin/mise"
    },
    "uv": {
      "version": "0.14.0",
      "url": "https://github.com/astral-sh/uv/releases/download/0.14.0/uv-aarch64-apple-darwin.tar.gz",
      "sha256": "9f29a3f22aff771cb5695eb5e3f77e359177e6d09ea0278b0aa3928ec6b63fb1",
      "archive_binary": "uv-aarch64-apple-darwin/uv"
    }
  },
  "metal_shim": {
    "repository": "https://github.com/trycua/cua",
    "commit": "043f13c29d1dd501f59e678696ab408d76ecd3e3",
    "path": "libs/lume/metal-capability-shim"
  }
}
```

Each tool is one binary taken from its release archive after the archive's SHA-256 matched. The shim is pinned by its full commit. If the document comes from a Git checkout, the build records that commit and refuses uncommitted changes to the document; `--source-commit` records one explicitly.

### What it does

1. **Source.** Requires the restore image's SHA-256 to equal `--sha256`. Then it requires [Apple's restore catalog](https://mesu.apple.com/assets/macos/com_apple_macOSIPSW/com_apple_macOSIPSW.xml) to list `--build` at `--source-url` for virtual Macs (`VirtualMac2,1`) and the image's SHA-1 to equal the one listed for that address. Nothing is installed before both match. Apple lists only its current build, so an older image needs `--no-publisher-check`; the manifest says which check ran. `--check-source` stops here.
2. **Tools.** Downloads the pinned `mise` and `uv` archives once and checks their digests.
3. **Metal capability shim.** Fetches the pinned commit, runs the source's own `Scripts/build.sh` and `Scripts/verify.sh` on the Mac, and keeps the two libraries, the capability probe, their `SHA256SUMS`, the `LICENSE` and a `SOURCE` note. See [Metal capability shim](#metal-capability-shim).
4. **Restore.** UTM creates an Apple virtual machine (4 cores, 6 GiB, 64 GiB disk by default) and installs macOS from the restore image.
5. **Provisioning.** UTM's Guest Provisioning creates the console account `vmuser` with a throwaway 12-character password, automatic login and Remote Login, so Setup Assistant never appears. The build installs a throwaway SSH key and requires the guest to report `--build`.
6. **Prepare.** Installs the first-boot service of the copies and its helpers, the guest firewall, `mise`, `uv` and the shim. It moves the account's secure token to a hidden, disabled helper account, so that each copy can give `vmuser` its own password. It turns off the lock after automatic login, the idle lock and sleep, and marks Setup Assistant seen.
7. **Shim in the guest.** The library in the guest must have the digest of the one built in step 3. The capability probe runs without the shim and through the launcher; both answers go into the manifest. A failed probe is a warning, not a build failure, because it depends on [a setting of the Mac](#what-the-shim-needs-from-the-mac).
8. **Self-test.** Runs the real first-boot service with a test seed for each profile, logs in with the test key through the real SSH server, requires a password login to be refused, and removes what it created.
9. **The one manual step.** See below.
10. **Seal.** Checks that the secure token was moved, that automatic login leaves the desktop unlocked, that nothing in the account's home belongs to root and that the SSH rules of the copies are in effect. Then, detached from the SSH session, it gives `vmuser` and the helper random passwords nobody keeps, removes the build key, SSH host keys, keychains, histories and logs, and shuts the guest down. The build deletes its password and key files.
11. **Bundle.** UTM exports the machine. The bundle gets its final name, loses UTM's screenshot and is made read-only in the output folder.
12. **Record.** Writes the manifest.

### The one manual step

macOS grants Screen Sharing its screen and input permissions only to a person at the machine. The desktop profile needs them, so the build pauses once and prints:

```text
ACTION NEEDED in the UTM window of build-macos-27-arm64-r1-<time> (logged in as "UTM guest"):
  1. Open System Settings > General > Sharing and switch Screen Sharing on.
  2. If it asks for a password: click the password field, press Cmd-V, then Return.
```

The build password is on the guest's own clipboard while the build waits, and is cleared afterwards. The build continues by itself when the guest reports the permission, and waits up to 45 minutes. The seal switches Screen Sharing off again; the permission stays, so every desktop copy has it without anyone at its console. The manifest records the step under `manual_actions`. With `--no-screen-sharing` the build never pauses, and each desktop copy needs the same step at its own console.

### Output

| File | Content |
| --- | --- |
| `macos-27-arm64-r1.utm/` | The sealed base, read-only. Never import it into UTM; make copies with `builder/macos/copy`. |
| `macos-27-arm64-r1.manifest.json` | Restore image URL, build, SHA-256 and which checks ran; the inputs document's digest and pinned tools; builder version and commit; host tool versions and the compiler; guest version and seal result; the shim's source, source file digests, installed files with digests, paths and probe results; profiles; manual actions; hardware; bundle files with digests and the tree digest. |
| `logs/` | Build log, prepare and seal output, shim build and verification, probe answers, self-tests. |

The bundle digest (`bundle.tree_sha256`) is the SHA-256 of the sorted `shasum -a 256` lines of its files.

## What a copy contains

Every copy has the same contents; the profile decides only what its account may do.

| Profile | `vmuser` | Extra |
| --- | --- | --- |
| `base` | standard account, no `sudo` | none |
| `developer` | administrator, `sudo` without a password | can install the Command Line Tools or other software itself |
| `desktop` | administrator, `sudo` without a password | Screen Sharing on, for `vmuser` only, reached through SSH |

- **Tools.** `/usr/local/bin/mise` and `/usr/local/bin/uv` at the pinned versions. No compiler, Homebrew, Xcode, application or model.
- **Applications.** `utm-app-select <folder>` installs a folder holding a `mise.toml` (with `install` and `start` tasks) for the account and starts it at login through one LaunchAgent; `utm-app-start` runs it without a desktop session. The base ships no application.
- **Sign-in.** Every profile logs in automatically to an unlocked desktop that never sleeps. The account's password is made by the copy at its first boot (8 hexadecimal characters, in `/var/db/utm-base/credential`, readable by the account only). Installation never needs it: SSH with the copy's key is enough. It is needed only to sign in at the console after a logout or through Screen Sharing.
- **Network.** SSH is the only port reachable from outside the guest. It accepts the copy's one key and no password. The guest firewall (`/usr/local/libexec/utm-base/guard.pf.conf`) also keeps the guest from reaching private and link-local addresses, except name service and address assignment on its own network. Application ports answer on the guest's loopback; reach them through an SSH forward.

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
- Starting needs no compiler, no administrator and no download, in any profile.

#### What the shim needs from the Mac

The shim changes answers; the paravirtual device must also accept the work. On the tested Mac that requires `ForceUnrestrictedDeviceFeatureLevel` in the Mac's `com.apple.gpusw.ParavirtualizedGraphics` domain. The builder reads it and never changes it:

```bash
defaults read com.apple.gpusw.ParavirtualizedGraphics ForceUnrestrictedDeviceFeatureLevel
```

The manifest records the value and both probe answers at build time (`metal_shim.verification`). Without the setting the probe fails and `utm-metal-shim run` refuses with exit 70.

## Copies

```bash
B=~/utm-data/images/macos-27-arm64/r1/macos-27-arm64-r1.utm
builder/macos/copy create "$B" demo base        # or developer, desktop; add --fresh-identity or --key <key.pub>
builder/macos/copy start demo                   # first start: setup, one restart, then SSH
builder/macos/copy ssh demo                     # a shell, or: copy ssh demo <command>
builder/macos/copy credential demo              # the copy's own password
builder/macos/copy screen demo                  # Screen Sharing through an SSH forward (desktop profile)
builder/macos/copy stop demo
builder/macos/copy drop-seed demo               # the seed disk is needed only for the first start
builder/macos/copy remove demo
```

- `create` compares the base with its manifest (this reads the whole disk and takes about two minutes; `--skip-base-check` leaves it out), clones it (an APFS clone, so it is quick and small), makes the clone writable, gives it a new UTM identifier and network address, attaches a read-only seed disk and imports the clone into UTM. The base stays read-only and unchanged, and nothing is set up in it again. `--fresh-identity` also gives the copy a new Apple machine identifier, so its serial number and platform UUID differ from the base's. Without `--key` the copy gets a new SSH key; its state is in `~/utm-data/instances/<name>/`.
- The seed is five lines of data: a format name, an instance ID, the host name, the profile and one Ed25519 public key. At first boot the copy's own service reads them as data, refuses a malformed seed or more than one seed disk, sets the host name, SSH host keys, the account password and the profile, and restarts once.
- `start` waits for SSH and then minimizes the copy's UTM window. The window is the VM's display, and the display is its GPU: do not close it and do not run the copy headless. `--show` leaves it open.
- `stop` shuts a developer or desktop copy down over SSH. A base copy's account cannot shut down, and UTM's stop request reaches macOS as a press of the power button, which an unattended guest ignores. So `stop` flushes a base copy's disks and then forces it off.

## Verify on this Mac

```bash
builder/macos/verify --base ~/utm-data/images/macos-27-arm64/r1/macos-27-arm64-r1.utm
```

1. Checks that the base matches its manifest and has no writable file.
2. For each profile (`--profiles`, by default base, developer, desktop), one copy at a time: creates and starts it, and checks its instance record, host name, profile, administrator state, refused password login, automatic login, writable disk, pinned tools, the shim's digest against the manifest, its `SHA256SUMS` and signature, and the capability probe with and without the shim.
3. Shows both launcher failures on real copies: with a ceiling the library does not accept, the probe fails (exit 70) on every copy, and with the shim folder moved aside the launcher reports it missing (exit 69) on the copies whose account may move it (developer, desktop).
4. Compares each copy with the one before: SSH host key, instance ID and account password must differ, the earlier copy's key must be refused, and no data of the earlier copy may be on its disk.
5. Restarts the copy and checks that its host key, instance, data and probe result are unchanged. Then it removes the copy.
6. Checks that the base still matches its manifest.

Results are in `results.tsv` and `verify.log` in the report folder (`--report`, by default `~/utm-data/work/verify-<name>-<time>`). `verify` runs no application; test a GPU workload on a copy with `utm-metal-shim run`.

## Limits

- **Private image.** The base holds macOS; keep it and its copies on the Mac that built it.
- **Host setting.** The shim is effective only with the Mac's setting described [above](#what-the-shim-needs-from-the-mac). The builder does not change it.
- **Private interfaces.** The shim relies on Metal implementation details that Apple may change in any release. Test each macOS version of the Mac and of the guest before relying on it.
- **Restore catalog.** Apple lists only the current build. Later builds of the same image need `--no-publisher-check` and rely on `--sha256` alone.
- **Compiler.** The shim's bytes depend on the Mac's compiler, so its digest differs between Macs with different Command Line Tools. The manifest records the compiler, the source digests and the result.
- **Base copies stop hard.** See `stop` above.
- **Machine identifier.** Copies made without `--fresh-identity` share the base's serial number and platform UUID. Host name, instance ID, SSH host keys, login key and password are always the copy's own.
- **Console access.** Anyone who can open the copy's UTM window, or who has root in the guest, can use its desktop.

## Tests

`Tests/builder/run` covers the offline part: the common entry point, the build's argument and inputs checks, its refusal of a wrong restore image digest, the first-boot seed and its reader, and the launcher's refusal without the shim. A change to the build or the guest files also needs a real build and `builder/macos/verify` on an Apple Silicon Mac.
