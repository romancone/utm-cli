# Owner guide: sharing one VM

Everything here runs on the Mac that has the VM, in your own account. Example values: the VM is called `demo`, the
control port is `7777`, and clients dial `vm.example.org`.

Every command block can be pasted into zsh as it is. Values you choose are shell variables set at the top of a
block; a later block in the same terminal reuses them. Two terminals are used: one runs the access service in the
foreground, the other is for everything else.

## What must be true while people use it

- The Mac is on and awake. The control service keeps it awake while it runs (`caffeinate`), and lets it sleep again
  when it stops.
- You are logged in at the Mac. UTM is a desktop application and runs in your login session; the service asks UTM
  to start and stop the VM. After a restart of the Mac, log in again (or use automatic login, which is your choice).
- macOS has allowed the program that runs the service to control UTM (System Settings, Privacy & Security,
  Automation). The first request shows the question once. `utm-cli doctor` tells you whether it is allowed.
- UTM may show the VM's window on the Mac. You are the owner: you can always look at that console. Remote people
  never see the Mac's own screen.

## Memory

`utm-cli` keeps memory for the Mac itself: 10 GiB on a Mac with 16 GiB or more, half of the memory on a smaller
one. An instance gets what its image asks for, but not more than fits beside that reserve (6 GiB on a 16 GiB Mac),
and `instance start` refuses a start that would break the rule. A Mac that swaps makes every guest slow, and a
remote desktop first: typing lags by seconds. Change one instance with `utm-cli instance memory demo 6144` or
`--memory` at creation, start once anyway with `--overcommit`, or set the reserve with the environment variable
`UTM_CLI_HOST_RESERVE_MIB`.

## 1. Prepare the VM

```sh
IMAGE="llama.cpp-ubuntu-26.04-v1.1.1-r4"
MODEL="$HOME/Downloads/model.gguf"
utm-cli instance create demo --image "$IMAGE" --network isolated
utm-cli instance start demo
utm-cli model add demo "$MODEL"
utm-cli verify demo
```

`IMAGE` is a name from `utm-cli image list`; for a macOS guest it is `llama.cpp-macos-27-v1.1.1-r5`, without
`--network`.

`--network isolated` (the default, Ubuntu guests) lets the guest open no connection at all: not to the Mac, not to
your network, not to the internet. `--network outbound` lets it reach the internet; the guest's own firewall then
still refuses private addresses. A macOS guest uses UTM's shared network and its own packet filter; see
[security.md](security.md) for what that does and does not cover.

## 2. Set up the control endpoint (once)

In the first terminal:

```sh
ENDPOINT="vm.example.org:7777"
utm-cli access init --port 7777 --endpoint "$ENDPOINT"
utm-cli access serve
```

`init` makes a host key and writes the settings of a separate SSH server. It changes nothing else: Remote Login
stays as it is, the firewall and the router are not touched. `serve` starts that server on the port, as your user,
without root. It runs in the foreground: leave this terminal open, and stop it with Ctrl-C when you are done. Run
every later command of this guide in a second terminal.

- **Internet clients.** Forward TCP port 7777 on your router to this Mac yourself. Forward nothing else: not the
  Mac's own SSH, not Screen Sharing, not the guest's ports.
- **Same network.** Use the Mac's name or address as the endpoint. To listen on one address only, add
  `--listen <address of this Mac>`.
- **Tailscale (optional).** If you already use a tailnet, pass the Mac's tailnet name as the endpoint and its
  tailnet address to `--listen`. `utm-cli` does not set up or change Tailscale.
- If the macOS firewall asks whether `sshd` may accept incoming connections, that is this server.

To keep the service running whenever you are logged in, instead of `serve` in a terminal:

```sh
utm-cli access service install
utm-cli access service status
```

This installs a LaunchAgent in your account; `utm-cli access service uninstall` removes it.

## 3. Grant access to one person

Ask the person for their **public** key (one line starting with `ssh-ed25519`), and confirm its fingerprint with
them over a call or a message thread you trust: `ssh-keygen -lf their-key.pub`.

```sh
KEY="$HOME/Downloads/alex.pub"
PROFILE="$HOME/Desktop/demo-for-alex"
ssh-keygen -lf "$KEY"
utm-cli access grant demo --key "$KEY" --label Alex --expires 2h --control status,start,stop,restart --guest shell,desktop,api
GRANT="$(utm-cli access list | awk -F '\t' '$2 == "active" && $4 == "Alex" { print $1 }')"
utm-cli access profile "$GRANT" --output "$PROFILE"
```

`grant` prints the grant's identifier; the `GRANT=` line reads it back from `utm-cli access list` by the label, so
later blocks can use `"$GRANT"`.

- `--control` is what they may ask the Mac to do with this VM. `--guest` is what their key may do inside the guest:
  `shell`, the `desktop` tunnel, the `api` tunnel. Either can be `none`.
