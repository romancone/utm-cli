# Remote access

One person per VM starts it, uses it and stops it from another computer with nothing but OpenSSH. The same steps
and the same rules apply to an Ubuntu, a Debian and a macOS guest. Local use needs none of this: no service runs unless you
enable it.

## What it is made of

| Part | Where | Reached by |
| --- | --- | --- |
| Control endpoint | an OpenSSH server your own account runs on one port of the Mac | anyone who can reach the port; only granted keys get past it |
| Gate | the forced command of every granted key | that key, with `status`, `start`, `stop` or `restart` |
| Control service | `utm-cli access serve`, in your login session | the gate and your own commands, over a private Unix socket |
| Stream to the guest | one loopback port per grant on the Mac | only that grant's key |
| Guest SSH | inside the VM, with its own host key | the same key, authenticated again by the guest |
| Desktop and applications | the guest's loopback | a forward inside the guest SSH session |

The service asks stock UTM to start and stop the VM through its scripting interface. There is no other daemon, no
relay, no VPN and no account service; SSH is the system's own.

## Rules

- A remote user is the fingerprint of one SSH public key. A key has one VM and a VM has one key at a time; a
  second assignment in either direction is refused until the first is revoked. Two keys are two users, whoever
  holds them.
- The user may ask for status, start, stop and restart of that VM, and is its administrator inside the guest.
  The Mac gives no shell, no terminal, no file transfer and no forward except the user's own stream. A stop asks
  the guest to shut down; a remote user cannot cut its power.
- Creating and removing VMs, the Mac itself and every grant stay with you.
- A grant lasts until you revoke it, or until the time given with `--expires`. Either way its open connections
  are closed at once, new ones are refused, and the VM keeps the power state it had.
- You are trusted. You can open the VM's window in UTM at any time and read its disk. The service shows you who
  is assigned which VM and when connections were opened, never what they carry.

## Owner: set up once

```sh
utm-cli access init --endpoint 192.168.1.20:7777      # the address users dial; --port and --listen change where this Mac listens
utm-cli access enable                                 # or: utm-cli access serve, in a terminal
utm-cli access diagnose
```

`init` makes a host key and the settings of a separate SSH server under `~/utm-data/access`. Remote Login, the
firewall and the router are not touched. `enable` writes `~/Library/LaunchAgents/utm-cli.access.plist` and loads
it: the service then runs whenever you are logged in, with the terminal closed. `disable` stops it and keeps it
off at login, `remove` deletes the LaunchAgent, `status` and `diagnose` say what runs and what does not.

What must be true while people use it:

- You are logged in at the Mac. UTM is a desktop application; the service asks it to start and stop VMs in your
  session. After a logout or a restart of the Mac nothing is reachable until you log in again.
- macOS has allowed the program to control UTM. The first request shows the question once; `diagnose` reports it.
- The Mac is awake. The service holds it awake while it runs.
- macOS may ask once whether `utm-cli` may find devices on your local network. Allow it: a macOS guest is
  reached at an address of UTM's shared network. A Linux guest is reached on the Mac's loopback and needs none.
- UTM opens a window for a VM it starts. `utm-cli` minimizes it once the guest answers and closes it when the VM
  has stopped; UTM offers no start without one.

### Routes

| Route | `--endpoint` | What you do |
| --- | --- | --- |
| Same network | the Mac's LAN address or name, and the port | nothing else |
| Internet | your router's public address or name, and the outside port | forward that one TCP port to the Mac's port yourself |
| A private network you already use | the Mac's address there | pass that address to `--listen` to accept only from it |

Forward nothing but the control port: not Remote Login, not Screen Sharing, not a guest's port. A profile names
its route in `ssh_config` and `README.txt`. To hand the same grant out for another route, make another profile:
`utm-cli access profile lab --output <folder> --endpoint <address:port>`.

## Owner: grant, watch, revoke

```sh
utm-cli start lab && utm-cli stop lab                 # once, so the guest's host key is known
utm-cli access grant lab --key alex.pub --label Alex --expires 7d
utm-cli access profile lab --output lab-for-alex
utm-cli access list                                   # VMs, assigned users, open connections and since when
```

