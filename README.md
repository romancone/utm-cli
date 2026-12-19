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
git clone https://github.com/romancone/utm-cli.git && cd utm-cli
make build                      # .build/release/utm-cli
make test                       # offline tests and the control-endpoint test (no VM needed)
sudo make install               # one file: /usr/local/bin/utm-cli
```

The executable is called `utm-cli` everywhere. Nothing named `utm` is installed and `utmctl` is not replaced.

## First run

```sh
git clone https://github.com/romancone/utm-recipes.git ~/src/utm-recipes
utm-cli doctor                                           # what this Mac has and lacks
export UTM_RECIPES=~/src/utm-recipes                     # the recipe source tree
utm-cli recipe list
utm-cli image build llama.cpp --guest ubuntu-26.04       # builds and registers the recommended version
utm-cli instance create demo --image llama.cpp-ubuntu-26.04-<version>
utm-cli instance start demo                              # waits until the guest says it is ready
utm-cli model add demo ~/Downloads/your-model.gguf       # models are yours; none is shipped
utm-cli verify demo                                      # answer, GPU device, layers offloaded
utm-cli bench demo --cold --json > bench.json
utm-cli instance stop demo
```

macOS asks once whether your terminal may control UTM (System Settings, Privacy & Security, Automation). Allow it.

Building is local: `image build` runs the recipe's own `build.sh`, which creates a VM in UTM, installs the guest and
exports a sealed package with a build record. The Ubuntu build takes about ten minutes unattended. The macOS build
installs macOS from Apple through UTM (about half an hour) and asks a person for one step in the build VM's window.
An image you built elsewhere is added with `utm-cli image register <package.utm>`. The image is only ever read;
every instance is a copy.

> **macOS guests.** Personal, non-commercial use, built locally on a Mac you own or control that already runs
> macOS. Apple's licence allows two additional macOS copies or instances per Mac, so `utm-cli` keeps to one image
> and one instance. No macOS image is included or distributed.
> [Apple's software licence for macOS](https://www.apple.com/legal/sla/docs/macOSGoldenGate.pdf) applies; this tool
> does not make lending a macOS guest to other people permitted.

## Remote access in short

On the Mac that has the VM (the full walk-through is [docs/owner-guide.md](docs/owner-guide.md)):

```sh
utm-cli access init --port 7777 --endpoint vm.example.org:7777   # a separate SSH server, run without root
utm-cli access serve                                             # or: utm-cli access service install
utm-cli access grant demo --key their-key.pub --label "Alex" --expires 2h --guest shell,desktop,api
utm-cli access profile <grant> --output ~/Desktop/demo-for-alex  # three small text files, no secret
utm-cli access revoke <grant>                                    # cuts open sessions within about a second
```

You forward that one TCP port on your router yourself. Nothing else is exposed: not the Mac's own SSH, not its
screen, not the guest's desktop or API.

On the other computer, with nothing but OpenSSH (the full walk-through is
[docs/client-guide.md](docs/client-guide.md)):

```sh
ssh -F ssh_config demo-control start                               # status, start, restart, stop
ssh -F ssh_config demo                                             # shell in the guest
ssh -F ssh_config -N -L 127.0.0.1:18080:127.0.0.1:8080 demo        # llama.cpp API on http://127.0.0.1:18080
```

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

```sh
utm-cli access service uninstall      # only if you installed the login-session service
utm-cli instance list                 # remove each instance: utm-cli instance remove <name> --confirm <identifier>
sudo make uninstall                   # removes /usr/local/bin/utm-cli
rm -rf ~/.utm-cli                     # keys, grants and records; do this last
```

Images you built stay where you put them (by default `~/utm-images`); delete them yourself when you no longer want
them. `utm-cli` never touched Remote Login, the firewall or your router, so there is nothing to restore there.

## Licence

Apache-2.0, see [LICENSE](LICENSE) and [NOTICE](NOTICE). UTM, QEMU, OpenSSH, guest operating systems and models
keep their own licences. A macOS guest is for your own use on the Mac that built it, within Apple's software
licence; this tool does not make lending it to other people permitted.
