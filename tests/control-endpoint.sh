#!/bin/sh
# control-endpoint.sh [path-to-utm-cli]: runs the real control service with this system's own OpenSSH on a loopback
# port and checks, as a remote client would, what a grant can and cannot do. No VM and no UTM are needed: the
# grants point at an instance record that has no VM behind it, so "status" answers and "start" fails cleanly.
# Everything lives in one new folder under the home directory (sshd refuses key files below a world-writable
# folder) and is removed at the end.
set -u
U=${1:-.build/release/utm-cli}; U=$(cd "$(dirname "$U")" && pwd)/$(basename "$U")
[ -x "$U" ] || { echo "no utm-cli at $U (build it first: swift build -c release)"; exit 2; }
T=$(mktemp -d "$HOME/.utm-cli-test.XXXXXX") || exit 2
export UTM_CLI_HOME="$T/home"
pass=0; fail=0
ok() { pass=$((pass+1)); echo "ok   $1"; }
no() { fail=$((fail+1)); echo "FAIL $1"; }
t() { name=$1; want=$2; shift 2; out=$("$@" 2>&1 </dev/null); rc=$?; if [ "$rc" = "$want" ]; then ok "$name"; else no "$name (exit $rc, wanted $want: $(echo "$out" | tail -1))"; fi; }
tm() { name=$1; pat=$2; shift 2; out=$("$@" 2>&1 </dev/null); if echo "$out" | grep -q -E "$pat"; then ok "$name"; else no "$name (got: $(echo "$out" | tail -1))"; fi; }
stop() { [ -f "$UTM_CLI_HOME/access/serve.pid" ] && kill "$(cat "$UTM_CLI_HOME/access/serve.pid")" 2>/dev/null; i=0; while [ -f "$UTM_CLI_HOME/access/serve.pid" ] && [ $i -lt 50 ]; do sleep 0.1; i=$((i+1)); done; }
start() { "$U" access serve >/dev/null 2>&1 & i=0; until "$U" access service status 2>/dev/null | grep -q "control service *running"; do i=$((i+1)); [ $i -gt 100 ] && { echo "the service did not start"; cat "$UTM_CLI_HOME/access/serve.log"; exit 1; }; sleep 0.1; done; }
trap 'stop; rm -rf "$T"' EXIT INT TERM

PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
mkdir -p "$UTM_CLI_HOME/instances/vm" "$T/c"; chmod 700 "$UTM_CLI_HOME" "$T"
cat > "$UTM_CLI_HOME/instances/vm/instance.json" <<J
{"name":"vm","id":"00000000-0000-4000-8000-000000000001","guest":"ubuntu-26.04","recipe":"llama.cpp/ubuntu-26.04/test","image":"none","imageDigest":"0","mac":"02:00:00:00:00:01","sshPort":1,"network":"isolated","created":"2030-01-01T00:00:00Z","desktop":false}
J
for k in a b c x; do ssh-keygen -q -t ed25519 -N '' -C "key-$k" -f "$T/c/$k"; done
"$U" access init --port "$PORT" --listen 127.0.0.1 --endpoint "127.0.0.1:$PORT" >/dev/null || { echo "init failed"; exit 1; }
start
prof() { # <key> <grant>: a profile folder for that grant with the client's own key
  "$U" access profile "$2" --output "$T/c/p-$1" >/dev/null && sed -i '' "s|~/.ssh/id_ed25519|$T/c/$1|" "$T/c/p-$1/ssh_config"; }
gid() { "$U" access list | awk -F'\t' -v l="$1" '$4==l{print $1}' | tail -1; }
S() { k=$1; shift; ( cd "$T/c/p-$k" && ssh -F ssh_config -o ConnectTimeout=5 "$@" ); }

