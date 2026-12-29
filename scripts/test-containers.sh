#!/bin/bash
# Tests logins against real Debian, Ubuntu and Rocky servers in throwaway containers.
# Needs Docker. Everything it starts is removed again at the end.
set -euo pipefail
cd "$(dirname "$0")/.."
work="$PWD/build/containers"; systems=(debian ubuntu rocky)
rm -rf "$work"; mkdir -p "$work"; chmod 700 "$work"
trap 'docker rm -f "${systems[@]/#/bright-ssh-test-}" >/dev/null 2>&1; docker network rm bright-ssh-test >/dev/null 2>&1; rm -rf "$work"' EXIT

for system in "${systems[@]}"; do
  docker build -q -t "bright-ssh-test-$system" -f "Tests/Containers/$system.Dockerfile" Tests/Containers > "$work/$system.build" 2>&1 &
done
for job in $(jobs -p); do wait "$job" || { cat "$work"/*.build; exit 1; }; done

(umask 077; LC_ALL=C tr -dc 'a-zA-Z0-9' < /dev/urandom | head -c 24 > "$work/password" || true
 ssh-keygen -q -t ed25519 -N '' -C '' -f "$work/key")
docker network create bright-ssh-test >/dev/null
for system in "${systems[@]}"; do
  name="bright-ssh-test-$system"
  docker run -d --name "$name" --hostname "$system" --network bright-ssh-test --network-alias "$system" \
    -p 127.0.0.1::22 -p 127.0.0.1::2222 "$name" >/dev/null
  # Passed on stdin, so it never shows up in a process list.
  { printf 'alice:'; cat "$work/password"; echo; } | docker exec -i "$name" chpasswd
  docker exec -i "$name" sh -c 'cat > /home/alice/.ssh/authorized_keys && chown alice /home/alice/.ssh/authorized_keys' < "$work/key.pub"
  echo "$system $(docker port "$name" 22 | sed 's/.*://') $(docker port "$name" 2222 | sed 's/.*://') $(docker exec "$name" cat /etc/ssh/ssh_host_ed25519_key.pub | cut -d' ' -f1,2)"
done > "$work/servers"
cat "$work/servers" | cut -d' ' -f1-3

# Colima's port forwarding loses about 1 connection in 250, so a test that fails gets two more tries.
# The failure is still shown.
BRIGHT_SSH_CONTAINERS="$work" swift test --filter ContainerTests --maximum-repetitions 3 --repeat-until pass "$@"
