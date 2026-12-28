# utm-cli

Build, run and remotely access AI virtual machines on your Mac.

**What works today.** The local commands: build or download a base, create Ubuntu and macOS VMs from it, start, stop, restart, inspect, benchmark and remove them ([section 6](#6-run-vms-locally)); the same logic as a Swift library ([section 7](#7-use-the-library)); and remote access for one person per VM through `utm-cli access` ([section 3](#3-share-a-vm-with-one-person)).

## 1. Project and licensing

The owner installs [UTM](https://mac.getutm.app/) separately. The CLI uses [UTM’s AppleScript interface](https://docs.getutm.app/scripting/scripting/) through Apple Events. This independent project is unaffiliated with UTM and leaves its bundled `utmctl` in place.

Original code is covered by [Apache-2.0](LICENSE). The program links one library, [TOMLDecoder](https://github.com/dduan/TOMLDecoder) under the MIT license; a release archive carries both notices ([how an archive is made](docs/release.md)). The companion [utm-recipes](https://github.com/romancone/utm-recipes) catalog provides the framework for versioned local builds. Supply your own installers and models. This project distributes no VM images, UTM or QEMU binaries. [UTM and its dependencies](https://github.com/utmapp/UTM/blob/3d4b8d8cb1ce93a8b1a9610695c12487685f0c15/README.md#license) have their own terms, including GPL and LGPL components. Preserve applicable notices and identify any modified upstream files. The license grants no general trademark rights.

Check both host and guest terms. Under the [macOS 27 agreement](https://www.apple.com/legal/sla/docs/macOSGoldenGate.pdf), §2B(iii) permits up to two additional macOS copies or instances on a qualifying Mac already running macOS for specified purposes. Sections 2I, 2J and 3 address remote access, other restrictions and leasing. For a separate graphical session, §2I(iii) specifies one Apple-branded device using Screen Sharing. Check the applicable terms before sharing any VM.

## 2. How it works

![Remote VM control and guest access](utm-cli.svg)

| Location | Required | Optional |
| --- | --- | --- |
| Owner's Apple Silicon Mac | Stock UTM, utm-cli, the owner logged in, `utm-cli access` running in that session | A router port forward, or an existing private network |
| Remote computer | OpenSSH, a key made there, the profile folder from the owner | An RDP client for Ubuntu or Screen Sharing on a Mac |
| Guest | Its own SSH server and host key | A desktop service and an application, on the guest's loopback |

One SSH public key is one remote user. A key has one VM and a VM has one key at a time. That user can ask for `status`, `start`, `stop` and `restart` of the VM and is its administrator inside; the Mac itself gives them no shell, no file transfer and no other forward. The owner of the Mac is trusted: the owner can open the VM in UTM at any time, and nothing here hides a guest from its owner. Use disposable data.

## 3. Share a VM with one person

The steps are the same for an Ubuntu and a macOS guest. [docs/remote-access.md](docs/remote-access.md) has the whole procedure, the routes and the limits.

**Remote computer.** Make a key and send the public half to the owner. The private key stays there.

```sh
ssh-keygen -t ed25519 -f ~/.ssh/lab_key
cat ~/.ssh/lab_key.pub
```

**Owner's Mac, once.** Choose the address the user will dial: this Mac's LAN address, or your router's public address with one TCP port forwarded to this Mac. Never forward the Mac's own Remote Login, Screen Sharing or a guest port.

```sh
utm-cli access init --endpoint owner.example.org:7777
utm-cli access enable        # a LaunchAgent in your login session; utm-cli access serve runs it in a terminal instead
utm-cli access diagnose
```

**Owner's Mac, per person.** The VM exists and has been started once (section 6), so its host key is known.

```sh
utm-cli access grant lab --key ./lab_key.pub --label Alex --expires 24h
utm-cli access profile lab --output ./lab-for-alex
utm-cli access list
```

Send the folder: three text files with OpenSSH settings and two public host keys, no secret and nothing that runs. Read the two fingerprints `profile` printed to the user over another channel.

**Remote computer.** Put the key's path in `IdentityFile` of `ssh_config`, compare `ssh-keygen -lf known_hosts` with what the owner read out, then, inside the folder:

```sh
ssh -F ssh_config lab-control status     # works while the VM is off
ssh -F ssh_config lab-control start
ssh -F ssh_config lab                    # a shell in the guest, as its administrator
ssh -F ssh_config -N -L 127.0.0.1:18080:127.0.0.1:8080 lab     # a tunnel to a port of the guest's loopback
ssh -F ssh_config lab-control stop
```

The desktop goes through the same kind of tunnel, to port 3389 (RDP, Ubuntu) or 5900 (Screen Sharing, macOS), once the user has switched it on inside the guest.

**Owner's Mac, to end it.**

```sh
utm-cli access revoke lab
```

Open connections close within a second and new ones are refused; the VM keeps the power state it had, and other people's VMs are not touched. An expiry does the same by itself. Revocation cannot recover copied data or undo changes made inside the guest.

## 4. Build an Ubuntu image

The image builder works today, without the planned CLI. On an Apple Silicon Mac with stock UTM, `builder/ubuntu/build` turns an official Ubuntu 26.04 ARM64 cloud image and a build-only cloud-init document into a sealed VM and a `ubuntu-26.04-arm64-<revision>-utm.zip` archive that UTM imports. `builder/ubuntu/verify` tests the archive with fresh copies, new first-boot data, Docker Compose and hardware Vulkan. See [docs/ubuntu-image-builder.md](docs/ubuntu-image-builder.md).

## 5. Build a macOS base

`utm-cli` is a Swift program (`swift build -c release`, `swift test`). On a Mac with macOS 27, `utm-cli build macos` restores Apple's official macOS 27 image locally into one sealed base with a native desktop, SSH, first-boot setup, `mise`, `uv`, a guest firewall and a preinstalled Metal capability shim for GPU workloads. The restore image is named on the command line; one file, `builder/macos/build.toml`, pins what the builder adds (`mise`, `uv`, the shim). `utm-cli copy` makes independent copies of it without repeating the restore, each a different Mac with its own identifiers and keys, and `utm-cli verify macos` tests them. A macOS base and its restore image stay on the Mac that built them. See [docs/macos-image-builder.md](docs/macos-image-builder.md).

## Install

Download the archive of a [release](https://github.com/romancone/utm-cli/releases), compare its SHA-256 with the one on the release page, unpack it and put the program on your `PATH`. It needs an Apple Silicon Mac and stock [UTM](https://mac.getutm.app/) 5.0.9 or later.

```sh
V=0.4.0
curl -fLO "https://github.com/romancone/utm-cli/releases/download/v$V/utm-cli-$V-macos-arm64.tar.gz"
shasum -a 256 "utm-cli-$V-macos-arm64.tar.gz"
tar -xzf "utm-cli-$V-macos-arm64.tar.gz"
mkdir -p ~/bin && cp "utm-cli-$V-macos-arm64/utm-cli" ~/bin/ && export PATH="$HOME/bin:$PATH"
utm-cli version
```

The commands that the [recipe catalog](https://romancone.github.io/utm-recipes/) writes need version 0.4.0 or later. Or build it from this repository with `swift build -c release`.

## 6. Run VMs locally

```sh
swift build -c release
.build/release/utm-cli catalog list
.build/release/utm-cli create lab --base ubuntu-26.04-arm64-r1
.build/release/utm-cli start lab
.build/release/utm-cli status lab
.build/release/utm-cli ssh lab
```

`create` takes an exact base and, if you want one, an exact application from the [utm-recipes](https://github.com/romancone/utm-recipes) catalog, or local folders with no catalog at all. The published Ubuntu base is downloaded once and verified before it is unpacked; a macOS base is the one you built on this Mac. Every VM is a copy with its own identity, SSH key and disk, and its owner is an administrator in it. `stop` asks the guest to shut down and cuts the power only with `--force`. `status` reports power, connectivity, SSH, storage, service, acceleration and benchmark separately. `bench` measures a request you declare and records the GPU's load. No command knows a particular application or model. See [the walkthrough](docs/walkthrough.md).

## 7. Use the library

`UTMCore` is a SwiftPM library product: artifact verification, plans, identities, the instance lifecycle through an adapter you supply, readiness checks and the benchmark, without the CLI or stock UTM. Its inputs and results are plain files and values with [examples outside Swift](Tests/fixtures). [Tests/UTMCoreConsumer](Tests/UTMCoreConsumer) is an external package that uses it with its own adapter. See [the library guide](docs/library.md).
