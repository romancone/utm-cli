# Linux image builder

`utm-cli build ubuntu` and `utm-cli build debian` turn an official ARM64 cloud image and one build-only cloud-init document into a sealed, powered-off virtual machine for stock [UTM](https://mac.getutm.app/) on Apple Silicon, packed as a ZIP archive that UTM can import. `utm-cli verify linux` tests that archive on the same Mac the way an operator uses it.

One builder serves both distributions: Ubuntu 26.04 and Debian 13. What differs between them is the source image, how it is verified, and what the build document installs; see [Ubuntu and Debian](#ubuntu-and-debian).

The builder drives stock UTM directly through its [scripting interface](https://docs.getutm.app/scripting/scripting/). It uses no Packer, no other hypervisor and no remote service. The source image, the cloud-init document and the revision are explicit values; the builder itself reads no catalog.

| Part | Where | What it does |
| --- | --- | --- |
| Commands | `Sources/UTMCLI/` | Reads the arguments, reads a catalog's pins when `--base` is given, prints the result. |
| Host logic | `Sources/UTMCore/` | `LinuxSource`, `LinuxBuilder`, `LinuxVerifier`, `Archive`: every check, wait, retry, cleanup and record. |
| UTM adapter | `Sources/StockUTM/` | Stock UTM, one scripting exchange per operation. |
| Guest helpers | `Sources/UTMCore/Resources/linux/` | `facts.sh`, `seal.sh`, `utm-workspace` and `utm-workspace@.service`, shared by Ubuntu and Debian. They only act in the guest. |

The guest helpers are compiled into the `UTMCore` library. The installed `utm-cli` therefore builds a base without a checkout of this repository, without a catalog and without a resource bundle next to it. In the repository each helper carries the prefix `linux-` in its file name; staging gives it back its guest name and mode.

## Requirements

| Item | Notes |
| --- | --- |
| Apple Silicon Mac | The build machine uses the hypervisor and the virtual GPU (`virtio-gpu-gl-pci`). |
| Stock UTM 5.0.9 or later in `/Applications` | The first run asks to allow the terminal to control UTM (Apple Events). Allow it. |
| `utm-cli` 0.5.0 or later | Installed, or built from this repository; see [the builder's identity](#the-builders-identity). |
| `qemu-img` | Resizes, compacts and checks the disk, for example `brew install qemu`. It is looked for on `PATH`, then in `/opt/homebrew/bin` and `/usr/local/bin`. UTM's own copy is a library, not a program. Only the build needs it. |
| macOS tools | `curl`, `hdiutil`, `ssh`, `scp`, `ssh-keygen`, `zip`, `unzip`, `zipinfo`, `touch`, `xattr`, `git`. All ship with macOS or the Command Line Tools. |
| Memory | The image and every test clone use 6 GiB by default. Run one machine at a time. |
| Disk | Room for the source image in the cache, and a few GB for each build and each test clone. |

## Build

With explicit values, for Ubuntu:

```bash
utm-cli build ubuntu \
  --source-url https://cloud-images.ubuntu.com/releases/resolute/release-20261212/ubuntu-26.04-server-cloudimg-arm64.img \
  --build 20261212 \
  --sha256 7fd0f52ad740e2ab1b174b3019eded655ed9334a5815098eb0e8c0056b9ee950 \
  --input path/to/cloud-init.yaml \
  --revision r1 \
  --output ~/utm-data/images/ubuntu-26.04-arm64/r1
```

and for Debian:

```bash
utm-cli build debian \
  --source-url https://cloud.debian.org/images/cloud/trixie/20261217-2695/debian-13-generic-arm64-20261217-2695.qcow2 \
  --build 20261217-2695 \
  --sha512 659b0c994ed75fc74aeeb1b199b25c584caac2128726546343165e9b5bf5598f838cd6ed72c0a8114498722b796bb5cb3b39fce2a7c435f7f431b3ba03b10a9d \
  --input path/to/cloud-init.yaml \
  --revision r1 \
  --output ~/utm-data/images/debian-13-arm64/r1
```

The values are the publishers' own. Take newer ones from [cloud-images.ubuntu.com/releases/resolute/](https://cloud-images.ubuntu.com/releases/resolute/) and its `SHA256SUMS`, or from [cloud.debian.org/images/cloud/trixie/](https://cloud.debian.org/images/cloud/trixie/) and its `SHA512SUMS`.

Or let the command read the same values from the [recipe catalog](https://github.com/romancone/utm-recipes) for one base:

```bash
utm-cli build --base debian-13-arm64-r1 --output ~/utm-data/images/debian-13-arm64/r1
```

`--base` takes the source address, the build, the digest, the release and the revision from `base-image/<os>/sources` of the catalog, and the document from `base-image/<os>/<release>/<revision>/cloud-init.yaml`. It then hands them to the same builder as explicit values. `--catalog <folder>` reads a local checkout of the catalog and `--catalog-commit <sha>` another published commit. With `--base`, none of `--source-url`, `--build`, `--sha256`, `--sha512`, `--input`, `--revision` and `--release` may be given as well.

| Option | Meaning |
| --- | --- |
| `--source-url <url>` | The publisher's image, an `https://` address (or `file:///` for a local mirror). |
| `--build <id>` | The publisher's build: Canonical's serial, or Debian's full build identifier with its suffix. |
| `--sha256 <hex>`, `--sha512 <hex>` | The image's digest: SHA-256 for Ubuntu, SHA-512 for Debian. The other one is refused. |
| `--input <file>` | The build-only cloud-init document. |
| `--revision <rN>` | The image revision, for example `r1`. |
| `--output <folder>` | Where the bundle, the archive and the records are written. |
| `--release <version>` | `26.04` for Ubuntu and `13` for Debian. These are the defaults and the only releases this version builds. |
| `--recipe-commit <sha>` | The catalog commit the document comes from, a full commit. |
| `--work <folder>` | The build workspace: a new or empty folder, apart from the output. By default a new folder in `~/utm-data/work`. It is removed after a successful build unless `--keep-work` is given. |
| `--keep-failed` | Leave the build machine in UTM when the build fails. |
| `--disk-gib`, `--memory-mib`, `--cpu-cores` | Of the image: 24, 6144 and 4 by default. |
| `--no-publisher-check` | Do not compare with the publisher's list, for a mirror that has none. |
| `--check-inputs` | Check the arguments, the document, the paths and `qemu-img`, then stop. Nothing is downloaded. |
| `--check-source` | Download and verify the source image, then stop. |

The image is named `<os>-<release>-arm64-<revision>`, for example `debian-13-arm64-r1`. This name is the `<tag>` below. Downloads are kept in `~/utm-data/cache`; set `UTM_DATA` to use another data folder.

### What it does

1. **Inputs.** Checks the revision, the sizes, the document (a regular file whose first line is `#cloud-config`), the recipe commit and the folders. The workspace and the output must be separate, neither inside the other. If the output folder already holds a bundle, an archive, a record or `logs/` of this image, the build stops and changes nothing. `--check-inputs` stops here.
2. **Source.** Downloads the image once; an interrupted download resumes. Then it requires the image's digest to equal `--sha256` or `--sha512`, and the publisher's `SHA256SUMS` or `SHA512SUMS` in the same folder to list the same value for that file. Nothing boots before both match. `--check-source` stops here.
3. **Disk.** Copies the image, requires it to be a qcow2 disk and enlarges it to `--disk-gib`. cloud-init grows the root filesystem.
4. **Build seed.** A NoCloud seed disk (`cidata`) holds the document unchanged as the first part of a [MIME multi-part](https://docs.cloud-init.io/en/latest/explanation/format.html#mime-multi-part-archive) user-data. A second part adds a temporary `builder` account with a throwaway SSH key and the `qemu-guest-agent` package. That part only appends to lists, so it never replaces anything the document sets. The guest agent stays in the image.
5. **Build machine.** UTM creates a QEMU machine with hypervisor, UEFI, `virtio-gpu-gl-pci` and UTM's emulated network, with SSH forwarded to a loopback port of the Mac only.
6. **Provisioning.** Waits for SSH, then until cloud-init is done without errors and the resulting configuration validates (`cloud-init schema --system`).
7. **Restart.** Restarts the machine once and waits for a new boot. What is checked and sealed is therefore the system a copy boots, its kernel included.
8. **Helpers and gates.** Installs the workspace helper `/usr/local/bin/utm-workspace` and its unit `utm-workspace@.service`, then reads the guest's facts. The guest must be the requested distribution and release, on ARM64, and must run the newest kernel that is installed. An Ubuntu guest must report the serial given as `--build`; a Debian guest must run a kernel from `trixie-backports`. Docker Engine, Docker Compose, the OpenSSH server, a GPU render node and a Vulkan device on the virtual GPU (Venus) must be present. There must be no container image. No firewall may be in effect: `ufw`, `firewalld` and the `nftables` service are inactive, and there is no nftables table besides Docker's own. A firewall package of the distribution may be installed, as long as it is off. JupyterLab must be in `/opt/jupyterlab`, its service neither enabled nor running, and the helper in the guest must be the builder's own.
9. **Seal.** The builder runs the seal as root through the QEMU guest agent, not over SSH. It stops the workspace and the container engine, removes the build account and key, all workspace session state, Docker's state, package lists, cloud-init's instance, seed and logs, the machine ID, SSH host keys, logs and histories. Before it deletes the journal it makes journald write to `/run` only (`journalctl --relinquish-var`), so nothing of the build's last minutes or its shutdown reaches the image. Every step is critical: the first failure stops the seal. Then it runs checks that look wider than the removal did and prints one `sealed <item>` line for each of the eight: `build-account`, `build-sudo`, `build-key` (the build public key appears nowhere under `/etc`, `/home`, `/root`, `/var`, `/opt`, `/srv`, `/tmp` or `/usr/local`), `authorized-keys` (no such file anywhere), `build-seed`, `cloud-init-enabled`, `journal` and `workspace` (installed, off, and no token, cookie secret, session, notebook or checkpoint on the disk). The builder goes on only when the seal exits 0, every line is there and the completion line names eight checks. Only then does it shut the machine down through UTM and delete the build key. cloud-init stays enabled.
10. **Bundle.** UTM drops the seed drive and the port forward and exports the machine; the build machine is then deleted from UTM. The disk is compacted and checked. Only `config.plist`, `Data/<disk>.qcow2` and `Data/efi_vars.fd` may remain, and no symbolic link. The bundle is made read-only in the output folder.
11. **Archive.** `<tag>-utm.zip`: the explicit directory entry `<tag>.utm/` first, then `config.plist`, `Data/` and its files. The entries are stored uncompressed (the disk is compressed already), with owner-writable modes and the day of the publisher's build at 00:00 UTC as their time, without extra fields. So the same bundle gives the same archive bytes in any host time zone. The archive must pass the same entry check that `verify` and `create` apply.
12. **Records.** Writes the build report and, where its conditions hold, the public manifest. Then it reads the archive, the bundle and the manifest again and compares them with the records.

A build that fails after the machine exists removes its build machine from UTM (`--keep-failed` keeps it), writes nothing to the output folder and keeps its workspace for inspection. What was in the output folder before is all that is in it afterwards.

### Output

| File | Content |
| --- | --- |
| `<tag>.utm/` | The sealed bundle, read-only. |
| `<tag>-utm.zip` | The archive to import or distribute. |
| `<tag>.build.json` | The full local report: source address, build, digest and which checks ran; the document's digest and recipe commit, if any; builder version, commit, clean state and the digest of every guest helper; tool versions; hardware; the time each phase took; bundle files with digests, byte count and tree digest; archive entries, byte count and SHA-256; UTM configuration; the guest's facts and every installed package; the seal's lines; the workspace (JupyterLab and Python versions, disk use, its packages); disk and memory in use. It holds no host path and no secret. It stays on the Mac. |
| `<tag>.manifest.json` | The public manifest, ten values. Written only for a build from recorded commits; see below. |
| `logs/` | Build log, cloud-init status and schema check, the guest's facts, the seal's output, the ZIP listing. |

The bundle digest (`bundle.tree_sha256`) is the SHA-256 of the sorted `<sha256>  ./<path>` lines of its files, so an extracted copy can be compared with the built one.

**The public manifest** holds `os`, `release`, `arch`, `revision`, `built_utc`, the archive's `sha256`, `recipe.commit`, `recipe.cloud_init_sha256`, `builder.commit` and the source digest: `recipe.source_sha256` for Ubuntu, `recipe.source_sha512` for Debian. A manifest holds exactly the one of its distribution. It is written only when both commits are exact:

- the document comes from a recorded catalog commit: the catalog read with `--base`, `--recipe-commit`, or the commit of the Git checkout the document is committed in (uncommitted changes to the document are refused);
- this `utm-cli` was built from a commit without uncommitted changes.

Otherwise the build still succeeds, prints the reason, and records it in the report under `public_manifest`.

### The builder's identity

The version, the exact commit and the clean state of `utm-cli` are fixed when it is compiled. `utm-cli version` prints them and every build report records them; nobody looks at a checkout later.

```bash
git clone https://github.com/romancone/utm-cli && cd utm-cli
B=$(mktemp -d)
swift build -c release --scratch-path "$B" --manifest-cache none
"$B/release/utm-cli" version
```

Build this way for an image you mean to publish or to keep as reference evidence. A build folder inside the checkout counts as an uncommitted change, so `--scratch-path` names a folder outside it. Without `--manifest-cache none` SwiftPM may reuse an answer it computed for an earlier state of the checkout.

### The build-only cloud-init document

It is a `#cloud-config` document applied once, to the build machine. It installs what every copy shares. The builder installs nothing by itself except the guest agent and its own helpers, so the document must provide everything the gates in step 8 ask for:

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
  - python3-venv
write_files:
  - path: /etc/cloud/cloud.cfg.d/90-datasource.cfg
    content: |
      datasource_list: [NoCloud, None]
runcmd:
  - [python3, -m, venv, /opt/jupyterlab]
  - [/opt/jupyterlab/bin/pip, install, --quiet, --no-cache-dir, "jupyterlab==4.7.0"]
  - [systemctl, enable, docker.service]
```

This is a short Ubuntu example. The documents of the published bases are in the catalog under `base-image/ubuntu/26.04/r1/` and `base-image/debian/13/r1/`.

Keep users, keys, passwords, host names and application settings out of it, and switch no firewall on. Accounts and keys belong to each copy's first-boot data. Do not enable the workspace service in it: a base carries JupyterLab off.

### Ubuntu and Debian

| | Ubuntu 26.04 | Debian 13 |
| --- | --- | --- |
| Source image | Canonical's cloud image, a file ending in `.img` | The official generic ARM64 image, named `debian-13-generic-arm64-<build>.qcow2` |
| `--build` | The serial, `20261212` or `20261212.1` | The full build identifier with its suffix, `20261217-2695` |
| Digest | `--sha256`, compared with `SHA256SUMS` | `--sha512`, compared with `SHA512SUMS` |
| Build seen in the guest | The image must report the serial | The image names no build of its own. Its identity rests on the verified SHA-512 and the file name, which must carry the build |
| Kernel | The image's own; the guest must run the newest installed one | The document installs `linux-image-arm64` from `trixie-backports`. After the restart the guest must run a kernel from that archive, and the newest installed one |
| Document | Package names of Ubuntu, for example `docker-compose-v2` | Package names of Debian, for example `docker-compose`; adds the backports source and the kernel |
| Public manifest | `recipe.source_sha256` | `recipe.source_sha512` |

Everything else is the same: the build seed, the machine, the gates, the seal, the archive, the records and `verify`.

## Verify on this Mac

```bash
utm-cli verify linux \
  --archive ~/utm-data/images/debian-13-arm64/r1/debian-13-arm64-r1-utm.zip \
  --manifest ~/utm-data/images/debian-13-arm64/r1/debian-13-arm64-r1.manifest.json \
  --sealed ~/utm-data/images/debian-13-arm64/r1/debian-13-arm64-r1.utm
```

`--manifest` is the public manifest, so `verify linux` checks a build that has one. `--sealed` names the built bundle; its build report next to it then supplies the bundle digest and the memory size to compare with. `--clones <n>` sets the number of clones, 1 to 9 (two by default). `--base <base>` also compares the archive with the catalog's pins for that base (`--catalog`, `--catalog-commit`). No other machine may be running in UTM.

1. **Before extraction.** Checks the archive's SHA-256 against the manifest, the manifest's form, the pins that were given, and the archive's entries. It reads only the ZIP directory and `config.plist`. Stock UTM's download import ([`UTMDownloadVMTask`](https://github.com/utmapp/UTM/blob/main/Platform/UTMDownloadVMTask.swift)) extracts the first entry whose path ends in `.utm/` and ignores the rest, so the check is stricter. It rejects a wrong digest, a missing `<tag>.utm/` directory entry, a bundle that does not match the file name, more than one bundle, entries outside the bundle, symbolic links, absolute or parent paths, `__MACOSX` and Finder files, screenshots, seed media or any file other than `config.plist`, one `Data/*.qcow2` and `Data/efi_vars.fd`, read-only files, and a configuration with more than one drive, a port forward or a host path. A failure here stops everything.
2. **Template.** Extracts the archive once, compares the extracted bundle with the built one, and imports it into UTM as the template: no seed disk, no port forward. It is never started.
3. **Clones, one at a time.** Each is made with UTM's own Clone. Before its first start a gate compares its VM UUID and every adapter's MAC address with the template's and every earlier clone's. The gate itself is tested on every clone: it must refuse the template's MAC, from the second clone on the earlier clone's MAC, and the template's VM UUID, while the clone stays stopped. Then the clone gets a fresh MAC for every adapter, its own seed disk with a new key, instance ID and host name, and a loopback SSH forward. A clone that fails the gate is never started.
4. **In each clone.** cloud-init is done with exactly one instance, with the new host name and instance ID. The build account is absent. The account is `vmuser` with `sudo` without a password; SSH takes no password. The Vulkan device is the virtual GPU (Venus). The firmware UUID is the clone's UTM identifier, the MAC addresses in the guest are the configured ones, and the journal holds only this clone's machine ID. The workspace is off, enabled for no account, and no token, session, notebook or checkpoint is on the disk. The network works as an owner meets it: names resolve, the guest and a container reach a public HTTPS address, a port published on the guest's loopback address answers there and not on the guest's network address, and no firewall is in effect: `ufw`, `firewalld` and the `nftables` service are inactive and there is no nftables table besides Docker's own.
5. **Restart.** Writes a marker and 64 MiB to the clone's disk, restarts it and checks that the data, SSH host key, machine ID, instance ID, MAC addresses, host name and firmware UUID are unchanged, that first boot did not run again, and the network once more. Then the clone is shut down and deleted before the next one is made.
6. **A bare clone.** One more clone starts without any first-boot data. It must boot, and it must give nobody an account or an authorized key.
7. **Independence.** VM UUIDs, MAC addresses, machine IDs, instance IDs, host names, SSH host keys and firmware UUIDs must differ across the clones, and none may be the template's.
8. **Unchanged.** The template is still stopped. It is exported, and its disk and firmware variables must equal the archived ones byte for byte, since a first boot changes both; it must have no display screenshot. The archive and the sealed bundle must have the digests they had at the start.

Every observation is one line of `results.tsv`, next to `verify.log`, in the work folder (`--work`, by default `~/utm-data/work/verify-<tag>-<time>`). The command ends with `PASS` or `FAIL` and the number of checks, and with exit status 1 when one check failed. The machines of the run are removed from UTM either way.

`verify linux` tests identity, networking and the state of the base. It runs no application and no GPU workload: test those on an instance, as [the walkthrough](walkthrough.md) describes.

## Use the base

### With utm-cli

```bash
utm-cli create lab --base ~/utm-data/images/debian-13-arm64/r1/debian-13-arm64-r1.utm
utm-cli start lab
utm-cli ssh lab
```

`--base <bundle.utm>` takes a bundle built on this Mac, with its build report next to it, and needs no catalog. `utm-cli base verify <bundle.utm>` reads every file of the bundle and compares it with that report. `create` clones the bundle, gives the instance its own identity and first-boot data, and never starts the base. `--base <base>` with a name such as `ubuntu-26.04-arm64-r1` instead downloads the published archive of that base, if there is one. See [the walkthrough](walkthrough.md).

### With stock UTM alone

The image has no user, no key and no host identity. Each copy gets them from its own NoCloud seed disk at first boot. Keep that data outside the image.

1. Write the first-boot data in a new folder:

   `user-data`
   ```yaml
   #cloud-config
   hostname: my-vm
   ssh_pwauth: false
   users:
     - name: vmuser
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
5. Start it, then `ssh -p 2222 vmuser@127.0.0.1`. `cloud-init status --wait` returns when first boot is complete. The seed disk can be removed afterwards.

The root filesystem grows to the disk size at first boot. Use a new `instance-id` and new keys for every copy. A copy whose seed is missing boots without any login.

### Several copies: Clone before first boot

A direct import keeps the archive's VM identifier, so copies imported on different Macs or one after another share a machine ID (see [Machine ID](#machine-id)). For independent copies, import once and clone:

1. Import the archive once, as in step 3, and **do not start it**. This VM is the template. It has no seed disk, so it carries no first-boot data.
2. For each copy, right-click the template in UTM's list and choose **Clone**. UTM gives the clone a new VM UUID, so the clone's machine ID at first boot is new too. UTM 5.0.9 **keeps the template's MAC address** in the clone.
3. Before the clone's first start, edit it:
   - **Network:** press **Random** next to the MAC address for every network adapter, and check that the address now differs from the template's and from every other copy's.
   - **Drives** and **Port Forward:** as in step 4, with this copy's own seed disk (a new `instance-id` and key) and its own host port.
4. Start the clone, never the template. A template that has been started is no longer unbooted: delete it and import the archive again.

Keep the template stopped as long as you make copies from it. `utm-cli verify linux` checks these steps, and `utm-cli create` does them for you.

## Machine ID

The image ships `/etc/machine-id` as `uninitialized`, so each copy creates its machine ID at first boot and keeps it afterwards. In a QEMU VM, systemd takes that ID from the firmware (SMBIOS) UUID, and UTM sets the UUID from the VM's identifier. The image adds no code to change that.

UTM keeps the bundle's identifier on import unless a VM in its list already has it; then it gives the import a new one. It refuses a bundle without an identifier. So:

- Copies listed in UTM on one Mac at the same time always have different identifiers and different machine IDs.
- A copy imported on another Mac, or after the earlier copy was deleted from UTM, keeps the archive's identifier and gets the same machine ID as every other copy that did.

Software that uses the machine ID as a host identity then sees the same ID on those copies: for example systemd-networkd's DHCP client identifier, the journal folder name and `systemd-id128 machine-id`. Host name, instance ID, SSH host keys and login keys come from each copy's own first-boot data and are not affected.

UTM's Clone gives a VM a new identifier. A clone made before the first boot therefore gets its own machine ID. Use [Clone before first boot](#several-copies-clone-before-first-boot) for independent copies. `verify linux` works with such clones: it requires each clone's firmware UUID to be its UTM identifier and the machine IDs of the clones to differ.

## Limits

- **Releases.** This version builds Ubuntu 26.04 and Debian 13. Another release is refused before anything is downloaded.
- **Firmware variables.** `Data/efi_vars.fd` carries the UEFI boot entries of the build machine. It holds no key or host data.
- **Machine ID.** Copies that keep the archive's UTM identifier share a machine ID; see [Machine ID](#machine-id). Clones of an unbooted template do not.
- **Clone keeps the MAC.** UTM 5.0.9's Clone copies the template's MAC address; give each clone a new one before its first start.
- **Packages.** The cloud image is pinned. Packages that cloud-init installs come from the distribution's archive at build time, and the dependencies of JupyterLab from the Python package index; they are not pinned. Every installed version is in the build report.
- **Debian's build.** A Debian guest cannot confirm its build from inside; see [Ubuntu and Debian](#ubuntu-and-debian).
- **Public manifest.** `verify linux` needs the public manifest, which only a build from recorded commits has.
- **One machine at a time.** `verify linux` refuses to start while another machine runs in UTM.

## Tests

```bash
swift test
```

The tests need no virtual machine, no UTM and no network. For the Linux builder they cover the pins of each distribution and what this version refuses to build, the source check against a digest and the publisher's list (SHA-256 and SHA-512), the checks of the booted guest and its kernel, the build document and existing outputs, the build seed, the seal's confirmation, the embedded helpers (the same bytes as the files of the repository, names and modes after staging, shell syntax, the seal's checks, the workspace's loopback address and token handling), archive packing in two time zones, the public manifest of each distribution, the clone identity gate and the account of new and earlier instances. A change to the build or the guest helpers also needs a real build and `utm-cli verify linux` on an Apple Silicon Mac, for each distribution.
