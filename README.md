# utm-cli

Run llama.cpp virtual machines with stock [UTM](https://mac.getutm.app) on an Apple Silicon Mac, and let people you
choose start, use and stop one VM from another computer.

`utm-cli` is an independent tool for UTM. It is not part of UTM and not endorsed by its authors. It drives an
unmodified UTM through UTM's own [scripting interface](https://docs.getutm.app/scripting/scripting/) and bundles
nothing of UTM or QEMU.

Images come from recipes in the companion catalog [utm-recipes](https://github.com/romancone/utm-recipes): llama.cpp
with Vulkan on Ubuntu 26.04 arm64 and with Metal on macOS 27 arm64. Neither project publishes a VM image, an
operating-system installer or a model; you build images on your own Mac.

**Status.** Version 0.1.0, built from source. Checked on one Apple Silicon Mac (Apple M4, 16 GB, macOS 27, stock
UTM 5.0.9) with a second Mac on another network as the remote client. See [Known limitations](#known-limitations).

| You are | Read |
| --- | --- |
| The owner of the Mac | this page, then [docs/owner-guide.md](docs/owner-guide.md) |
| Someone who was given access | [docs/client-guide.md](docs/client-guide.md) |
| Reviewing what it protects | [docs/security.md](docs/security.md) and the [diagram](docs/architecture.svg) |

![Owner, client, control path, guest SSH, desktop and API](docs/architecture.svg)

## What it does

- **Images from recipes.** Builds a VM image from a recipe source tree (the separate `utm-recipes` catalog), or
  registers one you built, and checks its SHA-256 identity against the build record every time it is used.
- **Disposable instances.** An instance is a copy of an image with its own identity, SSH key and access seed. The
  image is only read. Removing an instance needs its identifier, and nothing else can be removed.
- **Memory rule.** The Mac keeps at least 10 GiB for itself; an instance that would not fit is not started.
- **GPU check and benchmark.** One real completion with the GPU device and layer offload read from the server; a CPU
  fallback is a failure. A reproducible benchmark with human and JSON output.
- **Remote control without a service in the middle.** One forwarded TCP port to a restricted SSH endpoint that the
  owner's account runs. A remote person can ask for status, start, stop and restart of one VM, and reach that VM's
  own SSH server through one fixed stream. No account elsewhere, no relay, no VPN, no web service.
- **Grants.** Each public key is bound to one VM, to explicit rights and to an expiry. Revoking a grant cuts its open
  shells, tunnels and desktop connections at once, from outside the guest.
- **Guest desktop and API through SSH tunnels.** Xfce over RDP on Ubuntu, Screen Sharing on macOS, llama.cpp's HTTP
  API. Each is reachable only on the guest's loopback, through the client's own authenticated SSH session.

## Requirements

- An Apple Silicon Mac with UTM installed from the UTM site or the App Store. No modified UTM build.
- The Swift toolchain of the Xcode Command Line Tools (`xcode-select --install`) to build.
- The [utm-recipes](https://github.com/romancone/utm-recipes) source tree to build images, and for a build 60 GB
  (Ubuntu) or 90 GB (macOS) of free disk space. The Ubuntu build also needs `qemu-img` (for example Homebrew's
  `qemu`).
- A model file of your own in GGUF format.
- A remote client needs only OpenSSH, and a desktop viewer if the desktop is used.

## Install

```sh
git clone https://github.com/romancone/utm-cli.git
cd utm-cli
make build
make test
sudo make install
```

`make build` writes `.build/release/utm-cli`. `make test` runs the offline tests and the control-endpoint test; no VM
is needed. `make install` installs one file, `/usr/local/bin/utm-cli`. The executable is called `utm-cli` everywhere:
nothing named `utm` is installed and `utmctl` is not replaced.

Every command block on this page can be pasted into zsh as it is. Values you choose are set as shell variables at
the top of a block.

## Quick start

Build the recommended Ubuntu image, run one instance of it and check that the model runs on the GPU. Set `MODEL` to
a GGUF model file of your own.

```sh
git clone https://github.com/romancone/utm-recipes.git "$HOME/src/utm-recipes"
export UTM_RECIPES="$HOME/src/utm-recipes"
MODEL="$HOME/Downloads/model.gguf"
utm-cli doctor
utm-cli recipe list
utm-cli image build llama.cpp --guest ubuntu-26.04
utm-cli instance create demo --image llama.cpp-ubuntu-26.04-v1.1.1-r4
utm-cli instance start demo
utm-cli model add demo "$MODEL"
utm-cli verify demo
utm-cli bench demo --cold --json > bench.json
utm-cli instance stop demo
```

| Command | What it does |
| --- | --- |
| `utm-cli doctor` | says what this Mac has and lacks |
| `utm-cli recipe list` | lists the catalog with each version's status |
| `utm-cli image build` | builds the recommended version (`v1.1.1-r4` for Ubuntu 26.04) and registers the sealed image |
| `utm-cli instance create`, `start` | makes a writable copy of the image, starts it and waits until the guest says it is ready |
| `utm-cli model add` | copies your model into the guest and checks its digest there; no model is shipped |
| `utm-cli verify` | one real completion: the answer, the GPU device and the layers on the GPU |
| `utm-cli bench` | reproducible benchmark; `--cold` also measures start-up |

macOS asks once whether your terminal may control UTM (System Settings, Privacy & Security, Automation). Allow it.

Building is local: `image build` runs the recipe's own `build.sh`, which creates a VM in UTM, installs the guest and
exports a sealed package with a build record. The Ubuntu build takes about ten minutes unattended. The macOS build
(`--guest macos-27`, image `llama.cpp-macos-27-v1.1.1-r5`) installs macOS from Apple through UTM in about half an
hour and asks a person for one step in the build VM's window. An image you built elsewhere is added with
`utm-cli image register` followed by the path of the `.utm` package. The image is only ever read; every instance is
a copy.

> **macOS guests.** Personal, non-commercial use, built locally on a Mac you own or control that already runs
> macOS. Apple's licence allows two additional macOS copies or instances per Mac, so `utm-cli` keeps to one image
> and one instance. No macOS image is included or distributed.
> [Apple's software licence for macOS](https://www.apple.com/legal/sla/docs/macOSGoldenGate.pdf) applies; this tool
> does not make lending a macOS guest to other people permitted.

## Remote access in short

Three places are involved: a terminal on the owner's Mac that runs the access service, a second terminal there for
administration, and the other person's computer. The full walk-throughs are [docs/owner-guide.md](docs/owner-guide.md)
and [docs/client-guide.md](docs/client-guide.md).

### 1. Owner's Mac, first terminal: the access service

Set `ENDPOINT` to the address and port clients will dial. `init` is needed once; `serve` runs in the foreground
until you press Ctrl-C, so leave this terminal open.

```sh
ENDPOINT="vm.example.org:7777"
utm-cli access init --port 7777 --endpoint "$ENDPOINT"
utm-cli access serve
```

Forward that one TCP port on your router to this Mac yourself. Nothing else is exposed: not the Mac's own SSH, not
its screen, not the guest's desktop or API.

### 2. Owner's Mac, second terminal: grant access

`KEY` is the public key file the other person sent you. The last command writes a small folder for them: OpenSSH
settings and two public host keys, no secret.

```sh
KEY="$HOME/Downloads/alex.pub"
PROFILE="$HOME/Desktop/demo-for-alex"
utm-cli instance start demo
utm-cli access grant demo --key "$KEY" --label Alex --expires 2h --guest shell,desktop,api
GRANT="$(utm-cli access list | awk -F '\t' '$2 == "active" && $4 == "Alex" { print $1 }')"
utm-cli access profile "$GRANT" --output "$PROFILE"
```

Send them the folder, and read the two fingerprints that `profile` printed to them over another channel.

### 3. The other computer: use the VM

Only OpenSSH is needed. Run these inside the profile folder. The last command is a tunnel: it keeps running, and the
llama.cpp API answers on `http://127.0.0.1:18080` while it does.

```sh
cd "$HOME/Downloads/demo-for-alex"
ssh -F ssh_config demo-control status
ssh -F ssh_config demo-control start
ssh -F ssh_config demo hostname
ssh -F ssh_config -N -L 127.0.0.1:18080:127.0.0.1:8080 demo
```

`demo-control` accepts only `status`, `start`, `restart` and `stop`. `ssh -F ssh_config demo` without a command
opens a shell in the guest.

### 4. Owner's Mac, second terminal: clean up

When the other person is done, end the grant. Open shells, tunnels and desktop connections are cut within about a
second, and the key is removed on the Mac and in the guest.

```sh
utm-cli access revoke "$GRANT"
utm-cli access list
utm-cli instance stop demo
```

Then stop the service with Ctrl-C in the first terminal, and remove the port forward on your router.

## Security assumptions

The details are in [docs/security.md](docs/security.md). In short:

- **The owner of the Mac is trusted completely.** They can open the VM's window, attach disks and read everything
  in the guest. Remote control changes none of that.
- **A granted key gets four words and one stream.** It can ask for `status`, `start`, `stop` and `restart` of its
  one VM, and open one fixed stream to that VM's SSH server, where the guest checks the key again. It gets no shell
  on the Mac, no file transfer and no other forward.
- **A guest shell is a guest administrator.** Give `shell` only to someone you would let administer the VM.
  Grants on the same VM share the guest user; they are separate for control and revocation, not isolated from each
  other inside the guest.
- **Revocation and expiry are enforced outside the guest,** in the owner's control service and by OpenSSH itself.
- **The first contact with a guest pins its host key** on the Mac's own loopback or private network. A client
  should confirm both fingerprints with the owner over another channel.

## Known limitations

- Checked on one Mac model, one macOS version and one UTM version, with two guests.
- Only one macOS instance can exist at a time: `instance create` refuses a second one (Apple's copy limit).
- The Mac must be on, awake and logged in; with the macOS firewall in stealth mode a stopped control service looks
  like a timeout to a client, not a refusal.
- The guest firewall is inside the guest, so guest root can change it. For a boundary that does not depend on the
  guest use an Ubuntu instance with `--network isolated`, or a firewall on the Mac.
- A macOS guest's seed disk has no hardware designation; a macOS instance keeps its image's hardware UUID and
  serial number.
- Not tested yet: the login-session service (`access service install`), a Tailscale route, access from one guest to
  another, and the CI workflow of this repository before its first run.
- Seen once with a macOS guest over Screen Sharing: a character typed in the guest's Terminal appeared only with the
  next key press or click. Not investigated.
- No binary release. Build from source.

## Clean up

`utm-cli` changes nothing outside its own files, so cleaning up is removing them: see [Uninstall](#uninstall). After
sharing, also remove the port forward on your router, and ask clients to delete their profile folders.

## Uninstall

Remove every instance first (repeat the first four lines for each name in `utm-cli instance list`), then the
login-session service if you installed it, then the binary, and the state folder last.

```sh
NAME=demo
ID="$(utm-cli instance list | awk -F '\t' -v n="$NAME" '$1 == n { print $4 }')"
utm-cli instance stop "$NAME"
utm-cli instance remove "$NAME" --confirm "$ID"
utm-cli access service uninstall
sudo make uninstall
rm -rf "$HOME/.utm-cli"
```

Images you built stay where you put them (by default `~/utm-images`); delete them yourself when you no longer want
them. `utm-cli` never touched Remote Login, the firewall or your router, so there is nothing to restore there.

## Licence

Apache-2.0, see [LICENSE](LICENSE) and [NOTICE](NOTICE). UTM, QEMU, OpenSSH, guest operating systems and models
keep their own licences. A macOS guest is for your own use on the Mac that built it, within Apple's software
licence; this tool does not make lending it to other people permitted.
