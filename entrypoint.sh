#!/bin/sh
# ProxyLink gateway container.
#
# What it does, in order:
#   1. makes its own WireGuard key and preshared key (kept in /data, never sent anywhere
#      except the PUBLIC key and the preshared key, once, to ProxyLink);
#   2. enrols with the one-time link in PROXYLINK_URL and stores the answer in /data;
#   3. brings the tunnel up and forwards ONLY to the network ProxyLink was told about;
#   4. stays up, re-resolving ProxyLink's address when the tunnel goes quiet.
#
# It runs no commands sent by anyone. There is no agent in this image.
#
# When something is wrong that a restart cannot fix (the link was used, the host has no
# WireGuard, the networks collide) it says so ONCE, marks itself unhealthy and waits. It does
# not exit: with `restart: unless-stopped` an exit would become a loop against ProxyLink's
# rate limit.
set -eu
umask 077

DATA=/data
RUN=/run/proxylink
WG=wg0
mkdir -p "$RUN"
rm -f "$RUN/error"

log()  { printf 'ProxyLink: %s\n' "$*"; }

# Say it once, become unhealthy, and wait to be fixed.
idle() {
    log "$1"
    printf '%s\n' "$1" > "$RUN/error"
    trap 'exit 0' TERM INT
    while :; do sleep 3600 & wait $!; done
}

is_ipv4()  { printf '%s' "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}$'; }
is_cidr()  { printf '%s' "$1" | grep -Eq '^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$'; }
is_key()   { printf '%s' "$1" | grep -Eq '^[A-Za-z0-9+/]{43}=$'; }
is_endpt() { printf '%s' "$1" | grep -Eq '^[A-Za-z0-9.-]{1,253}:[0-9]{1,5}$'; }

[ -d "$DATA" ] && [ -w "$DATA" ] || idle "the /data volume is missing or not writable. Keep the volume from the Compose file ProxyLink gave you."

# ── 1. Keys, made here and saved BEFORE anything is sent ─────────────────────────────────
# Saved first so that a restart in the middle of enrolling presents the SAME key: ProxyLink
# accepts the same key again and refuses a second one.
if [ ! -s "$DATA/private.key" ]; then
    wg genkey > "$DATA/private.key"
    wg genpsk > "$DATA/preshared.key"
    rm -f "$DATA/enrolled.env"
    log "made a new key for this gateway"
fi
PUBLIC_KEY=$(wg pubkey < "$DATA/private.key")
PRESHARED_KEY=$(cat "$DATA/preshared.key")
is_key "$PUBLIC_KEY" && is_key "$PRESHARED_KEY" || idle "the stored key is damaged. Remove the volume (docker compose down -v), remove this gateway in ProxyLink and add it again."

# ── 2. Enrol, once ───────────────────────────────────────────────────────────────────────
if [ ! -s "$DATA/enrolled.env" ]; then
    URL=${PROXYLINK_URL:-}
    # https only, a host name, and the path ProxyLink makes. Nothing else is ever contacted.
    printf '%s' "$URL" | grep -Eq '^https://[A-Za-z0-9.-]+/deploy-docker/[A-Za-z0-9]{48}$' \
        || idle "PROXYLINK_URL is missing or is not a ProxyLink link. Copy the Compose file again from the Devices page."

    wait_s=5
    while :; do
        code=$(curl --proto '=https' --tlsv1.2 -sS --max-time 25 -o "$RUN/enrol.out" -w '%{http_code}' \
            --data-urlencode "public_key=$PUBLIC_KEY" --data-urlencode "preshared_key=$PRESHARED_KEY" \
            "$URL/enrol" 2> "$RUN/enrol.err") || code=000
        case "$code" in
            200|201) break ;;
            403|404|409|410|422)
                why=$(sed -n 's/^error=//p' "$RUN/enrol.out" | head -n 1 | tr -cd '[:alnum:] .,;:()/_-' | cut -c1-200)
                idle "ProxyLink refused this link (${code}): ${why:-no reason given}. Create a new link on the Devices page, then start again with an empty volume (docker compose down -v)."
                ;;
            *)
                log "could not reach ProxyLink yet (${code}); trying again in ${wait_s}s"
                sleep "$wait_s"
                [ "$wait_s" -lt 300 ] && wait_s=$((wait_s * 2))
                ;;
        esac
    done

    # The answer is plain key=value lines. Each one is checked before it is believed.
    get() { sed -n "s/^$1=//p" "$RUN/enrol.out" | head -n 1; }
    VPN_IP=$(get vpn_ip); SERVER_KEY=$(get server_public_key); ENDPOINT=$(get endpoint)
    ALLOWED=$(get allowed_ips); LAN=$(get lan); ASSIGNED=$(get assigned)
    is_ipv4 "$VPN_IP" && is_key "$SERVER_KEY" && is_endpt "$ENDPOINT" && is_cidr "$ALLOWED" && is_cidr "$LAN" && is_cidr "$ASSIGNED" \
        || idle "ProxyLink's answer was not understood. This image may be too old: update it, then create a new link."
    {
        echo "VPN_IP=$VPN_IP"; echo "SERVER_KEY=$SERVER_KEY"; echo "ENDPOINT=$ENDPOINT"
        echo "ALLOWED=$ALLOWED"; echo "LAN=$LAN"; echo "ASSIGNED=$ASSIGNED"
    } > "$DATA/enrolled.env.tmp"
    mv "$DATA/enrolled.env.tmp" "$DATA/enrolled.env"
    rm -f "$RUN/enrol.out" "$RUN/enrol.err"
    log "enrolled as $VPN_IP for network $LAN"
fi

