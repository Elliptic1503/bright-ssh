# One made-up server. Its name decides what it pretends to be: see "pretend".
FROM sshine-test-debian
COPY pretend /usr/local/bin/pretend
COPY start.sh /start.sh
RUN mkdir /demo && chmod 755 /usr/local/bin/pretend /start.sh && for name in uname grep cat df uptime free; do ln -s pretend /usr/local/bin/$name; done
CMD ["/start.sh"]