echo "# a grant with control rights only"
"$U" access grant vm --key "$T/c/a.pub" --label A --expires 1h --guest none >/dev/null; GA=$(gid A); prof a "$GA"
tm "status is answered"                       "^power: " S a vm-control status
tm "help names the VM and the rights"         "control: status, start, stop, restart" S a vm-control
t  "start fails cleanly without a VM"         1   S a vm-control start
t  "an unknown word is refused"               2   S a vm-control 'cat /etc/passwd'
t  "shell metacharacters are refused"         2   S a vm-control 'status; id'
t  "another VM is denied"                     77  S a vm-control status other
tm "no terminal"                              "PTY allocation request failed|shell request failed" S a -tt vm-control
tm "no forwarding to the Mac's own SSH port"  "prohibited|forwarding failed" S a -W 127.0.0.1:22 vm-control
tm "no forwarding at all without guest rights" "prohibited|forwarding failed" S a -W 127.0.0.1:42600 vm-control
t  "no file transfer subsystem"               2   S a -s vm-control sftp
if ( cd "$T/c/p-a" && sed "s|$T/c/a|$T/c/x|" ssh_config > x_config && ssh -F x_config -o ConnectTimeout=5 vm-control status ) 2>&1 </dev/null | grep -q "Permission denied"; then ok "a key without a grant is refused"; else no "a key without a grant is refused"; fi
grep -q "ProxyJump\|ProxyCommand" "$T/c/p-a/ssh_config" && no "a control-only profile has no guest route" || ok "a control-only profile has no guest route"

echo "# a second key with guest rights: its own fixed forward and nothing else"
"$U" access grant vm --key "$T/c/b.pub" --label B --expires 1h --control status --guest shell >/dev/null; GB=$(gid B)
RP=$(sed -n 's/.*permitopen="127.0.0.1:\([0-9]*\)".*/\1/p' "$UTM_CLI_HOME/access/authorized_keys" | head -1)
mkdir "$T/c/p-b"; sed "s|$T/c/a|$T/c/b|" "$T/c/p-a/ssh_config" > "$T/c/p-b/ssh_config"; cp "$T/c/p-a/known_hosts" "$T/c/p-b/"
tm "the grant's own forward is permitted (no guest behind it here)" "closed|Connection reset|UNKNOWN|^$" S b -W "127.0.0.1:$RP" vm-control
S b -W "127.0.0.1:$RP" vm-control 2>&1 </dev/null | grep -q "prohibited" && no "the grant's own forward is not prohibited" || ok "the grant's own forward is not prohibited"
tm "any other forward is prohibited"          "prohibited|forwarding failed" S b -W "127.0.0.1:$((RP+1))" vm-control
t  "an action outside the grant is denied"    77  S b vm-control stop
tm "the same key cannot get a second grant"   "already has an active grant" "$U" access grant vm --key "$T/c/b.pub" --label B2 --expires 1h

echo "# expiry holds across a service restart, with no client connected"
"$U" access grant vm --key "$T/c/c.pub" --label C --expires "$(date -u -v+8S +%Y-%m-%dT%H:%M:%SZ)" --guest none >/dev/null
mkdir "$T/c/p-c"; sed "s|$T/c/a|$T/c/c|" "$T/c/p-a/ssh_config" > "$T/c/p-c/ssh_config"; cp "$T/c/p-a/known_hosts" "$T/c/p-c/"
tm "a short grant works at first"             "^power: " S c vm-control status
stop; sleep 9; start
tm "after the restart only valid grants are restored" "2 valid grant\(s\) restored, 1 ended" tail -1 "$UTM_CLI_HOME/access/serve.log"
tm "the expired key is refused"               "Permission denied" S c vm-control status
tm "the list shows it as expired"             "expired" sh -c "'$U' access list | grep '	C	'"
tm "a valid grant still works after the restart" "^power: " S a vm-control status

echo "# revocation ends one grant and leaves the other"
"$U" access revoke "$GA" >/dev/null
tm "the revoked key is refused"               "Permission denied" S a vm-control status
tm "the other grant still works"              "^power: " S b vm-control status
grep -q "key-a" "$UTM_CLI_HOME/access/authorized_keys" && no "the revoked key is gone from the key list" || ok "the revoked key is gone from the key list"
echo "junk" >> "$UTM_CLI_HOME/access/authorized_keys"; sleep 2.5
[ "$(grep -c . "$UTM_CLI_HOME/access/authorized_keys")" = 1 ] && ok "a key list changed from outside is rewritten from the grants" || no "a key list changed from outside is rewritten from the grants"

echo "# stopping the service closes the endpoint"
stop
nc -z 127.0.0.1 "$PORT" 2>/dev/null && no "the port is closed" || ok "the port is closed"
[ ! -e "$UTM_CLI_HOME/access/control.sock" ] && ok "the control socket is gone" || no "the control socket is gone"
echo; echo "passed: $pass   failed: $fail"
[ "$fail" = 0 ]