- One key, one grant, one VM, one expiry. Creating, removing and sharing VMs stay with you.
- Send the profile folder. It holds two public host keys and OpenSSH settings: no secret. Then read the two
  fingerprints that `profile` printed to the person over the other channel (`utm-cli access fingerprint` shows the
  control endpoint's again).

A guest shell is an administrator of that guest (the guest user may use `sudo`). Give `shell` only to someone you
would let administer the VM. `desktop` and `api` without `shell` give tunnels only.

## 4. The desktop

```sh
utm-cli desktop enable demo
utm-cli desktop status demo --print
```

`enable` switches the guest's desktop service on and sets a fresh password. `status --print` shows that password,
to pass to the viewer over the other channel.

- The desktop password is made new for this instance, kept in the instance's private folder and sent to the guest
  on standard input. It is not an SSH credential: the guest's SSH accepts keys only.
- **Ubuntu.** Xfce over RDP, a separate session for the user `llama`, listening on the guest's loopback only.
- **macOS.** Screen Sharing of the guest's own desktop session, one controller at a time, for your own use from
  your second device. Restart the instance after `enable` (`utm-cli instance restart demo`): the new password
  takes effect for automatic login at the next start. If `status` says `permission=missing`, see below.

### macOS: the one-time permission step

macOS lets Screen Sharing capture the screen and send input only after a person has used its switch in System
Settings. An image whose build included that step (recipe `v1.1.1-r5` and later, built without
`SCREEN_SHARING_GRANT=skip`) carries the permission into every instance: `desktop enable` then reports
`permission=granted` and there is nothing to do here. If it reports `permission=missing`, do the step once for
that instance, at the Mac, after `desktop enable` has set the password:

1. `utm-cli instance restart demo`, then open the VM's window in UTM. The guest logs in by itself.
2. In the guest: System Settings, General, Sharing. Switch **Screen Sharing off, then on again**. It shows On
   already, because `enable` started the service; the permission is granted only when you use the switch.
3. When it asks for a password: user `llama` and the instance's desktop password
   (`utm-cli desktop status demo --print`). Typing it is error-prone when your keyboard layout differs from the
   guest's (US). To paste instead, put it on the guest's clipboard and press Cmd-V in the guest:
   `tr -d '\n' < ~/.utm-cli/instances/demo/access/desktop-credential | utm-cli ssh demo 'sudo launchctl asuser $(id -u) sudo -u llama pbcopy'`
4. `utm-cli desktop enable demo` must now report `permission=granted`. It keeps the password and limits access to
   the user `llama` again.

The permission stays with that instance across restarts. Nothing else needs the window afterwards.

## 5. While people are connected

```sh
utm-cli access list
utm-cli access sessions
utm-cli access disconnect "$GRANT"
```

`list` shows the grants and their state, `sessions` the open streams per grant. `disconnect` cuts a grant's open
streams and leaves the grant valid: the person can connect again.

## 6. End access

When the person is done, or at any moment you choose:

```sh
utm-cli access revoke "$GRANT"
utm-cli access list
```

Revoking cuts the person's shells, tunnels and desktop connection within about a second, removes their key from
the control endpoint and from the guest, and leaves every other grant connected. Expiry does the same by itself,
whether or not anyone is connected, and also when the service was restarted in between: only valid grants are
restored at start.

After revoking a desktop viewer, change the desktop password: `utm-cli desktop enable demo --new-credential`
(and restart a macOS instance afterwards).

## 7. Clean up

After every grant is revoked or has expired:

```sh
ID="$(utm-cli instance list | awk -F '\t' '$1 == "demo" { print $4 }')"
utm-cli desktop disable demo
utm-cli instance stop demo
utm-cli instance remove demo --confirm "$ID"
```

`remove` needs the instance's identifier, which the `ID=` line reads from `utm-cli instance list`; a name alone is
not enough. Then stop the service: Ctrl-C in the first terminal, or `utm-cli access service uninstall` if you
installed it. Last, remove the port forward on your router.

## Troubleshooting

| What you see | What to do |
| --- | --- |
| `UTM refused the request: ... not allowed to control UTM` | Allow it under Privacy & Security, Automation, then retry |
| `UTM does not list instance ...` | Open UTM. If it was removed there by hand: `open "$HOME/.utm-cli/instances/demo/vm.utm"` |
| `was not ready after 300 s` | Look at the VM's window in UTM. `utm-cli ssh demo` works as soon as SSH answers |
| A client gets `unavailable` | The service is not running: `utm-cli access service status`, `utm-cli access serve` |
| A client times out | The service is stopped (with the macOS firewall in stealth mode a closed port does not answer), the port forward, the `--listen` address, or the Mac is asleep or logged out |
| Log of the service | `~/.utm-cli/access/serve.log` (requests, grants, streams) and `sshd.log` (the SSH server) |
| `refused: not enough memory to start ...` | Another instance is running. Stop it, or see "Memory" above |
| `the control service is already running` | A second `serve`. `utm-cli access service status` shows which one |
