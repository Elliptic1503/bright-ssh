#!/bin/bash
# Turns a container into the server it's named after, then runs sshd.
set -e
host="$(hostname)"
rm -f /.dockerenv /usr/bin/systemd-detect-virt
eval "$(pretend --shell)"
printf 'PRETTY_NAME="%s"\nID=%s\n' "$DISTRO" "$ID" > /etc/os-release
# The kernel that's installed. If it's the one that runs, no reboot is needed.
mkdir -p /boot && touch "/boot/vmlinuz-$KERNEL"
if [ -n "$REBOOT" ]; then touch /run/reboot-required; printf '%s\n' $REBOOT > /run/reboot-required.pkgs; fi
for user in borg ops deploy pi admin postgres; do id "$user" >/dev/null 2>&1 || useradd -m -s /bin/bash "$user"; done
for home in /home/*; do
  user="$(basename "$home")"; mkdir -p "$home/.ssh"
  [ "$host" = staging ] || cp /demo/user_key.pub "$home/.ssh/authorized_keys"
  mkdir -p "$home/sites/example.org" "$home/backups" "$home/logs"
  printf '<!doctype html>\n<title>Example</title>\n' > "$home/sites/example.org/index.html"
  head -c 482000 /dev/zero > "$home/backups/db-2026-12-30.sql.gz"; head -c 479000 /dev/zero > "$home/backups/db-2026-12-29.sql.gz"
  for i in $(seq 1 60); do echo "192.0.2.$((i * 4 % 250)) - - \"GET /page/$i HTTP/2\" 200 $((i * 731 % 9000))"; done > "$home/logs/access.log"
  printf '#!/bin/sh\nset -e\ngit pull --ff-only\nsystemctl reload web\n' > "$home/deploy.sh"; chmod 755 "$home/deploy.sh"
  touch "$home/.hushlogin"; chown -R "$user" "$home"; chmod 700 "$home/.ssh"
  # Only the sender of the password file knows it, and only lighthouse asks for one.
  printf '%s:' "$user" | /usr/bin/cat - /demo/password | chpasswd
done
case "$host" in
  lighthouse) ;;
  *) sed -i 's/^PasswordAuthentication yes/PasswordAuthentication no/' /etc/ssh/sshd_config ;;
esac
if [ "$host" = slowpoke ]; then
  # Answers the phone but never says a word, so a login hangs.
  exec perl -MIO::Socket::INET -e '$s = IO::Socket::INET->new(LocalPort => 22, Listen => 50, ReuseAddr => 1) or die $!; while ($c = $s->accept) { push @c, $c }'
fi
exec /usr/sbin/sshd -D -e
