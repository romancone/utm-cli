# What utm-cli protects, and what it does not

## The pieces

| Piece | Where | Who can reach it |
| --- | --- | --- |
| Control endpoint | OpenSSH server on one port of the Mac, run by the owner's account | anyone who can reach the port; only granted keys get past it |
| Gate | the forced command of every granted key | a granted key, with one of four words |
| Control service | the owner's login session | the gate and the owner, through a private Unix socket |
| Stream to the guest | one loopback port per grant on the Mac | only that grant's key (`permitopen`), and local users of the Mac |
| Guest SSH | inside the VM | whoever holds a key in the guest's key files, coming through the stream |
| Desktop and API | the guest's loopback | a forward inside an authenticated guest SSH session |

## What a granted key can do

- Ask for `status`, `start`, `stop`, `restart` of its one VM, as far as the grant lists them. The request is parsed
  as one known word and an optional VM name; everything else is refused before any program sees it.
- Open its own fixed stream to that VM's SSH server, if the grant has guest rights. There the guest's SSH server
  authenticates the key again, with the guest's own host key, and applies the guest rights: a terminal only with
  `shell`; forwards only to the desktop and API ports that were granted.

It cannot get a shell on the Mac, run a command there, transfer files to it, forward to any other port (including
the Mac's own SSH, the guest's forwarded SSH port of another VM, or another grant's stream), allocate a terminal,
or use an agent, X11 or a tunnel device. The endpoint's server has all of that switched off, and each key line
starts with `restrict`.

## Revocation and expiry

The stream of a grant runs through the owner's control service, outside the guest. Ending a grant closes its
listener and every open connection there, so shells, tunnels and desktop connections end even if the viewer still
knows the desktop password and whatever the guest does. The key is also removed from the endpoint's key list and
from the guest's granted keys. Expiry is in three places: the service (to the second), the endpoint's key line
(`expiry-time`, enforced by OpenSSH even when the service is not running), and the guest's key line.

After a restart of the service only valid grants are restored. After a restart of the guest its granted keys are
empty until the service has written the valid ones again; it does that only after the guest reports that its own
boot-time key provisioning has finished. There is one writer per key file and no timed wait.

## What is trusted

- **The owner of the Mac** is trusted completely. The owner can open the VM's window in UTM, attach disks, read the
  instance's files and keys, and see everything in the guest. Remote control changes none of that, and nothing here
  claims to hide a guest from its owner.
- **Owner-attached media.** A guest takes the owner's key from the access seed, a small read-only disk the launcher
  attaches. The Ubuntu guest accepts only the drive with the designated serial number, read-only; a writable disk
  that contains seed data is ignored. The macOS guest cannot see such a serial number and accepts one small
  read-only disk with the seed's volume name; whoever can attach a read-only disk to the VM (the owner) can
  therefore give themselves access. Two candidate seeds are refused.
- **A guest administrator.** The guest user may use `sudo`. A person with a guest shell can change the guest's
  firewall, read the desktop password that macOS keeps for automatic login, add keys inside the guest or leave
  processes running. None of that outlives the stream: without a valid grant nothing reaches the guest. Remove an
  instance you no longer trust; do not reuse it for someone else.
- **People sharing one account.** Two grants on the same VM share the guest user. They are separate for control and
  for revocation, not isolated from each other inside the guest.
- **The first contact with a guest** pins its host key on the Mac's own loopback or private network (trust on first
  use). The client gets that key in the profile and should confirm the fingerprint with the owner.

## Network boundaries

- Nothing but the control port needs to be reachable from outside. The guest's SSH is on a loopback port of the Mac
  (Ubuntu) or on UTM's private network (macOS). Desktop and API listen on the guest's loopback.
- Ubuntu with `--network isolated`: QEMU refuses every connection the guest opens. With `outbound`, and always in a
  macOS guest, the guest's own packet filter refuses private, link-local and carrier-NAT addresses, so the guest
  cannot reach the Mac's services or the owner's network. That filter is inside the guest: a guest administrator can
  change it. For a boundary that does not depend on the guest, use `isolated` or a firewall on the Mac.
- A macOS guest's Screen Sharing listens on all of the guest's interfaces; the guest's packet filter lets only SSH
  in. With the filter removed, the port would be reachable from the Mac and from other guests on UTM's private
  network, still behind the desktop password.

## Secrets

- Private keys of clients never leave their computers. The profile contains public host keys only.
- The owner's key for a guest and the desktop password live in the instance's folder with mode 600 and are removed
  with the instance. The desktop password reaches the guest on standard input, never as a command-line argument,
  and is not printed unless asked.
- An image contains no key, no host key and no known password. A macOS image contains a second, disabled account
  that only holds the secure token; its password was random and is not kept anywhere.
