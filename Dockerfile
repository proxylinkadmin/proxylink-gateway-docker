# ProxyLink gateway. Alpine, WireGuard's userland tool, iptables, curl, and one shell script.
# The base image is pinned by the digest of its multi-platform index; bump it in a reviewed commit.
FROM alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf

RUN apk add --no-cache wireguard-tools-wg iptables iproute2 curl

# The version is sent to ProxyLink when the gateway enrols, so a release can be told from another.
ARG VERSION=dev
ENV PROXYLINK_GATEWAY_VERSION=$VERSION

COPY entrypoint.sh healthcheck.sh /usr/local/bin/

VOLUME /data
HEALTHCHECK --interval=60s --timeout=5s --start-period=120s --retries=2 CMD ["/usr/local/bin/healthcheck.sh"]
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
