# ProxyLink gateway. Alpine, WireGuard's userland tool, a firewall, curl, and one shell script.
# The base image is pinned by digest; bump it in a reviewed commit.
FROM alpine:3.21@sha256:bc21487101ae47172509130ee1092cc273a831968d64b617776d1f69c81e42ab

RUN apk add --no-cache wireguard-tools-wg iptables nftables iproute2 curl ca-certificates

COPY entrypoint.sh healthcheck.sh /usr/local/bin/

VOLUME /data
HEALTHCHECK --interval=60s --timeout=5s --start-period=90s --retries=2 CMD ["/usr/local/bin/healthcheck.sh"]
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
