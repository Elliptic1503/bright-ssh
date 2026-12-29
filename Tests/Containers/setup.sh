# Runs inside the image. The password is set when a container starts, and is different every time.
set -e
useradd -m -s /bin/bash alice
mkdir -p /run/sshd /home/alice/.ssh
chown alice /home/alice/.ssh && chmod 700 /home/alice/.ssh
ssh-keygen -A
rm -f /etc/ssh/sshd_config.d/*.conf
cat > /etc/ssh/sshd_config <<CONF
# Port 22 asks for a password itself. Port 2222 lets PAM ask, as some systems do.
Port 22
Port 2222
UsePAM yes
PermitRootLogin no
PasswordAuthentication yes
KbdInteractiveAuthentication no
PerSourcePenalties no
# The tests log in many times at once. Some versions read a plain "100" as 10:30:100.
MaxStartups 100:30:200
Subsystem sftp internal-sftp
LogLevel VERBOSE
Match LocalPort 2222
  PasswordAuthentication no
  KbdInteractiveAuthentication yes
CONF
/usr/sbin/sshd -t