Compare the key's fingerprint with its holder first (`ssh-keygen -lf alex.pub`). Send the profile folder and read
the endpoint's and the guest's fingerprints to the user over another channel. To end it, `utm-cli access revoke lab`
(or `revoke <fingerprint>`). `revoke` and an expiry report what
happened: how many connections were closed, that the guest no longer lists the key, and the VM's power state.
The same key granted the same VM again keeps its profile.

## User

```sh
ssh-keygen -lf known_hosts                            # must match what the owner read out
ssh -F ssh_config lab-control status                  # power, guest and application, each on its own line
ssh -F ssh_config lab-control start
ssh -F ssh_config lab                                 # shell in the guest
ssh -F ssh_config -N -L 127.0.0.1:18080:127.0.0.1:8080 lab      # any port of the guest's loopback
ssh -F ssh_config lab-control restart
ssh -F ssh_config lab-control stop
```

Set `IdentityFile` in `ssh_config` to your private key first and run the commands inside the folder.

### Desktop

The desktop is the guest's own, switched on by its administrator and reached through a tunnel; it never listens
outside the guest.

- **macOS guest, Screen Sharing.** In the guest shell: `sudo /usr/local/libexec/utm-base/utm-base-desktop enable`.
  Then `ssh -F ssh_config -N -L 127.0.0.1:15900:127.0.0.1:5900 lab` and open `vnc://127.0.0.1:15900`. Sign in as
  `vmuser` with the guest's own password, which its administrator reads with `cat /var/db/utm-base/credential`.
  Every start of a macOS guest installs a small agent in its desktop session (`~/Library/LaunchAgents/utm-cli.screen-refresh.plist`)
  that alternates one corner pixel while Screen Sharing is on: without it Screen Sharing shows a typed character
  only with the next key or click.
- **Ubuntu or Debian guest, RDP.** A Linux base has no desktop. Its administrator installs one, for example
  `sudo apt-get update && sudo apt-get install xrdp xorgxrdp xfce4 dbus-x11`, sets `port=tcp://127.0.0.1:3389` in `/etc/xrdp/xrdp.ini`,
  writes `xfce4-session` to `~/.xsession`, restarts `xrdp` and sets a password for the guest's account with
  `sudo passwd vmuser` (`ubuntu` in a VM created with an earlier version). Then
  `ssh -F ssh_config -N -L 127.0.0.1:13389:127.0.0.1:3389 lab` and an RDP client at `127.0.0.1:13389`.

### Workspace

A VM of a base built with version 0.5.0 or later carries JupyterLab, off. Like the desktop it is the guest's own,
switched by its administrator, and it listens on the guest's loopback only.

- In the guest shell: `utm-workspace on` enables it and `utm-workspace off` disables it; `utm-workspace status`
  shows the mode. `utm-workspace token` prints the VM's own token: it is made in the guest and is not part of the
  profile.
- Then `ssh -F ssh_config -N -L 127.0.0.1:18888:127.0.0.1:8888 lab`, open `http://127.0.0.1:18888/lab` and paste
  the token. Files are in `~/workspace` of the guest.

On the Mac, the owner's `utm-cli workspace <name> web`, `cli`, `status` and `token` do the same for a local
browser; see [the walkthrough](walkthrough.md#7-workspace).

## Limits

- One user per VM. Sharing one VM among several people is not offered.
- In a guest's SSH key list the service adds, replaces and removes one entry, marked `utm-cli-access`. Every
  other entry, with its options, stays as its administrator left it.
- Ending a grant closes the path this service gave: the grant's stream. A guest administrator can have left
  processes or accounts behind, or opened a connection of their own from inside the guest to somewhere else;
  ending the grant does not stop those. Do not hand a used VM to someone else.
- The endpoint's host key and each guest's host key are pinned apart in the profile. The guest's was learned on
  the Mac itself at the VM's first start.
- Nothing runs after you log out or before you log in.
