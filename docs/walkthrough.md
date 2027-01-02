# Run Ubuntu, Debian and macOS VMs with utm-cli

This guide takes you from the program to a running VM of each kind, then to an application and a notebook in it. Everything runs on your Mac: there is no service to sign in to and nothing runs in the background.

| You need | Notes |
| --- | --- |
| Apple Silicon Mac | A VM uses 4 cores and 6 GB of memory unless you choose otherwise. Run one such VM at a time on a 16 GB Mac. |
| [UTM](https://mac.getutm.app/) 5.0.9 or later | The stock app, in `/Applications`. |
| Command Line Tools | `xcode-select --install`, for `swift build` and for a macOS base. |
| `qemu-img` | Only to build a Linux base, for example `brew install qemu`. |
| Free disk space | A few GB for a Linux base; a macOS VM has a 64 GB disk that fills as it is used. |

Local data goes to `~/utm-data`: downloads in `cache/`, bases in `images/`, VMs' state in `instances/`. Set `UTM_DATA` to use another folder.

## 1. Build and install

Install a [release](../README.md#install), or build the program:

```bash
git clone https://github.com/romancone/utm-cli && cd utm-cli
B=$(mktemp -d)
swift build -c release --scratch-path "$B" --manifest-cache none
mkdir -p ~/.local/bin && cp "$B/release/utm-cli" ~/.local/bin/
utm-cli version
```

Put `~/.local/bin` on your `PATH`, or call the program by its path. To remove it, delete that one file. The program is complete in that file: it needs no checkout afterwards, not even to build a base.

`utm-cli version` prints the version and the exact commit the program was built from, and says so if the checkout had uncommitted changes. Every base it builds records that. A build folder inside the checkout counts as a change, which is why `--scratch-path` names a folder outside it; `--manifest-cache none` keeps SwiftPM from reusing an answer of an earlier state of the checkout.

The first command that talks to UTM makes macOS ask once whether your terminal may control UTM. Allow it.

## 2. See what there is

```bash
utm-cli catalog list
```

It prints the bases and applications of the [recipe catalog](https://github.com/romancone/utm-recipes), by guest. Names are exact: nothing is "latest".

```text
ubuntu
  base         ubuntu-26.04-arm64-r1    published archive, downloaded and verified, or built on this Mac
  application  llama.cpp/b13499-r2    settings: COMPOSE_PROFILES, MODEL_URL, LLAMA_MODEL, MODELS_DIR, CONTEXT_SIZE, LLAMA_PORT, LOG_VERBOSITY
  application  stable-diffusion/5.3.1-r1    settings: MODEL_URL, MODEL_FILE, MODEL_SHA256, STEPS, PORT, LOG_LEVEL

debian
  base         debian-13-arm64-r1    published archive, downloaded and verified, or built on this Mac
  application  llama.cpp/b13499-r2    settings: COMPOSE_PROFILES, MODEL_URL, LLAMA_MODEL, MODELS_DIR, CONTEXT_SIZE, LLAMA_PORT, LOG_VERBOSITY
  application  stable-diffusion/5.3.1-r1    settings: MODEL_URL, MODEL_FILE, MODEL_SHA256, STEPS, PORT, LOG_LEVEL

macos
  base         macos-27-arm64-r1    built on this Mac from Apple's restore image
  application  comfyui/0.50.0-r1    settings: MODEL_URL, PORT
  application  llama.cpp/b13526-r2    settings: MODEL_URL, MODEL_PATH, CONTEXT_SIZE, PORT, METAL_SHIM, LOG_VERBOSITY
  application  mlx-lm/0.32.2-r2    settings: MODEL, MODEL_PATH, PORT, METAL_SHIM
  application  pytorch/2.16.0-r1    settings: none declared
```

The list shows every revision the catalog holds at that commit; it may be longer than this one. Ubuntu and Debian share the Linux applications, so the same application is listed for both. `--os ubuntu`, `--os debian` or `--os macos` lists one guest. The catalog is read at the commit this version was tested with. `--catalog-commit <sha>` reads another published commit and `--catalog <folder>` a local checkout.

## 3. An Ubuntu or Debian VM

The two Linux guests work the same way. Build the base on your Mac once and name its bundle; the examples use Debian, and for Ubuntu the base is `ubuntu-26.04-arm64-r1`.

```bash
utm-cli build --base debian-13-arm64-r1 --output ~/utm-data/images/debian-13-arm64/r1
utm-cli create lab --base ~/utm-data/images/debian-13-arm64/r1/debian-13-arm64-r1.utm
utm-cli start lab
utm-cli ssh lab
```

The catalog offers a download for Debian only, and only while a published release matches the Debian recipe exactly. With the base's id in place of a bundle, `create` looks for that release:

```bash
utm-cli create lab --base debian-13-arm64-r1
```

It downloads the archive once, compares it with its manifest and the catalog's pins before it unpacks anything, and keeps the unpacked base read-only in `~/utm-data/images/`. Later VMs are made from that base without a download. If there is no such release, or its files do not match the catalog's pins, nothing else stands in and `create` says so: use your own build.

`build --base` reads the official source image, its build and digest and the build document from the catalog, verifies the image before anything boots, and writes a sealed bundle, an archive and its records. [The Linux image builder](linux-image-builder.md) has the details and the form with explicit values.

Each VM is a copy with its own UTM identifier, network address, SSH key and first-boot data. `start` waits until the VM accepts its key and its first boot is finished.

You are `vmuser` in the VM, with `sudo` without a password and Docker. SSH takes the VM's key only, and reaches the VM through a port on your Mac's loopback address. A VM created with an earlier version keeps the account it was created with, `ubuntu`; `utm-cli ssh` uses the right one either way.

Choose the resources when you create a VM; the base stays as it is:

```bash
utm-cli create small --base debian-13-arm64-r1 --cpu-cores 2 --memory-mib 4096
```

A Linux VM's first boot installs no updates. `--package-update` refreshes the package index and `--package-upgrade` installs pending upgrades; each is its own switch.

## 4. A macOS VM

A macOS base is not offered as a download. Build it once on your Mac ([details](macos-image-builder.md)):

```bash
utm-cli build --base macos-27-arm64-r1 --output "${UTM_DATA:-$HOME/utm-data}/images/macos-27-arm64/r1"
```

The command reads Apple's restore image, its build and SHA-256 and the builder's `build.toml` from the catalog, verifies the restore image and installs macOS from it. The installed program does all of it; no checkout is needed. The build has one step for a person, at the build machine's window: switching Screen Sharing on. The build prints what to do and waits. `--automate-consent` is your authorization for the build to do that step itself through UTM; if it is not sure of what it sees, it stops and the step is yours again. `--no-screen-sharing` skips the step.

If Apple no longer lists the pinned restore image, add `--no-publisher-check`. The base must lie below `images/macos-27-arm64/` of your data folder, where `create` looks for it. Add `--check-inputs` to check the arguments and `build.toml` without downloading a restore image or installing anything; only the small catalog is fetched, if it is not in your cache yet. `utm-cli build macos --source-url ... --build ... --sha256 ... --input build.toml --revision r1 --output <folder>` is the same build from explicit values, without a catalog.

Then:

```bash
utm-cli create mac --base macos-27-arm64-r1
utm-cli start mac
utm-cli ssh mac
```

You are `vmuser` in the VM, an administrator. `utm-cli copy credential mac` prints the VM's own password, for `sudo`, the console and System Settings. `utm-cli copy screen mac` opens its desktop through SSH.

## 5. Look after a VM

```bash
utm-cli status lab
utm-cli list
utm-cli stop lab
utm-cli restart lab
utm-cli stop lab
utm-cli remove lab
```

- **`status`** reports seven things, each on its own: power, connectivity, SSH, storage, service, acceleration and benchmark. For an instance whose workspace was switched it also shows the workspace mode and, in the Web mode, its address. `untested` means the check could not be made, which is not a failure. Acceleration must name `Virtio-GPU Venus` in a Linux guest and a passing Metal capability probe in macOS.
- **`stop`** asks the guest to shut down and reports success only once UTM shows it stopped. If the guest does not shut down, `stop` fails and the VM keeps running; `stop --force` may then cut its power.
- **`restart`** stops, waits for the confirmed stop and starts. A VM keeps its identity, its disk and its data across restarts, and its first boot never runs again.
- **`stop`** on a stopped VM succeeds and changes nothing. **`start`** on a running VM starts nothing; if the VM has an application, it is handed to the guest when that has not happened yet, and in a Linux guest Docker Compose is asked to bring it up again, which can fail like any application start.
- **`remove`** deletes a stopped VM and its disk, after checking that the machine in UTM is still the one it created. The base, your models on the Mac and other VMs stay.
- **One command at a time for a VM.** While `start`, `stop`, `restart`, `replace`, `bench` or `remove` runs on a VM, a second command on the same VM is refused at once and changes nothing.
- **`create`** again with the same name and the same options finishes a creation that was interrupted, or finds the finished VM. Other options under the same name are refused.

Add `--json` to `create`, `start`, `stop`, `status`, `list` or `bench` to get the result as JSON.

## 6. An application

An application is chosen when the VM is created. This example is llama.cpp; the CLI knows nothing about it beyond its recipe folder. The recipe needs no model from you: with its defaults llama.cpp downloads a small public model (1.3 GB) in the VM on first start.

**Ubuntu or Debian**

```bash
utm-cli create llama --base debian-13-arm64-r1 --app llama.cpp/b13499-r2
utm-cli start llama
```

**macOS**

```bash
utm-cli create llama-mac --base macos-27-arm64-r1 --app llama.cpp/b13526-r2
utm-cli start llama-mac
```

`start` hands the recipe and its settings to the guest: Docker Compose runs it in a Linux guest, mise in macOS. The Linux applications are the same for Ubuntu and Debian: name either base with the same `--app`. Name the bundle of a base you built instead of its id where no download exists (section 3). `start` then forwards every interface the recipe declares to this Mac's loopback address and prints the addresses; `status` shows them again, and a second `start` reopens a forward that ended:

```
  API        http://127.0.0.1:8080/v1  verified: answers (HTTP 200 at the recipe's check /v1/models)
  WEB_UI     http://127.0.0.1:8080/  verified: answers (HTTP 200 at /)
```

The API listens inside the VM only and has no authentication; the addresses above exist on this Mac's loopback only. Ask the model something:

```bash
curl -s http://127.0.0.1:8080/v1/chat/completions -H 'Content-Type: application/json' \
  -d '{"messages":[{"role":"user","content":"What is 6 times 7?"}],"max_tokens":800}'
```

The answer is JSON with the text in `choices[0].message.content`. The default model reasons before it answers and the reasoning counts against `max_tokens`, so a small limit returns an empty answer; 800 was enough here. `http://127.0.0.1:8080/` is a chat page in the browser.

Reaching an interface and seeing it work are reported apart. `verified` means a request succeeded that succeeds only on a working interface: a 2xx answer at the declared address or at the recipe's check, or the switch of protocols for a WebSocket. `reachable` means the address answered and nothing shows that it works: the base address of an API answers 404 to a plain request whether or not a model is loaded. `failing` is a server error or a recipe's check that did not pass, and `not reachable` is no answer at all. `start` ends with an error for an interface that is failing or not reachable.

utm-cli knows no application, so the request that proves an interface comes from its recipe. Beside `UTM_VAR_API=http://{LLAMA_PORT}/v1` the recipe declares `UTM_CHECK_API=/models`: `start`, `status`, `restart` and `replace` then ask `/v1/models` with a plain GET and call the interface verified on a 2xx answer. The address you are given stays `/v1`. Nothing is typed for this, and the command on a catalog page is a plain `utm-cli start`. An interface without a declared check is asked at its own address. A check is a path under the interface's own address: it cannot name another host or port, and it is no setting, so `--env` cannot change it. The check shows that the API answers; a model that answers a real request, as above, is the only proof of inference, and utm-cli never runs one as a check.

If the port is in use on the Mac, another one is taken and printed. `utm-cli start llama --port 8080=18080` fixes the local port of a guest port, and `--auto-ports` lets them be chosen again; neither changes anything in the VM. One local port for two guest ports is refused. A port that another program on the Mac serves is never taken, whichever address that program listens on. A recipe declares its interfaces in `.env.example` as `UTM_VAR_<NAME>={PORT_VARIABLE}/path`, and may add one `UTM_CHECK_<NAME>=/path` for an HTTP or HTTPS interface.

### Your own model

The same revisions take a model file of yours instead of the download. Settings are fixed when a VM is created, so this is a VM of its own, with its own name. Put the file into the VM before the application starts: `start --no-app` boots the VM without it.

```bash
utm-cli create llama-own --base debian-13-arm64-r1 --app llama.cpp/b13499-r2 --env COMPOSE_PROFILES=file --env LLAMA_MODEL=/models/model.gguf
utm-cli start llama-own --no-app
utm-cli ssh llama-own 'sudo install -d -o vmuser -g vmuser /srv/models'
utm-cli put llama-own ~/Downloads/model.gguf /srv/models/model.gguf
utm-cli start llama-own
```

In macOS the setting is `MODEL_PATH`:

```bash
utm-cli create llama-mac-own --base macos-27-arm64-r1 --app llama.cpp/b13526-r2 --env MODEL_PATH=/Users/vmuser/models/model.gguf
utm-cli start llama-mac-own --no-app
utm-cli ssh llama-mac-own 'mkdir -p models'
utm-cli put llama-mac-own ~/Downloads/model.gguf models/model.gguf
utm-cli start llama-mac-own
```

The API answers once the model is loaded; until then `start` waits and `status` shows the state. Each application's guide in the catalog has its own settings and steps.

### What is known about a combination

`create` says what is known about the combination before it makes anything. It is called tested only when the catalog records a run of exactly these recipe files on a base made from the same inputs, with the same runtime (`docs/results/tested.toml` in the catalog). The record also says which GPU path the application ran on: on macOS, `metal-shim` or stock `metal`, which is what PyTorch uses. The names of a base and a recipe alone prove nothing, so a recipe you edited, a local folder or a base built from other inputs is announced as untested. A combination that cannot work, such as a macOS recipe on a Linux base, is refused. For a base that was downloaded the record must also name that archive's SHA-256 and its builder commit: a run on the inputs alone is a run on another build, and does not make the download tested.

The [catalog](https://romancone.github.io/utm-recipes/) has a page for every revision that shows its settings and writes this command, with the exact catalog commit. Each application's guide says what it needs and how to check it.

### Settings

A recipe declares its settings with defaults (`utm-cli catalog list` names them). They are given when the VM is created, in this order: the recipe's `.env.example`, then `--env-file <file>`, then each `--env KEY=VALUE`. Every setting you do not name keeps its default.

```bash
utm-cli create llama --base debian-13-arm64-r1 --app llama.cpp/b13499-r2 --env CONTEXT_SIZE=8192 --env LLAMA_PORT=9090
```

- **What is accepted.** A setting the recipe declares. In a macOS guest also a variable of your own, because mise hands the whole environment file to the application. In a Linux guest a variable the Compose file does not read is refused, because Compose would not hand it on. `UTM_VAR_*` and `UTM_CHECK_*` are the recipe's interface metadata and cannot be overridden.
- **Secrets.** utm-cli takes, keeps and delivers no secret. The public default models need none. For a model that needs a credential, connect to the VM with `utm-cli ssh` and set the credential there with the application's own tools; the application's guide has the steps. `--secret NAME` only marks a variable as one you set in the VM: `create` and `status` show its name, and a value for it in `--env` or `--env-file` is refused before anything is made. A marked name gets no line at all in the application's environment file in the VM, not even the recipe's default, so an application that needs the variable does not start until you have set it there. A setting that holds the port of an interface cannot be marked. The owner of the Mac can read everything in a VM, and the VM or the application may keep a credential on its disk once you entered it. A credential is not carried to a replacement: set it again in the new VM.
- **Autostart.** The guest starts the application at every boot. `--no-autostart` prepares it and leaves starting it to you, in the guest; `start` prints the command. It then stays off after every boot, a reboot from inside the guest included, until you start it again: in a Linux guest utm-cli puts a `compose.override.yaml` next to the recipe's file that sets every service's restart policy to `no`.

Settings are fixed at creation. A VM with other settings, or another revision of the recipe, is a new VM with its own disk and identity:

```bash
utm-cli replace llama --as llama2 --env CONTEXT_SIZE=16384
utm-cli replace llama2 --as llama3 --unset CONTEXT_SIZE --app llama.cpp/b13499-r2
```

`replace` makes the new VM, stops the old one, starts the new one and requires every interface to be verified, not merely reached. Only then is the old VM removed. So an interface whose address takes no plain request needs a check in the new recipe; nothing is carried over from the old VM. If the new VM cannot be verified, it is stopped and removed and the old one runs again; if the new VM cannot be confirmed stopped, the old one stays stopped and the message says what to do, so the two never run side by side. Once the new VM is verified it is never rolled back: if removing the old VM then fails, the new one keeps running and the message says what is left of the old one. No other command gets at the new VM's name while the replacement runs. With autostart off nothing would run that could be verified, so `replace` refuses: make the new VM with `create --no-autostart`, check it yourself and remove the old one. A recipe with a `tcp://` interface cannot be verified and is not replaced this way. A VM that has a drive attached that is neither its base's nor its first-boot disk is not replaced either: handing attached data over to another VM is not supported, and nothing is changed. The settings the new recipe accepts are carried over; the ones it does not accept are named. A public key you gave with `--key` is the key of the new VM too. The new VM has a new disk: a model the application downloaded is downloaded again.

### Your own application

Any folder with a `compose.yaml` (Ubuntu and Debian) or a `mise.toml` with `install` and `start` tasks (macOS) is an application, with an optional `.env.example` for its settings and at most three files. For example, a small web service that has nothing to do with models:

```bash
mkdir -p ~/whoami && cat > ~/whoami/compose.yaml <<'EOF'
name: whoami
services:
  whoami:
    image: traefik/whoami@sha256:200689790a0a0ea48ca45992e0450bc26ccab5307375b41c84dfc4f2475937ab
    command: ["--port", "8080", "--name", "${WHOAMI_NAME:-utm}"]
    ports:
      - 127.0.0.1:${WHOAMI_PORT:-8081}:8080
EOF
utm-cli create web --base debian-13-arm64-r1 --app-dir ~/whoami --env WHOAMI_NAME=web
utm-cli start web
utm-cli status web --service-url http://127.0.0.1:8081/
```

## 7. Workspace

Every base built with version 0.5.0 or later carries JupyterLab, installed and off. An instance has two modes. In the CLI mode, which every new instance starts in, there is SSH and the application and no JupyterLab. The Web mode adds JupyterLab. Switching changes nothing else: the instance, its settings, its files, SSH and the application stay as they are.

```bash
utm-cli workspace lab status
utm-cli workspace lab web          # add --port <n> to fix the port on this Mac
utm-cli workspace lab token
utm-cli workspace lab cli
```

- **`web`** enables JupyterLab in the running VM, for the VM's account, and waits until it answers there. It listens on the VM's loopback address only. Then an SSH forward brings it to this Mac's loopback address: port 8888 when it is free, otherwise the port it had before or another free one. The command prints the address to open, `http://127.0.0.1:<port>/lab`, and what a request without the token got. A port given with `--port` that is in use is refused.
- **`token`** prints the instance's token, and nothing else, on standard output. Paste it into the page. The token is made in the VM when the workspace is first enabled, differs for every instance and stays in the VM, in a file only the account can read. No other command prints it, and it is in no address and no log of this program.
- **`cli`** closes the forward, then stops and disables JupyterLab in the VM. In a Linux guest it also removes kernel containers that are left.
- **`status`** shows the mode and the service as the guest reports them, the JupyterLab version, the folder of the files and, when a forward is open, its address.

The mode is kept in the VM, so it survives a restart of the guest and `stop` and `start`: `stop` ends the forward, and `start` opens it again for an instance in the Web mode and prints its address. `utm-cli status lab` shows the mode as this program last switched it. `--json` prints the result of `web`, `cli` and `status` as JSON; it never holds the token.

**Files.** JupyterLab shows the folder `~/workspace` of the VM. The same folder is there over SSH, so files go both ways:

```bash
utm-cli put lab notes.txt workspace/notes.txt
utm-cli ssh lab ls workspace
```

**Kernels.** JupyterLab has its own Python, apart from every application. A notebook that should run in an application's environment needs a kernel of that environment. Add one only for an application whose guide says it supports notebooks:

```bash
utm-cli workspace mac kernel app --python /path/in/the/guest/to/python
utm-cli workspace lab kernel app --service <Compose service>
```

`--python` names an interpreter in the guest; it works in every guest. `--service` is for a Linux instance: the kernel runs in a one-off container of that service of the instance's application, with the same image, settings, volumes and devices, and with `~/workspace` mounted. The container publishes no port, and the image must hold Python with `pip`. In both forms `ipykernel` is installed into a folder of its own, not into the application's environment. A kernel name has lower-case letters, digits, dots, hyphens and underscores.

An instance of a base built before the workspace was part of a base has none; the commands say so.

## 8. Measure

`bench` sends one request you declare to a service in the VM: once cold, then five times warm. It records every answer, the numbers under the key you name, the median of the warm runs, how busy the Mac's GPU was meanwhile, and what exactly was measured: the base, the recipe's files, the settings, the request and the digests of the files you list.

```bash
cat > request.json <<'EOF'
{"prompt": "Write a short story about a lighthouse.", "n_predict": 256, "cache_prompt": false, "temperature": 0}
EOF
utm-cli bench llama --url http://127.0.0.1:8080/completion --request request.json --metrics timings \
  --evidence 'offloaded [0-9]+/[0-9]+ layers' --evidence 'model buffer size' \
  --artifact /srv/models/model.gguf --output ~/utm-data/work/bench-llama
```

The result names two different things: what the guest offers (Vulkan through Venus, or Metal with the shim) and what this workload was seen to run on. The second comes from the application's log, the process that answered and the GPU's load, and is `unverified` when they do not settle it, for example when another server than the VM's application answers on that address.

`--metrics timings` reads llama.cpp's own timing object; another service names another key, or none. `--evidence` keeps the lines of the application's log that match a pattern, and a pattern with no match is reported as a failure. A request that fails is reported as failed; nothing is retried with other settings.

## Without the catalog

Every input can be a local path, and then nothing is fetched:

```bash
utm-cli create lab2 --base ~/utm-data/images/debian-13-arm64/r1/debian-13-arm64-r1.utm --app-dir ~/whoami
```

A Linux base on disk is one you built, with its build report (`<base>.build.json`) next to it, or one that `utm-cli base get <base>` unpacked from a verified published archive, with the record of that verification next to it. A macOS base has the manifest of its build next to it. `utm-cli base verify <bundle.utm>` reads every file of a base and compares it with that record.

A base can be built without the catalog as well: [the Linux image builder](linux-image-builder.md) and [the macOS image builder](macos-image-builder.md) show the commands with explicit values.

## Good to know

- **One VM, one identity.** Two VMs never share a UTM identifier, a network address, an SSH key or first-boot data, and a VM is refused before it boots if anything is missing, inherited from the base or shared. A VM you remove and create again under the same name is a new machine.
- **The base is never started.** VMs are clones; the base stays read-only.
- **Models and data.** Keep them outside the VM folder if they matter: `remove` deletes the VM's disk.
- **Machines made in UTM by hand** are listed by UTM, not by `utm-cli list`, and are never touched.
