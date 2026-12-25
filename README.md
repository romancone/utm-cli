# utm-cli

Build, run and remotely access AI virtual machines on your Mac.

**Interface preview.** This repository describes the planned Swift CLI. There is no installable release yet. The commands below illustrate the intended workflow. Desktop access in the diagram is a draft.

## 1. Project and licensing

The owner installs [UTM](https://mac.getutm.app/) separately. The CLI uses [UTM’s AppleScript interface](https://docs.getutm.app/scripting/scripting/) through Apple Events. This independent project is unaffiliated with UTM and leaves its bundled `utmctl` in place.

Original code is covered by [Apache-2.0](LICENSE). The companion [utm-recipes](https://github.com/romancone/utm-recipes) catalog provides the framework for versioned local builds. Supply your own installers and models. This project distributes no VM images, UTM or QEMU binaries. [UTM and its dependencies](https://github.com/utmapp/UTM/blob/3d4b8d8cb1ce93a8b1a9610695c12487685f0c15/README.md#license) have their own terms, including GPL and LGPL components. Preserve applicable notices and identify any modified upstream files. The license grants no general trademark rights.

Check both host and guest terms. Under the [macOS 27 agreement](https://www.apple.com/legal/sla/docs/macOSGoldenGate.pdf), §2B(iii) permits up to two additional macOS copies or instances on a qualifying Mac already running macOS for specified purposes. Sections 2I, 2J and 3 address remote access, other restrictions and leasing. For a separate graphical session, §2I(iii) specifies one Apple-branded device using Screen Sharing. Check the applicable terms before sharing any VM.

## 2. How it works

![Proposed architecture for remote VM control and guest access](utm-cli.svg)

| Location | Required | Optional |
| --- | --- | --- |
| Owner's Apple Silicon Mac | Stock UTM, utm-cli, an active authorized host session and restricted SSH control | Existing private network |
| Remote computer | OpenSSH, a locally generated key and verified connection details | utm-cli shortcuts, RDP viewer for Ubuntu or Screen Sharing on a second Mac |
| Guest | Guest SSH, a distinct host key and the chosen workload | Desktop service, enabled inside this VM only |

Use a trusted owner and disposable data. The owner can open the VM. Administrators sharing a guest can see each other's files. This guide uses Ubuntu for sharing with a friend. The proposed macOS use case is personal access by the same owner from another Mac. Confirm applicable permissions before starting.

## 3. Share an Ubuntu VM with a friend

### Remote computer · create a key

Use a fresh filename. Keep the private key and its passphrase on this computer. Send only the public key to the owner.

```sh
ssh-keygen -t ed25519 -f ~/.ssh/lab_friend
cat ~/.ssh/lab_friend.pub
```

### Owner's Mac · prepare once

Install stock UTM and the CLI. Keep the Mac online and awake. Authorize the CLI to control UTM in the current login session. Start with a verified local recipe. Prepare the guest and supply a model separately. Verify the guest key from its console. The example uses a proposed CLI contract.

```sh
utm-cli doctor
utm-cli recipes list
utm-cli create llama.cpp --os ubuntu-26.04 --name lab
utm-cli start lab
utm-cli share lab --key ./lab_friend.pub --expires 24h --allow status,start,stop,restart,ssh,api
utm-cli access list lab
utm-cli stop lab
```

Forward one external TCP port, for example 28142, to the restricted SSH endpoint reported by the CLI. Never forward the Mac's normal login, screen sharing, RDP, VNC or model service. If inbound connections are unavailable, both people can evaluate their own existing Tailscale network. Record that route separately.

Give the user the address, port, restricted login name, grant ID, expiry, guest username and both public host keys. Confirm fingerprints over a separate trusted channel.

### Remote computer · start and connect

Example for a Unix OpenSSH client. The endpoint and names below are placeholders. The profile uses a local OpenSSH command to request a fixed stream to this VM. Review and enter it yourself. Never execute commands supplied in an untrusted profile. The restricted endpoint binds the key to one VM. It only accepts the documented verbs and cannot forward to arbitrary destinations.

Save the confirmed public host keys in `~/.ssh/known_hosts` under the aliases `lab-control` and `lab-guest`. Add these entries to `~/.ssh/config`.

```sshconfig
Host lab-control lab-guest
    IdentityFile ~/.ssh/lab_friend
    IdentitiesOnly yes
    StrictHostKeyChecking yes
    ForwardAgent no

Host lab-control
    HostName owner.example.org
    Port 28142
    User vm-access
    HostKeyAlias lab-control

Host lab-guest
    HostName lab-guest
    User llama
    HostKeyAlias lab-guest
    ProxyCommand ssh -T lab-control connect
```

The owner endpoint stays available when the guest is off. Start the assigned guest, wait for SSH readiness, then open a shell.

```sh
ssh -T lab-control start
ssh -T lab-control status
ssh lab-guest
```

Only the last command opens a shell, inside the VM. No downloaded client scripts are required. If a fingerprint changes, stop and confirm it with the owner. Optional CLI wrappers can expose the same actions as `utm-cli remote start lab` and `utm-cli remote status lab`.

### Use the model and stop

Forward the model service separately. Open `http://127.0.0.1:18080` on this computer. If SSH works but inference fails, check model availability and guest service health.

```sh
ssh -N -o ExitOnForwardFailure=yes -L 127.0.0.1:18080:127.0.0.1:8080 lab-guest
```

Close the shell and tunnels, then stop the VM with `ssh -T lab-control stop`. Stopping affects every connected user.

### Owner's Mac · withdraw access

```sh
utm-cli access sessions lab
utm-cli access revoke lab GRANT_ID
```

Verify that managed sessions close and that the revoked key cannot reconnect or restart the VM. Check a second valid grant independently. Remove temporary router rules when sharing ends. Revocation cannot recover copied data or undo changes made inside the guest.

## 4. Build an Ubuntu image

The image builder works today, without the planned CLI. On an Apple Silicon Mac with stock UTM, `builder/ubuntu/build` turns an official Ubuntu 26.04 ARM64 cloud image and a build-only cloud-init document into a sealed VM and a `ubuntu-26.04-arm64-<revision>-utm.zip` archive that UTM imports. `builder/ubuntu/verify` tests the archive with fresh copies, new first-boot data, Docker Compose and hardware Vulkan. See [docs/ubuntu-image-builder.md](docs/ubuntu-image-builder.md).

## 5. Build a macOS base

`utm-cli` is a Swift program (`swift build -c release`, `swift test`). On a Mac with macOS 27, `utm-cli build macos` restores Apple's official macOS 27 image locally into one sealed base with a native desktop, SSH, first-boot setup, `mise`, `uv`, a guest firewall and a preinstalled Metal capability shim for GPU workloads. The restore image is named on the command line; one file, `builder/macos/build.toml`, pins what the builder adds (`mise`, `uv`, the shim). `utm-cli copy` makes independent copies of it without repeating the restore, each a different Mac with its own identifiers and keys, and `utm-cli verify macos` tests them. A macOS base and its restore image stay on the Mac that built them. See [docs/macos-image-builder.md](docs/macos-image-builder.md).
