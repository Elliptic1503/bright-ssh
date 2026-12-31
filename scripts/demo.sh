#!/bin/bash
# Runs the app against made-up servers. Your real ~/.ssh is never read or changed.
#   scripts/demo.sh [--logins] [extra servers]     e.g. "scripts/demo.sh 40" for a longer list
# An sshd on localhost plays the servers that are online. Press Ctrl-C to stop it.
# --logins puts throwaway Docker containers behind aurora, lighthouse and staging, so that you can
# log in: aurora with a key, lighthouse with the password in build/demo/password, and staging only
# as alice, to see what happens with a wrong username. lighthouse says it needs a reboot.
# --all shows every state there is, with moving numbers. It needs Docker, and scripts/demo/all.sh lists the servers.
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "${1:-}" == --all ]]; then shift; exec scripts/demo/all.sh "$@"; fi
logins=; if [[ "${1:-}" == --logins ]]; then logins=1; shift; fi
extra="${1:-0}"
demo="$PWD/build/demo"
rm -rf "$demo"; mkdir -p "$demo/conf.d"; chmod 700 "$demo"

key() { ssh-keygen -q -t "$2" -N '' -C "$3" -f "$demo/$1"; }
key host_key ed25519 ''; key host_rsa rsa ''; key other_key ed25519 ''
public() { cut -d' ' -f1,2 "$demo/$1.pub"; }

base=42300; ports=6
# sshd accepts at most 16 ports, so longer lists need more than one.
for ((first = 0; first < ports + extra; first += 16)); do
  for ((i = first; i < first + 16 && i < ports + extra; i++)); do echo "Port $((base + i))"; done > "$demo/sshd_config.$first"
  cat >> "$demo/sshd_config.$first" <<CONF
ListenAddress 127.0.0.1
HostKey $demo/host_key
HostKey $demo/host_rsa
PidFile none
AuthorizedKeysFile none
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
CONF
done

if [[ -n "$logins" ]]; then
  trap 'docker rm -f sshine-demo-{aurora,lighthouse,staging} >/dev/null 2>&1' EXIT
  # Left over if the last run was killed.
  docker rm -f sshine-demo-{aurora,lighthouse,staging} >/dev/null 2>&1 || true
  key user_key ed25519 ''
  (umask 077; LC_ALL=C tr -dc 'a-z0-9' < /dev/urandom | head -c 12 > "$demo/password" || true)
  # Starts a container and prints its port and host key.
  container() {
    docker build -q -t "sshine-test-$2" -f "Tests/Containers/$2.Dockerfile" Tests/Containers >/dev/null
    docker run -d --name "sshine-demo-$1" --hostname "$1" -p 127.0.0.1::22 "sshine-test-$2" >/dev/null
    { printf 'alice:'; cat "$demo/password"; echo; } | docker exec -i "sshine-demo-$1" chpasswd
    if [[ "$1" != lighthouse ]]; then
      docker exec -i "sshine-demo-$1" sh -c 'cat > /home/alice/.ssh/authorized_keys && chown alice /home/alice/.ssh/authorized_keys' < "$demo/user_key.pub"
    fi
    echo "$(docker port "sshine-demo-$1" 22 | sed 's/.*://') $(docker exec "sshine-demo-$1" cat /etc/ssh/ssh_host_ed25519_key.pub | cut -d' ' -f1,2)"
  }
  aurora="$(container aurora debian)"; lighthouse="$(container lighthouse ubuntu)"; staging="$(container staging rocky)"
  docker exec sshine-demo-lighthouse touch /run/reboot-required
fi

host() { printf 'Host %s\n  HostName %s\n  Port %s\n  User %s\n\n' "$1" "$2" "$3" "$4"; }
{
  echo "Include $demo/conf.d/*.conf"
  host aurora 127.0.0.1 "$([[ -n "$logins" ]] && echo "${aurora%% *}" || echo $((base + 0)))" alice
  host "media jellyfin" 127.0.0.1 $((base + 1)) alice
  host backup 127.0.0.1 $((base + 2)) borg
  if [[ -n "$logins" ]]; then host lighthouse 127.0.0.1 "${lighthouse%% *}" alice; else host lighthouse 127.0.0.1 $((base + 3)) ops; fi
  host attic 192.0.2.44 22 alice
  host printer-pi printer.invalid 22 pi
  printf 'Host inner-db\n  HostName 10.20.0.5\n  User postgres\n  ProxyJump lighthouse\n\n'
  printf 'Host *.example.org\n  User alice\n\n'
  # Options don't reach the second ssh that a jump host needs, so the config repeats this one.
  # Without a user, the list would show your own username, also in screenshots.
  printf 'Host *\n  User alice\n  UserKnownHostsFile "%s"\n  GlobalKnownHostsFile /dev/null\n' "$demo/known_hosts"
  if [[ -n "$logins" ]]; then printf '  IdentityFile "%s"\n  IdentitiesOnly yes\n' "$demo/user_key"; fi
} > "$demo/config"
{
  host staging 127.0.0.1 "$([[ -n "$logins" ]] && echo "${staging%% *}" || echo $((base + 4)))" deploy
  host replaced 127.0.0.1 $((base + 5)) deploy
  for ((i = 0; i < extra; i++)); do host "node-$(printf %02d $i)" 127.0.0.1 $((base + ports + i)) admin; done
} > "$demo/conf.d/work.conf"
{
  # With --logins, containers take the place of ports 0, 3 and 4. Their keys would show up as servers without a name.
  for i in $([[ -n "$logins" ]] && echo 1 2 || echo 0 1 2 3 4); do echo "[127.0.0.1]:$((base + i)) $(public host_key)"; done
  if [[ -n "$logins" ]]; then
    for entry in "$aurora" "$lighthouse" "$staging"; do echo "[127.0.0.1]:${entry%% *} ${entry#* }"; done
  fi
  echo "[127.0.0.1]:$((base + 1)) $(public host_rsa)"
  echo "[127.0.0.1]:$((base + 5)) $(public other_key)"
  echo "github.com $(public other_key)"
  echo "wiki.example.org,192.0.2.80 $(public other_key)"
  echo "[git.example.org]:2222 $(public other_key)"
  echo "@cert-authority *.corp.example $(public other_key)"
} > "$demo/known_hosts"
{ echo "secret-one.example.org $(public other_key)"; echo "secret-two.example.org $(public other_key)"; } > "$demo/hashed"
ssh-keygen -q -H -f "$demo/hashed" >/dev/null 2>&1; cat "$demo/hashed" >> "$demo/known_hosts"; rm -f "$demo/hashed" "$demo/hashed.old"
mkdir -p "$demo/sshine-state"
cat > "$demo/sshine-state/state.json" <<'JSON'
{"groups":[{"id":"6F0E8C1A-0000-4000-8000-000000000001","name":"Home","servers":["aurora","media","backup","attic","printer-pi"]},
{"id":"6F0E8C1A-0000-4000-8000-000000000002","name":"Work","servers":["staging","lighthouse","inner-db","replaced"]}],"hidden":["github.com"]}
JSON

for config in "$demo"/sshd_config.*; do /usr/sbin/sshd -D -f "$config" -E "$demo/sshd.log" & done
trap 'kill $(jobs -p) 2>/dev/null; [[ -z "$logins" ]] || docker rm -f sshine-demo-{aurora,lighthouse,staging} >/dev/null 2>&1' EXIT
echo "Demo folder: $demo"
[[ -n "${NO_APP:-}" ]] || open -n "build/SSHine.app" --args --ssh-dir "$demo"
wait
