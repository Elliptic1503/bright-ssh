FROM debian:13-slim
RUN apt-get update -q && apt-get install -qy --no-install-recommends openssh-server && rm -rf /var/lib/apt/lists/*
COPY setup.sh /setup.sh
RUN sh /setup.sh
CMD ["/usr/sbin/sshd", "-D", "-e"]