# Read back what was stored, and check it again: the file is ours, but it is still input.
val() { sed -n "s/^$1=//p" "$DATA/enrolled.env" | head -n 1; }
VPN_IP=$(val VPN_IP); SERVER_KEY=$(val SERVER_KEY); ENDPOINT=$(val ENDPOINT)
ALLOWED=$(val ALLOWED); LAN=$(val LAN); ASSIGNED=$(val ASSIGNED)
is_ipv4 "$VPN_IP" && is_key "$SERVER_KEY" && is_endpt "$ENDPOINT" && is_cidr "$ALLOWED" && is_cidr "$LAN" && is_cidr "$ASSIGNED" \
    || idle "the stored settings are damaged. Remove the volume (docker compose down -v), remove this gateway in ProxyLink and add it again."

# ── 3. Checks that a restart cannot fix ──────────────────────────────────────────────────
[ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" = "1" ] \
    || idle "IP forwarding is off in this container. Keep 'sysctls: net.ipv4.ip_forward=1' from the Compose file."

# The interface that leads to the LAN: the one the default route uses (the Docker bridge).
OUT_IF=$(ip -4 route show default | awk '{for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit }}')
[ -n "$OUT_IF" ] || idle "this container has no default route, so it cannot reach your network."

# If the LAN overlaps the container's own Docker network, packets for it would stay on the
# bridge and never reach the real LAN.
LAN_HOST=$(printf '%s' "$LAN" | cut -d/ -f1 | awk -F. '{ printf "%d.%d.%d.%d", $1, $2, $3, $4 + 1 }')
if ! ip -4 route get "$LAN_HOST" 2>/dev/null | grep -q ' via '; then
    idle "your network $LAN overlaps the Docker network this container is on. Give the container's network another range in the Compose file (networks: ipam), or use a router as the gateway."
fi

# ── 4. The tunnel ────────────────────────────────────────────────────────────────────────
ip link del "$WG" 2>/dev/null || true
ip link add "$WG" type wireguard 2>"$RUN/wg.err" \
    || idle "this host's kernel has no WireGuard, or the container may not use it (it needs cap_add: NET_ADMIN). $(head -n 1 "$RUN/wg.err" 2>/dev/null | cut -c1-120)"

{
    echo "[Interface]"
    echo "PrivateKey = $(cat "$DATA/private.key")"
    echo "[Peer]"
    echo "PublicKey = $SERVER_KEY"
    echo "PresharedKey = $PRESHARED_KEY"
    echo "AllowedIPs = $ALLOWED"
    echo "Endpoint = $ENDPOINT"
    echo "PersistentKeepalive = 25"
} > "$RUN/wg0.conf"
wg setconf "$WG" "$RUN/wg0.conf" || idle "WireGuard did not accept the settings. Is ProxyLink's address ($ENDPOINT) resolvable from this container?"
rm -f "$RUN/wg0.conf"
ip -4 addr add "$VPN_IP/16" dev "$WG"
ip link set mtu 1420 up dev "$WG"

# ── 5. Forwarding: to the declared network, and to nothing else ──────────────────────────
# Policy DROP, then exactly one way through: from the tunnel, out to the LAN, to an address
# inside the network this gateway was added for. So even if something else came down the
# tunnel, it would not be forwarded. Nothing is accepted INTO the container from the tunnel.
fw() { iptables -w 5 "$@"; }
fw -P FORWARD DROP
fw -F FORWARD
fw -A FORWARD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
fw -A FORWARD -i "$WG" -o "$OUT_IF" -d "$LAN" -j ACCEPT
fw -F INPUT
fw -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
fw -A INPUT -i "$WG" -j DROP
fw -t nat -F PREROUTING
fw -t nat -F POSTROUTING
# ProxyLink addresses your devices inside a range of its own ($ASSIGNED) and this rule maps
# each address to the same position in your real network ($LAN).
if ! fw -t nat -A PREROUTING -i "$WG" -d "$ASSIGNED" -j NETMAP --to "$LAN" 2>"$RUN/nat.err"; then
    nft add table ip proxylink 2>/dev/null || true
    nft flush table ip proxylink 2>/dev/null || true
    nft add chain ip proxylink pre '{ type nat hook prerouting priority dstnat; policy accept; }' 2>>"$RUN/nat.err" \
        && nft add rule ip proxylink pre iifname "$WG" ip daddr "$ASSIGNED" dnat ip prefix to "$LAN" 2>>"$RUN/nat.err" \
        || idle "this host's kernel cannot translate addresses the way ProxyLink needs (NETMAP). $(tail -n 1 "$RUN/nat.err" 2>/dev/null | cut -c1-120)"
fi
# Your devices see the traffic as coming from this container, so they answer to it.
fw -t nat -A POSTROUTING -o "$OUT_IF" -j MASQUERADE

log "OK. Gateway $VPN_IP is up; forwarding to $LAN only."

# ── 6. Stay up ───────────────────────────────────────────────────────────────────────────
cleanup() { ip link del "$WG" 2>/dev/null || true; exit 0; }
trap cleanup TERM INT

quiet=0
while :; do
    sleep 30 & wait $!
    last=$(wg show "$WG" latest-handshakes 2>/dev/null | awk '{ print $2; exit }')
    now=$(date +%s)
    if [ -z "${last:-}" ] || [ "$last" = "0" ] || [ $((now - last)) -gt 180 ]; then
        quiet=$((quiet + 1))
        # ProxyLink's address is a name. If it moved, WireGuard keeps the old address until
        # it is told again, so tell it again while the tunnel is quiet.
        wg set "$WG" peer "$SERVER_KEY" endpoint "$ENDPOINT" 2>/dev/null || true
        [ "$quiet" -eq 6 ] && log "no answer from ProxyLink for 3 minutes. If this gateway was removed in ProxyLink, stop this container."
    else
        quiet=0
    fi
done
