FROM rockylinux/rockylinux:10
RUN dnf -qy install openssh-server openssh-clients && dnf clean all
COPY setup.sh /setup.sh
RUN sh /setup.sh
CMD ["/usr/sbin/sshd", "-D", "-e"]
