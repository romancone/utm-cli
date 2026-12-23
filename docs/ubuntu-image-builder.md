# Ubuntu image builder

`builder/ubuntu/build` turns an official Ubuntu 26.04 ARM64 cloud image and one build-only cloud-init document into a sealed, powered-off virtual machine for stock [UTM](https://mac.getutm.app/) on Apple Silicon, packed as a ZIP archive that UTM can import. `builder/ubuntu/verify` tests that archive on the same Mac the way an operator uses it.

The builder drives stock UTM directly through its [AppleScript interface](https://docs.getutm.app/scripting/scripting/). It uses no Packer, no other hypervisor and no remote service. It holds no catalog: the source image, the cloud-init document and the revision are inputs on the command line.

## Requirements

| Item | Notes |
| --- | --- |
| Apple Silicon Mac | The build machine uses the hypervisor and the virtual GPU (`virtio-gpu-gl-pci`). |
| Stock UTM 5.0.9 or later in `/Applications` | The first run asks to allow the terminal to control UTM (Apple Events). Allow it. |
| `qemu-img` | Resizes and compacts the disk, for example `brew install qemu`. UTM's own copy is a library, not a program. Only the build needs it. |
| macOS tools | `bash`, `osascript`, `hdiutil`, `ssh`, `shasum`, `plutil`, `jq`, `zip`, `unzip`, `zipinfo`, `curl`, `git`. All ship with macOS. |
| Memory | The image and every test copy use 6 GiB by default. Run one machine at a time. |
| Disk | About 1 GB for the source image, 2 GB per build and 3 GB per test copy. |

## Build

```bash
git clone https://github.com/romancone/utm-cli.git
cd utm-cli
builder/ubuntu/build \
  --source-url https://cloud-images.ubuntu.com/releases/resolute/release-20261212/ubuntu-26.04-server-cloudimg-arm64.img \
  --serial 20261212 \
  --sha256 7fd0f52ad740e2ab1b174b3019eded655ed9334a5815098eb0e8c0056b9ee950 \
  --cloud-init path/to/cloud-init.yaml \
  --revision r1 \
  --output ~/utm-data/images/ubuntu-26.04-arm64/r1
```

The URL, serial and SHA-256 are Canonical's published values for the 20261212 release; take newer ones from [cloud-images.ubuntu.com/releases/resolute/](https://cloud-images.ubuntu.com/releases/resolute/) and its `SHA256SUMS`. `builder/ubuntu/build --help` lists every option; `builder/build ubuntu` runs the same command with the same options, next to `builder/build macos` ([macOS](macos-image-builder.md)). Downloads are cached in `~/utm-data/cache` and the workspace is in `~/utm-data/work`; set `UTM_DATA` or pass `--cache` and `--work` to use other folders.

### What it does

1. **Source.** Downloads the image once, then requires its SHA-256 to equal `--sha256` and the publisher's `SHA256SUMS` in the same folder to list the same value. Nothing boots before both match. `--check-source` stops here.
2. **Disk.** Copies the image and enlarges it to `--disk-gib` (24 by default). cloud-init grows the root filesystem.
3. **Build seed.** A NoCloud seed disk (`cidata`) holds the cloud-init document unchanged as the first part of a [MIME multi-part](https://docs.cloud-init.io/en/latest/explanation/format.html#mime-multi-part-archive) user-data, and a second part that adds a temporary `builder` account with a throwaway SSH key and the `qemu-guest-agent` package. That part only appends to lists, so it never replaces anything the document sets. The guest agent stays in the image.
4. **Build machine.** UTM creates a QEMU machine with hypervisor, UEFI, 4 cores, 6 GiB, `virtio-gpu-gl-pci` and UTM's emulated network, with SSH forwarded to a loopback port only.
5. **Provisioning.** Waits until cloud-init is done without errors and the resulting configuration validates (`cloud-init schema --system`).
6. **Gates.** The booted image must report `--serial`. Docker Engine, Docker Compose, the OpenSSH server, a GPU render node and a Vulkan device on the virtual GPU (Venus) must be present, and no container image.
7. **Seal.** After the SSH session ends, the builder runs `guest/seal.sh` as root through the QEMU guest agent (UTM's `execute` command). It removes the build account and key, SSH host keys, the machine ID, cloud-init's instance, seed and logs, Docker's state, package lists, logs and histories. Before it deletes the journal it makes journald write to `/run` only (`journalctl --relinquish-var`), so nothing of the build's last minutes or its shutdown reaches the image. Every step is critical: the first failure stops the seal. Then it runs the checks that look wider than the removal did and prints one `sealed <item>` line per check: `build-account`, `build-sudo`, `build-key` (the build public key appears nowhere under `/etc`, `/home`, `/root`, `/var`, `/opt`, `/srv`, `/tmp` or `/usr/local`), `authorized-keys` (no such file anywhere), `build-seed`, `cloud-init-enabled` and `journal`. The builder exports nothing unless the seal exits 0 and every line is present; otherwise it deletes the build machine and stops. Only then does it shut the machine down through UTM. cloud-init stays enabled. The seal output is kept in `logs/seal.txt`.
8. **Bundle.** UTM drops the seed drive and the port forward and exports the machine. The disk is compacted. Only `config.plist`, `Data/<disk>.qcow2` and `Data/efi_vars.fd` may remain. The bundle is made read-only in the output folder.
9. **Archive.** `<os>-<release>-<arch>-<revision>-utm.zip`, for r1 `ubuntu-26.04-arm64-r1-utm.zip`: the explicit directory entry `ubuntu-26.04-arm64-r1.utm/` first, then `config.plist`, `Data/` and its files. `builder/shared/pack-archive` stores the entries uncompressed (the disk is compressed already), with owner-writable modes and the source serial's date at 00:00 UTC as their time, without extra fields, so the same bundle gives the same archive bytes in any host time zone. `check-archive` must accept it.
10. **Record.** Writes the manifest and `SHA256SUMS`.

### Output

| File | Content |
| --- | --- |
| `ubuntu-26.04-arm64-r1.utm/` | The sealed bundle, read-only. |
| `ubuntu-26.04-arm64-r1-utm.zip` | The archive to distribute or import. |
| `ubuntu-26.04-arm64-r1.manifest.json` | Source URL, serial, SHA-256 and checksum check; cloud-init document digest; builder version and commit; source repository commit, if any; tool versions; hardware; bundle files with digests, byte count and tree digest; archive entries, byte count and SHA-256; UTM configuration; guest versions and every installed package. It holds no host path. |
| `SHA256SUMS` | Digests of the archive and the manifest. |
| `logs/` | Build log, seal result, archive check, ZIP listing, cloud-init status and schema check, UTM configuration. |

The bundle digest (`bundle.tree_sha256`) is the SHA-256 of the sorted `shasum -a 256` lines of its files, so an extracted copy can be compared with the built one.

### The build-only cloud-init document

It is a `#cloud-config` document applied once, to the build machine. It installs what every copy shares, for example:

```yaml
#cloud-config
package_update: true
packages:
  - docker.io
  - docker-compose-v2
  - mesa-vulkan-drivers
  - libvulkan1
  - vulkan-tools
  - openssh-server
write_files:
  - path: /etc/cloud/cloud.cfg.d/90-datasource.cfg
    content: |
      datasource_list: [NoCloud, None]
```

Keep users, keys, passwords, host names and application settings out of it. They belong to each copy's first-boot data. If the document comes from a Git checkout, the build records that commit and refuses uncommitted changes to the document; `--source-commit` records one explicitly.

## Check an archive

```bash
builder/shared/check-archive ubuntu-26.04-arm64-r1-utm.zip --sha256 <expected sha256>
```

It reads only the ZIP directory and `config.plist`, before anything is extracted. Stock UTM's download import ([`UTMDownloadVMTask`](https://github.com/utmapp/UTM/blob/main/Platform/UTMDownloadVMTask.swift)) extracts the first entry whose path ends in `.utm/` and ignores the rest, so the check is stricter. It rejects a wrong digest, a missing `<name>.utm/` directory entry, a bundle that does not match the file name, more than one bundle, extra top-level entries, symlinks, absolute or parent paths, `__MACOSX` and Finder files, screenshots, seed media or any file other than `config.plist`, one `Data/*.qcow2` and `Data/efi_vars.fd`, read-only files, and a configuration with more than one drive, a port forward or a host path.

## Files to publish

Publish two files: the archive and a public manifest with the same file name as the builder's, written to another folder. Keep the builder's manifest, `SHA256SUMS` and the logs on the Mac.

```bash
mkdir release
cp ~/utm-data/images/ubuntu-26.04-arm64/r1/ubuntu-26.04-arm64-r1-utm.zip release/
builder/shared/public-manifest ~/utm-data/images/ubuntu-26.04-arm64/r1/ubuntu-26.04-arm64-r1.manifest.json \
  > release/ubuntu-26.04-arm64-r1.manifest.json
```

The public manifest holds `os`, `release`, `arch`, `revision`, `built_utc`, the archive's `sha256`, `recipe.commit`, `recipe.source_sha256`, `recipe.cloud_init_sha256` and `builder.commit`. The command refuses a build without a recipe commit or with uncommitted builder files.

## Verify on this Mac

```bash
builder/ubuntu/verify \
  --archive ~/utm-data/images/ubuntu-26.04-arm64/r1/ubuntu-26.04-arm64-r1-utm.zip \
  --manifest ~/utm-data/images/ubuntu-26.04-arm64/r1/ubuntu-26.04-arm64-r1.manifest.json \
  --sealed ~/utm-data/images/ubuntu-26.04-arm64/r1/ubuntu-26.04-arm64-r1.utm \
  --gguf path/to/small-model.gguf
```

1. Checks the archive's SHA-256 against the manifest and its entries with `check-archive`. `--manifest` takes the builder's manifest or the public one. The public manifest has no bundle digest and no memory size, so those two comparisons are recorded without an expected value, and `--sealed` is refused.
2. For each copy (two by default), one at a time: extracts the archive into a new folder, compares the extracted bundle with the built one, imports it into UTM, gives it a new MAC address, a loopback SSH forward and a new seed disk with its own host name, instance ID and SSH key, and boots it.
3. Checks the copy: it was a first import (no VM in UTM had the archive's identifier), cloud-init done with one instance, the new host name and instance ID, no build account, a writable root filesystem, a machine ID equal to the firmware UUID and so to the copy's UTM identifier (see [Machine ID](#machine-id)), a journal that holds only that machine ID, and a Vulkan integrated GPU on Venus. With `--gguf`, it copies the model in and runs llama.cpp's Vulkan server (an upstream image pinned by digest, `--llama-image` to change it) under Docker Compose with the render node mapped. It sends one cold request of 12 tokens right after the start, then five warm requests of 64 tokens each with the prompt cache off, and records tokens and tokens per second for each. The copy passes when llama.cpp uses `Virtio-GPU Venus`, offloads every layer to it, and every request answers "Paris". Without `--gguf` that check is skipped and the result says so. A second Compose service pulls a public image and fetches a public HTTPS address.
4. Writes a marker and 64 MiB to the copy's disk, restarts it and checks that the data, SSH host key and machine ID are unchanged and that first boot did not run again. Then it shuts the copy down and deletes it from UTM, so the next import is again a first import.
5. Compares the copies: SSH host keys, instance IDs and host names must differ, although UTM gave every first import the archive's identifier. The number of distinct machine IDs must equal the number of distinct UTM identifiers, so copies that kept the archive's identifier share a machine ID.
6. Checks that the archive and the sealed bundle are unchanged.

Results are in `results.tsv` and `verify.log` in the work folder (`--work`, by default `~/utm-data/work/verify-<name>-<time>`). `--keep` keeps the copies.

### Clones of one template

`verify --clone` checks the [several copies](#several-copies-clone-before-first-boot) walkthrough instead of direct imports. It checks identity only: it runs no GPU workload and no Compose check, and refuses `--gguf`.

1. Checks the archive, extracts it once and imports it as the template: no seed disk, no port forward, never started.
2. For each clone, one at a time: makes it with UTM's Clone (the scripting `duplicate` command) and records the VM UUID and MAC addresses UTM gave it. Before the first start, a gate compares them with the template's and every earlier clone's. The VM UUID must be new, and each adapter must have a MAC that no other adapter, the template or an earlier clone has. The gate is tested on every clone: it must refuse the template's MAC, and from the second clone on the earlier clone's MAC, while the clone stays stopped. Then the clone keeps UTM's own MACs if they passed, or gets a fresh one per adapter. A clone that fails the gate is never started.
3. Gives the clone its own seed disk, boots it and checks it as for direct imports. The machine ID must equal the firmware UUID and the clone's VM UUID, and the MAC in the guest must be the configured one. After a restart, the data, SSH host key, machine ID, instance ID and MAC must be unchanged. Then it deletes the clone from UTM; its results stay in the work folder.
4. Compares the clones: VM UUIDs, MAC addresses, machine IDs, instance IDs, host names and SSH host keys must all differ, and none may be the template's.
5. Checks that the template is still stopped and exports it. Its disk and firmware variables must equal the built ones byte for byte, since a first boot changes both, and it must have no display screenshot. Then it deletes the template.
6. Checks that the archive and the sealed bundle are unchanged.

## First boot with stock UTM

The image has no user, no key and no host identity. Each copy gets them from its own NoCloud seed disk at first boot. Keep that data outside the image.

1. Write the first-boot data in a new folder:

   `user-data`
   ```yaml
   #cloud-config
   hostname: my-vm
   ssh_pwauth: false
   users:
     - name: ubuntu
       groups: [adm, sudo, docker, render, video]
       sudo: "ALL=(ALL) NOPASSWD:ALL"
       shell: /bin/bash
       lock_passwd: true
       ssh_authorized_keys:
         - "ssh-ed25519 AAAA... you@example"
   ```
   `meta-data`
   ```yaml
   instance-id: my-vm-001
   local-hostname: my-vm
   ```

2. Make the seed disk. The volume name must be `cidata`.

   ```bash
   hdiutil makehybrid -iso -joliet -default-volume-name cidata -o seed.iso first-boot/
   ```

3. Import the VM. Either open the `utm://downloadVM?url=<encoded archive URL>` link of a published archive, or extract the ZIP and double-click the `.utm` bundle so that UTM imports it.
4. Before the first start, edit the VM in UTM:
   - **Drives:** New › Import, choose `seed.iso`, interface VirtIO.
   - **Network:** press Random next to the MAC address; under Port Forward add TCP, guest port 22, host address 127.0.0.1, host port 2222.
5. Start it, then `ssh -p 2222 ubuntu@127.0.0.1`. `cloud-init status --wait` returns when first boot is complete. The seed disk can be removed afterwards.

The root filesystem grows to the disk size at first boot. Use a new `instance-id` and new keys for every copy. A copy whose seed is missing boots without any login.

### Several copies: Clone before first boot

A direct import keeps the archive's VM identifier, so copies imported on different Macs or one after another share a machine ID (see [Machine ID](#machine-id)). For independent copies, import once and clone:

1. Import the archive once, as in step 3, and **do not start it**. This VM is the template. It has no seed disk, so it carries no first-boot data.
2. For each copy, right-click the template in UTM's list and choose **Clone**. UTM gives the clone a new VM UUID, so the clone's machine ID at first boot is new too. UTM 5.0.9 **keeps the template's MAC address** in the clone.
3. Before the clone's first start, edit it:
   - **Network:** press **Random** next to the MAC address for every network adapter, and check that the address now differs from the template's and from every other copy's.
   - **Drives** and **Port Forward:** as in step 4, with this copy's own seed disk (a new `instance-id` and key) and its own host port.
4. Start the clone, never the template. A template that has been started is no longer unbooted: delete it and import the archive again.

Keep the template stopped as long as you make copies from it. `builder/ubuntu/verify --clone` checks these steps.

## Machine ID

The image ships `/etc/machine-id` as `uninitialized`, so each copy creates its machine ID at first boot and keeps it afterwards. In a QEMU VM, systemd takes that ID from the firmware (SMBIOS) UUID, and UTM sets the UUID from the VM's identifier. The image adds no code to change that.

UTM keeps the bundle's identifier on import unless a VM in its list already has it; then it gives the import a new one. It refuses a bundle without an identifier. So:

- Copies listed in UTM on one Mac at the same time always have different identifiers and different machine IDs.
- A copy imported on another Mac, or after the earlier copy was deleted from UTM, keeps the archive's identifier and gets the same machine ID as every other copy that did.

Software that uses the machine ID as a host identity then sees the same ID on those copies: for example systemd-networkd's DHCP client identifier, the journal folder name and `systemd-id128 machine-id`. Host name, instance ID, SSH host keys and login keys come from each copy's own first-boot data and are not affected. `verify` checks this behaviour as stated here.

UTM's Clone gives a VM a new identifier. A clone made before the first boot therefore gets its own machine ID. Use [Clone before first boot](#several-copies-clone-before-first-boot) for independent copies; `verify --clone` checks it.

## Limits

- **Firmware variables.** `Data/efi_vars.fd` carries the UEFI boot entries of the build machine. It holds no key or host data.
- **Machine ID.** Copies that keep the archive's UTM identifier share a machine ID; see [Machine ID](#machine-id). Clones of an unbooted template do not.
- **Clone keeps the MAC.** UTM 5.0.9's Clone copies the template's MAC address; give each clone a new one before its first start.
- **Packages.** The cloud image is pinned; packages that cloud-init installs come from the Ubuntu archive at build time and are not. Every installed version is in the manifest.
- **Warm and cold inference.** The first request after llama.cpp starts is several times slower than later ones; `verify` records both.

## Tests

```bash
Tests/builder/run
```

Run it on the Mac before every commit; there is no hosted CI, because the tests use macOS tools and the real checks need UTM and Apple Silicon. It ends with `<n> passed, 0 failed` and exit status 0. It runs without a virtual machine or the network: the archive checks against every rejected layout, archive packing in two time zones, the build's argument checks and its rejection of a wrong source digest, and the identity gate of `verify --clone` (reused VM UUIDs and MAC addresses are refused). A change to the build or the guest scripts also needs a real build and `builder/ubuntu/verify` on an Apple Silicon Mac.
