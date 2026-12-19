# Client guide: using a VM someone shared with you

You need a computer with OpenSSH (macOS, Linux, Windows 10 or later). Nothing is installed and nothing on your side
accepts connections. For the desktop you also need a viewer: an RDP client for an Ubuntu guest (Windows App on
macOS, Remote Desktop Connection on Windows, Remmina or FreeRDP on Linux) or Screen Sharing for a macOS guest.

## 1. Make a key and send the public half

Run this on your computer. The private key stays there; never send it.

```sh
ssh-keygen -t ed25519 -f ~/.ssh/utm_vm -C "your name"     # choose a passphrase when asked
cat ~/.ssh/utm_vm.pub                                     # send this one line to the owner
ssh-keygen -lf ~/.ssh/utm_vm.pub                          # your key's fingerprint, to confirm with the owner
```

## 2. Receive the profile folder and check it

The owner sends a folder with three small text files. Read them; they are short.

| File | Content |
| --- | --- |
| `ssh_config` | OpenSSH settings only: two host entries and their options |
| `known_hosts` | the public host keys of the control endpoint and of the guest |
| `README.txt` | your grant, its expiry, the fingerprints and the commands |

It holds no private key, no password and no program. If your key is not `~/.ssh/id_ed25519`, change the
`IdentityFile` line in `ssh_config` to your key, for example `~/.ssh/utm_vm`.

**Confirm the fingerprints over another channel** before the first connection: a call, or a message thread you
already trust. Ask the owner to read out the control endpoint's and the guest's fingerprint and compare them with:

```sh
cd <profile-folder>
ssh-keygen -lf known_hosts
```

They must match exactly. Host-key checking stays on in the profile. If SSH ever says a host key changed, stop and
ask the owner; do not delete the line.

## 3. Control the VM

Run every command inside the profile folder. `<vm>` is the VM's name from `README.txt`.

```sh
ssh -F ssh_config <vm>-control status      # power state and whether the guest is ready
ssh -F ssh_config <vm>-control start       # starts it and waits until it is ready (one to two minutes)
ssh -F ssh_config <vm>-control restart
ssh -F ssh_config <vm>-control stop
```

Only these words are accepted. The control endpoint gives no shell on the owner's Mac and no file transfer.

## 4. Shell, API and desktop

These go to the guest's own SSH server, through one fixed stream that the control endpoint carries. The guest
checks your key again.

```sh
ssh -F ssh_config <vm>                                              # shell in the guest

ssh -F ssh_config -N -L 127.0.0.1:18080:127.0.0.1:8080 <vm>         # llama.cpp API, leave it running
curl -s http://127.0.0.1:18080/health                               # in another terminal
curl -s http://127.0.0.1:18080/v1/chat/completions -H 'Content-Type: application/json' \
  -d '{"messages":[{"role":"user","content":"Compute 12 + 30."}],"max_tokens":64}'
```

Desktop, Ubuntu guest (RDP):

```sh
ssh -F ssh_config -N -L 127.0.0.1:13389:127.0.0.1:3389 <vm>         # leave it running
```

Your `README.txt` gives the exact command with a local port of its own for your grant; `13389` and `15900` here are
examples. Open your RDP client at that address. User `llama`, and the desktop password the owner gave you separately.
You get your own Xfce session; it is not the VM's text console.

Desktop, macOS guest (Screen Sharing):

```sh
ssh -F ssh_config -N -L 127.0.0.1:15900:127.0.0.1:5900 <vm>         # leave it running
open vnc://llama@127.0.0.1:15900                                    # on a Mac
```

Sign in as `llama` with the desktop password from the owner. You see and control the guest's one desktop session.

The tunnels listen on your own loopback address only. Which of shell, API and desktop you have is written in
`README.txt`; anything else is refused.

If you installed `utm-cli` yourself, the same things have short forms; they run exactly the commands above:
`utm-cli remote <profile-folder> status|start|stop|restart|ssh|api|desktop`.

## 5. When access ends

At the expiry time, or when the owner revokes the grant, open shells and tunnels close and new connections are
refused with `Permission denied`. Delete the profile folder. If you made the key only for this, delete it too.

## Troubleshooting

| What you see | Meaning |
| --- | --- |
| `Permission denied (publickey)` on `<vm>-control` | Wrong `IdentityFile`, or the grant expired or was revoked |
| `unavailable: the owner's control service is not running` | The owner's Mac is on but the service is stopped; tell the owner |
| Connection times out | The owner's service is stopped, the Mac is off, asleep or offline, or the port is not forwarded |
| `denied: this grant does not include ...` | Your grant has no right to that action |
| `<vm>` closes at once, control works | The VM is stopped: `start` it first |
| `failed: refused: not enough memory ...` on `start` | The owner's Mac is running another VM; ask the owner |
| The desktop types with seconds of delay | Usually the owner's Mac is short of memory; the SSH shell stays usable. Tell the owner |
| `REMOTE HOST IDENTIFICATION HAS CHANGED` | Stop. Ask the owner for a new profile and compare fingerprints again |
| `bind ... Address already in use` for a tunnel | An earlier `ssh -N -L` is still running on your side. After access was cut it forwards to nothing but keeps its local port. Stop it (`pkill -f "<port>:127.0.0.1"`), or use another local port |
| Screen Sharing fails at once, without asking for a password | Your Mac saved a password for the same local address from an earlier VM. Use another local port in the tunnel and in `vnc://`, or delete the saved entry for `127.0.0.1` in Keychain Access. Do not let it remember the password |
| In Screen Sharing, a typed character shows up only with the next key or click | Seen with a macOS guest: the picture trails the input by one event. The SSH shell is not affected |
| Desktop viewer cannot connect | The tunnel command is not running, or the owner has not enabled the desktop |
