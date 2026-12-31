#!/bin/bash
# "scripts/demo.sh --all [extra servers]" ends up here. Every state the app can show, on made-up servers in Docker.
# Your real ~/.ssh is never read or changed. NO_APP=1 leaves out opening the app. Ctrl-C stops everything.
# ssh mentions the demo folder when a host key has changed, so set DEMO_DIR to a path without your name for screenshots.
#   aurora        works, and has moving numbers         cruncher      64 cores, flat out, memory nearly full
#   media         a disk that's nearly full             backup        idle, with eight disks and no swap
#   lighthouse    needs a reboot, asks for a password   gateway       not Linux
#   inner-db      behind a jump host                    slowpoke      accepts connections, then says nothing
#   staging       refuses the login                     replaced      has another host key than before
#   attic         doesn't answer                        closed-shop   refuses the connection
#   printer-pi    a name that isn't in DNS              one with a very long name
set -euo pipefail
cd "$(dirname "$0")/../.."
extra="${1:-0}"; demo="${DEMO_DIR:-$PWD/build/demo-all}"; base=45100; net=sshine-demo-all
servers=(aurora media backup lighthouse cruncher gateway inner-db staging replaced slowpoke long)
stop() {
  trap - EXIT; kill $(jobs -p) 2>/dev/null || true
  docker rm -f "${servers[@]/#/$net-}" >/dev/null 2>&1 || true; docker network rm "$net" >/dev/null 2>&1 || true
}
stop; trap stop EXIT; trap 'exit 0' INT TERM
rm -rf "$demo"; mkdir -p "$demo/sshine-state"; chmod 700 "$demo"
key() { ssh-keygen -q -t ed25519 -N '' -C '' -f "$demo/$1"; }
key user_key; key host_key; key other_key
public() { cut -d' ' -f1,2 "$demo/$1.pub"; }
(umask 077; LC_ALL=C tr -dc 'a-z0-9' < /dev/urandom | head -c 12 > "$demo/password" || true)

docker image inspect sshine-test-debian >/dev/null 2>&1 || docker build -q -t sshine-test-debian -f Tests/Containers/debian.Dockerfile Tests/Containers >/dev/null
docker build -q -t sshine-demo scripts/demo >/dev/null
docker network create "$net" >/dev/null
number=0
for name in "${servers[@]}"; do
  docker create --name "$net-$name" --hostname "$name" --network "$net" --network-alias "$name" -p "127.0.0.1:$((base + number)):22" sshine-demo >/dev/null
  # Copied rather than mounted, because Docker's machine may not see this folder.
  docker cp -q "$demo/user_key.pub" "$net-$name:/demo/user_key.pub"; docker cp -q "$demo/password" "$net-$name:/demo/password"
  docker start "$net-$name" >/dev/null
  number=$((number + 1))
done
port() { local i; for i in "${!servers[@]}"; do if [[ "${servers[$i]}" == "$1" ]]; then echo $((base + i)); fi; done; }
long=build-runner-eu-central-1-blue-autoscaling-group-worker-07.internal.example.org

host() { printf 'Host %s\n  HostName %s\n  Port %s\n  User %s\n\n' "$1" "$2" "$3" "$4"; }
{
  for entry in aurora:alice media:alice backup:borg lighthouse:alice cruncher:ops gateway:admin staging:deploy replaced:deploy slowpoke:alice; do
    host "${entry%:*}" 127.0.0.1 "$(port "${entry%:*}")" "${entry#*:}"
  done
  host "$long" 127.0.0.1 "$(port long)" deploy
  host attic 192.0.2.44 22 alice; host printer-pi printer.invalid 22 pi; host closed-shop 127.0.0.1 $((base + 99)) alice
  printf 'Host inner-db\n  HostName inner-db\n  User postgres\n  ProxyJump aurora\n\n'
  for ((i = 0; i < extra; i++)); do host "node-$(printf %02d $((i + 1)))" 127.0.0.1 $((base + 100 + i)) alice; done
  printf 'Host *\n  User alice\n  UserKnownHostsFile "%s"\n  GlobalKnownHostsFile /dev/null\n  IdentityFile "%s"\n  IdentitiesOnly yes\n  IdentityAgent none\n' "$demo/known_hosts" "$demo/user_key"
} > "$demo/config"

# An sshd on localhost plays the extra servers. They're online, but nobody can log in.
for ((first = 0; first < extra; first += 16)); do
  { for ((i = first; i < first + 16 && i < extra; i++)); do echo "Port $((base + 100 + i))"; done
    printf 'ListenAddress 127.0.0.1\nHostKey %s\nPidFile none\nAuthorizedKeysFile none\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nUsePAM no\n' "$demo/host_key"
  } > "$demo/sshd_config.$first"
  /usr/sbin/sshd -D -f "$demo/sshd_config.$first" -E "$demo/sshd.log" &
done

{
  for name in "${servers[@]}"; do
    for _ in {1..50}; do docker exec "$net-$name" test -s /etc/ssh/ssh_host_ed25519_key.pub 2>/dev/null && break; sleep 0.1; done
    found="$(docker exec "$net-$name" /usr/bin/cat /etc/ssh/ssh_host_ed25519_key.pub | cut -d' ' -f1,2)"
    if [[ "$name" == replaced ]]; then found="$(public other_key)"; fi
    if [[ "$name" == inner-db ]]; then echo "inner-db $found"; else echo "[127.0.0.1]:$(port "$name") $found"; fi
  done
  for ((i = 0; i < extra; i++)); do echo "[127.0.0.1]:$((base + 100 + i)) $(public host_key)"; done
} > "$demo/known_hosts"

nodes=; for ((i = 0; i < extra; i++)); do nodes+="${nodes:+,}\"node-$(printf %02d $((i + 1)))\""; done
cat > "$demo/sshine-state/state.json" <<JSON
{"pinned":["aurora","media","cruncher"],"groups":[
 {"id":"6F0E8C1A-0000-4000-8000-000000000001","name":"Home","servers":["media","backup","attic","printer-pi","gateway"]},
 {"id":"6F0E8C1A-0000-4000-8000-000000000002","name":"Production","servers":["aurora","lighthouse","inner-db","cruncher","$long"]},
 {"id":"6F0E8C1A-0000-4000-8000-000000000003","name":"Testing","servers":["staging","replaced","slowpoke","closed-shop"${nodes:+,$nodes}]}],
 "loginChecks":["aurora","media","lighthouse","inner-db","cruncher","staging","replaced"],"loginInterval":900,
 "snippets":[{"id":"6F0E8C1A-0000-4000-8000-000000000011","name":"Disk space","command":"df -h"},
 {"id":"6F0E8C1A-0000-4000-8000-000000000012","name":"Who is logged in","command":"w"},
 {"id":"6F0E8C1A-0000-4000-8000-000000000013","name":"Upgrade packages","command":"sudo apt update && sudo apt upgrade"}]}
JSON
echo "Demo folder: $demo"
echo "Ready."
[[ -n "${NO_APP:-}" ]] || open -n build/SSHine.app --args --ssh-dir "$demo"
if ((extra > 0)); then wait; else while sleep 3600; do :; done; fi
