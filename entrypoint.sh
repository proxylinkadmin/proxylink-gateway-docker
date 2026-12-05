#!/bin/sh
# ProxyLink gateway container.
#
# What it does, in order:
#   1. makes its own WireGuard key and preshared key (kept in /data; the PUBLIC key and the
#      preshared key are sent once to ProxyLink, the private key never leaves);
#   2. enrols with the one-time link in PROXYLINK_URL and stores the answer in /data;
#   3. sets a firewall that forwards ONLY to the networks it carries: the one named in
#      PROXYLINK_LAN, and, when PROXYLINK_AGENT is "on", the ones you added on this
#      gateway's page in ProxyLink;
#   4. brings the tunnel up and stays up, telling WireGuard ProxyLink's address again
#      whenever the tunnel is quiet (so a slow start or a moved address heals by itself).
#
# It runs no commands sent by anyone, with the agent or without it.
#
# The agent (PROXYLINK_AGENT: "on" in the Compose file) is ONE question, asked once a minute:
# "which networks do I carry?". The answer is a list of ranges. Each one is checked here
# before a rule is made for it: a private network, /20 or smaller, not ProxyLink's own
# ranges, not a Docker network this container sits on, not overlapping another, at most
# eight. Without that line nothing is asked after enrolling and the list is ignored.
#
# ProxyLink's answers are treated as input from a stranger. The FIRST network must always be
# the one written in PROXYLINK_LAN (which you can read in the Compose file), mapped as it
# was when this gateway enrolled. With the agent on, what bounds the other networks is the
# checks above and what this host can route to; with it off, there are no other networks.
#
# When something is wrong that a restart cannot fix it says so ONCE, takes the tunnel down,
# marks itself unhealthy and waits. It does not exit: with `restart: unless-stopped` an exit
# would become a loop against ProxyLink's rate limit.
set -eu
umask 077

DATA=/data
RUN=/run/proxylink
WG=wg0
VPN_NET=10.100.0.0/16

log() { printf 'ProxyLink: %s\n' "$*"; }

# The tunnel interface is removed only when THIS run made it (the marker says so). An
# interface of that name that was already there is somebody else's and is never touched.
drop_tunnel() { [ -f "$RUN/made-tunnel" ] && ip link del "$WG" 2>/dev/null; rm -f "$RUN/made-tunnel" 2>/dev/null; return 0; }

# `docker stop` must end this promptly at every stage, also while waiting or retrying.
trap 'drop_tunnel; exit 0' TERM INT
nap() { sleep "$1" & wait $!; }

# Say it once, take the tunnel down, become unhealthy, and wait to be fixed.
idle() {
    log "$1"
    drop_tunnel
    mkdir -p "$RUN" 2>/dev/null && printf '%s\n' "$1" > "$RUN/error" 2>/dev/null || true
    while :; do nap 3600; done
}

mkdir -p "$RUN" 2>/dev/null || idle "/run is not writable. Keep 'tmpfs: /run' from the Compose file."
rm -f "$RUN/error" "$RUN/made-tunnel"

log "gateway ${PROXYLINK_GATEWAY_VERSION:-dev} starting"

# ── 0. This must be the container's OWN network, never the host's ────────────────────────
# Everything below sets firewall rules and a tunnel interface in the network it runs in. In
# the host's network (network_mode: host) that would be the host's firewall and could cut
# every other container off, so it is refused before anything is touched. Signs of a host:
# a real network card, Docker's own bridges, or a tunnel interface that already exists.
for path in /sys/class/net/*; do
    name=${path##*/}
    case "$name" in
        docker0|br-*|veth*|virbr*|cni*)
            idle "this container is running in the host's network (it sees '$name'). It must run in its own network, as in the Compose file from ProxyLink: remove 'network_mode: host'. Nothing was changed on the host." ;;
    esac
    if [ -e "$path/device" ]; then
        idle "this container is running in the host's network (it sees the network card '$name'). It must run in its own network, as in the Compose file from ProxyLink: remove 'network_mode: host'. Nothing was changed on the host."
    fi
    if [ "$name" = "$WG" ]; then
        idle "an interface named $WG already exists here and this container did not make it, so it will not touch it. Run the container in its own network, as in the Compose file from ProxyLink."
    fi
done

# An IPv4 address: four numbers 0-255, no leading zeros (tools disagree about what 010 means).
is_ipv4() {
    printf '%s\n' "$1" | awk -F. 'NF != 4 { exit 1 } { for (i = 1; i <= 4; i++) if ($i !~ /^(0|[1-9][0-9]{0,2})$/ || $i > 255) exit 1 }'
}
# A network: an IPv4 address, a slash, a prefix length within the given bounds.
is_net() {
    case "$1" in */*) ;; *) return 1 ;; esac
    is_ipv4 "${1%/*}" || return 1
    printf '%s\n' "${1#*/}" | awk -v lo="$2" -v hi="$3" '$0 !~ /^[0-9]{1,2}$/ || $0 < lo || $0 > hi { exit 1 }'
}
# 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16, and nothing else.
is_private() {
    printf '%s\n' "${1%/*}" | awk -F. '!($1 == 10 || ($1 == 172 && $2 >= 16 && $2 <= 31) || ($1 == 192 && $2 == 168)) { exit 1 }'
}
is_key()   { printf '%s\n' "$1" | grep -Eqx '[A-Za-z0-9+/]{43}='; }
is_endpt() { printf '%s\n' "$1" | grep -Eqx '[A-Za-z0-9.-]{1,253}:[0-9]{1,5}'; }
one_line() { [ "$(printf '%s' "$1" | wc -l)" -eq 0 ]; }

[ -d "$DATA" ] && [ -w "$DATA" ] || idle "the /data volume is missing or not writable. Keep the volume from the Compose file ProxyLink gave you."

# The network this gateway may forward to, as written in the Compose file.
WANT_LAN=${PROXYLINK_LAN:-}
one_line "$WANT_LAN" && is_net "$WANT_LAN" 9 30 && is_private "$WANT_LAN" \
    || idle "PROXYLINK_LAN is missing or is not a private network like 192.168.1.0/24. Copy the Compose file again from the Devices page."

# ── 1. Keys, made here and saved BEFORE anything is sent ─────────────────────────────────
# Saved first so that a restart in the middle of enrolling presents the SAME keys: ProxyLink
# accepts the same keys again and refuses others.
if [ ! -s "$DATA/private.key" ] || [ ! -s "$DATA/preshared.key" ]; then
    rm -f "$DATA/enrolled.env"
    { wg genkey > "$DATA/private.key.tmp" && wg genpsk > "$DATA/preshared.key.tmp"; } \
        || idle "could not make a key (is the 'wg' tool working in this image?)."
    mv "$DATA/preshared.key.tmp" "$DATA/preshared.key"
    mv "$DATA/private.key.tmp" "$DATA/private.key"
    log "made a new key for this gateway"
fi
PUBLIC_KEY=$(wg pubkey < "$DATA/private.key" 2>/dev/null) || PUBLIC_KEY=
PRESHARED_KEY=$(cat "$DATA/preshared.key" 2>/dev/null) || PRESHARED_KEY=
is_key "$PUBLIC_KEY" && is_key "$PRESHARED_KEY" \
    || idle "the stored key is damaged. Remove the volume (docker compose down -v), remove this gateway in ProxyLink and add it again."

# ── 2. Enrol, once ───────────────────────────────────────────────────────────────────────
if [ ! -s "$DATA/enrolled.env" ]; then
    URL=${PROXYLINK_URL:-}
    # One line, https, a host name, and the path ProxyLink makes. Nothing else is contacted.
    one_line "$URL" && printf '%s\n' "$URL" | grep -Eqx 'https://[A-Za-z0-9.-]+/deploy-docker/[A-Za-z0-9]{48}' \
        || idle "PROXYLINK_URL is missing or is not a ProxyLink link. Copy the Compose file again from the Devices page."

    wait_s=5
    while :; do
        rm -f "$RUN/enrol.out" "$RUN/enrol.err"
        # The keys go in the request body from standard input, never on a command line.
        code=$(printf 'public_key=%s&preshared_key=%s' \
                "$(printf '%s' "$PUBLIC_KEY" | sed 's/+/%2B/g; s/\//%2F/g; s/=/%3D/g')" \
                "$(printf '%s' "$PRESHARED_KEY" | sed 's/+/%2B/g; s/\//%2F/g; s/=/%3D/g')" \
            | curl --proto '=https' --tlsv1.2 -sS --max-time 25 --max-filesize 4096 \
                -A "proxylink-gateway/${PROXYLINK_GATEWAY_VERSION:-dev}" \
                -o "$RUN/enrol.out" -w '%{http_code}' --data-binary @- --url "$URL/enrol" 2> "$RUN/enrol.err") || code=000
        # ProxyLink's sentence, with nothing in it that could read as an address: no dots. A
        # full stop between two sentences becomes "; " first, or they ran together in the log.
        why=$(sed -n 's/^error=//p' "$RUN/enrol.out" 2>/dev/null | head -n 1 | sed 's/\. \{1,\}/; /g; s/\.$//' | tr -cd '[:alnum:] ,;()_-' | cut -c1-160)
        case "$code" in
            200|201) break ;;
            403|404|409|410|422)
                idle "ProxyLink refused this link (${code}): ${why:-no reason given}. With a new link from the Devices page, start again with an empty volume (docker compose down -v)."
                ;;
            000)
                log "could not reach ProxyLink yet: $(head -n 1 "$RUN/enrol.err" 2>/dev/null | tr -cd '[:alnum:] .,:()_-' | cut -c1-120). Trying again in ${wait_s}s"
                ;;
            *)
                log "ProxyLink answered ${code}${why:+: $why}. Trying again in ${wait_s}s"
                ;;
        esac
        nap "$wait_s"
        [ "$wait_s" -lt 300 ] && wait_s=$((wait_s * 2))
    done

    # The answer is plain key=value lines. Each one is checked before it is stored.
    get() { sed -n "s/^$1=//p" "$RUN/enrol.out" | head -n 1; }
    {
        echo "VPN_IP=$(get vpn_ip)"; echo "SERVER_KEY=$(get server_public_key)"; echo "ENDPOINT=$(get endpoint)"
        echo "ALLOWED=$(get allowed_ips)"; echo "LAN=$(get lan)"; echo "ASSIGNED=$(get assigned)"
    } > "$DATA/enrolled.env.tmp"
    mv "$DATA/enrolled.env.tmp" "$DATA/enrolled.env"
    rm -f "$RUN/enrol.out" "$RUN/enrol.err"
fi

# Read back what is stored and check it, every start: the file is ours, but it is still input.
val() { sed -n "s/^$1=//p" "$DATA/enrolled.env" | head -n 1; }
VPN_IP=$(val VPN_IP); SERVER_KEY=$(val SERVER_KEY); ENDPOINT=$(val ENDPOINT)
ALLOWED=$(val ALLOWED); LAN=$(val LAN); ASSIGNED=$(val ASSIGNED)
bad="ProxyLink's answer was not what this gateway may accept"
fix="Remove the volume (docker compose down -v), remove this gateway in ProxyLink if it is listed, and add it again."
is_ipv4 "$VPN_IP" && is_key "$SERVER_KEY" && is_endpt "$ENDPOINT" || idle "$bad (address or key). $fix"
# Our address is inside ProxyLink's VPN range, and that range is all the tunnel carries.
[ "$ALLOWED" = "$VPN_NET" ] && printf '%s\n' "$VPN_IP" | awk -F. '!($1 == 10 && $2 == 100) { exit 1 }' || idle "$bad (VPN range). $fix"
# The network must be the one YOU wrote in the Compose file, and private.
[ "$LAN" = "$WANT_LAN" ] || idle "$bad: it names network '$(printf '%s' "$LAN" | tr -cd '0-9./' | cut -c1-20)', but this gateway was started for $WANT_LAN. $fix"
# The mapped range is the same size as the network, and inside ProxyLink's own mapping space.
is_net "$ASSIGNED" 9 30 && [ "${ASSIGNED#*/}" = "${LAN#*/}" ] \
    && printf '%s\n' "${ASSIGNED%/*}" | awk -F. '!($1 == 10 && $2 >= 128) { exit 1 }' || idle "$bad (mapped range). $fix"

# ── 3. Checks that a restart cannot fix ──────────────────────────────────────────────────
[ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" = "1" ] \
    || idle "IP forwarding is off in this container. Keep 'sysctls: net.ipv4.ip_forward=1' from the Compose file."

# The interface that leads to your network: the one the default route uses (the Docker bridge).
OUT_IF=$(ip -4 route show default 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "dev") { print $(i + 1); exit } }')
[ -n "$OUT_IF" ] || idle "this container has no default route, so it cannot reach your network."

# The Docker networks this container sits on. Nothing from the tunnel may go to them: they
# hold the Docker host's own bridge address and any other container.
LOCAL_NETS=$(ip -4 -o addr show scope global 2>/dev/null | awk -v wg="$WG" '$2 != wg { print $4 }')
[ -n "$LOCAL_NETS" ] || idle "this container has no network address."

# If your network and a Docker network overlap, in either direction, traffic for your devices
# would stay on the Docker bridge. Checked on the numbers, not on one sample address.
overlap() {
    awk -v a="$1" -v b="$2" 'function n(ip,   p) { split(ip, p, "."); return ((p[1] * 256 + p[2]) * 256 + p[3]) * 256 + p[4] }
        BEGIN { split(a, x, "/"); split(b, y, "/"); m = (x[2] + 0 < y[2] + 0) ? x[2] : y[2]; d = 1; for (i = 0; i < 32 - m; i++) d *= 2;
                exit (int(n(x[1]) / d) == int(n(y[1]) / d)) ? 0 : 1 }'
}
for net in $LOCAL_NETS; do
    # `ip addr` prints the address with its prefix; the comparison only needs the prefix bits.
    if overlap "$LAN" "$net"; then
        idle "your network $LAN overlaps the Docker network this container is on ($net). Give the container's network another range in the Compose file (networks: ipam), or use a router as the gateway."
    fi
done

# ── 4. Which networks ────────────────────────────────────────────────────────────────────
# One line per network in $RUN/nets: "real mapped". The first is always the one this gateway
# enrolled with. The others exist only with the agent on.
AGENT=off
[ "${PROXYLINK_AGENT:-}" = "on" ] && AGENT=on
MAX_NETS=8
POLL_URL=
if [ "$AGENT" = "on" ]; then
    # Asked of the same host the link named, and of nothing else. Checked on every start.
    URL=${PROXYLINK_URL:-}
    if one_line "$URL" && printf '%s\n' "$URL" | grep -Eqx 'https://[A-Za-z0-9.-]+/deploy-docker/[A-Za-z0-9]{48}'; then
        POLL_URL="${URL%/deploy-docker/*}/docker-gateway/networks"
        # The bearer is derived from the preshared key; the key itself is never sent again.
        printf 'Authorization: Bearer %s\n' "$(printf 'proxylink-gateway-agent-v1:%s' "$PRESHARED_KEY" | sha256sum | cut -c1-64)" > "$RUN/auth"
    else
        AGENT=off
        log "PROXYLINK_URL is missing or is not a ProxyLink link, so the agent stays off: this gateway carries $LAN only."
    fi
fi

in_net() { overlap "$1" "$2"; }

# Why a pair may not be carried: prints a code, or nothing when it may. $3 = the pairs
# accepted so far, as lines "real mapped".
why_not() {
    wn_real=$1; wn_map=$2
    is_net "$wn_real" 0 32 && is_net "$wn_map" 0 32 || { echo shape; return 0; }
    is_private "$wn_real" || { echo not-private; return 0; }
    # ProxyLink's own ranges are private too, and are never somebody's network.
    if in_net "$wn_real" 10.100.0.0/16 || in_net "$wn_real" 10.128.0.0/9; then echo reserved; return 0; fi
    is_net "$wn_real" 20 30 || { echo size; return 0; }
    [ "${wn_map#*/}" = "${wn_real#*/}" ] && printf '%s\n' "${wn_map%/*}" | awk -F. '!($1 == 10 && $2 >= 128) { exit 1 }' || { echo mapped; return 0; }
    for wn_net in $LOCAL_NETS; do
        if overlap "$wn_real" "$wn_net"; then echo overlap-docker; return 0; fi
    done
    wn_hit=$(printf '%s\n' "$3" | while read -r r m; do
        [ -n "$r" ] || continue
        if overlap "$wn_real" "$r" || overlap "$wn_map" "$m"; then echo hit; break; fi
    done)
    [ -z "$wn_hit" ] || { echo overlap-own; return 0; }
    return 0
}

# Turn a list of "real>mapped" words into the accepted lines in $RUN/nets.new and the refused
# ones in $RUN/refused.new. The first network is never taken from the list: it is ours.
choose() {
    set -f
    accepted="$LAN $ASSIGNED"
    count=1
    : > "$RUN/refused.new"
    for pair in $1; do
        real=${pair%%>*}; map=${pair#*>}
        [ "$real" = "$LAN" ] && continue
        if [ "$count" -ge "$MAX_NETS" ]; then code=too-many; else code=$(why_not "$real" "$map" "$accepted"); fi
        if [ -z "$code" ]; then
            accepted=$(printf '%s\n%s %s' "$accepted" "$real" "$map")
            count=$((count + 1))
        else
            printf '%s=%s\n' "$pair" "$code" >> "$RUN/refused.new"
        fi
    done
    set +f
    printf '%s\n' "$accepted" > "$RUN/nets.new"
}

# Ask ProxyLink. On success leaves the wanted list in $RUN/want (one line of "real>mapped"
# words) and returns 0. Anything else returns 1 and changes nothing. The answer is accepted
# only when it is recognisably ours and its first network is the one we enrolled with, so an
# empty or foreign page can never take networks away.
ask() {
    rm -f "$RUN/poll.out"
    carrying=$(awk '{ printf "%s%s>%s", (NR > 1 ? " " : ""), $1, $2 }' "$RUN/nets" 2>/dev/null || true)
    refused=$(tr '\n' ' ' < "$RUN/refused" 2>/dev/null || true)
    ( curl --proto '=https' --tlsv1.2 -sS --max-time "$1" --max-filesize 2048 \
        -A "proxylink-gateway/${PROXYLINK_GATEWAY_VERSION:-dev}" -H @"$RUN/auth" \
        --data-urlencode "public_key=$PUBLIC_KEY" --data-urlencode "carrying=$carrying" --data-urlencode "refused=$refused" \
        -o "$RUN/poll.out" -w '%{http_code}' --url "$POLL_URL" > "$RUN/poll.code" 2>/dev/null ) &
    wait $! || true
    ASK_CODE=$(cat "$RUN/poll.code" 2>/dev/null || true)
    [ "$ASK_CODE" = "200" ] || return 1
    # Only the first 4 KB are read at all, whatever arrived.
    head -c 4096 "$RUN/poll.out" > "$RUN/poll.head" 2>/dev/null || return 1
    grep -qx 'proxylink-networks=1' "$RUN/poll.head" 2>/dev/null || return 1
    line=$(grep -Ex 'networks=[0-9./>]+( [0-9./>]+){0,31}' "$RUN/poll.head" 2>/dev/null | head -n 1) || return 1
    line=${line#networks=}
    [ "${line%% *}" = "$LAN>$ASSIGNED" ] || return 1
    printf '%s\n' "$line" > "$RUN/want"
    return 0
}

# ── 5. The firewall, BEFORE the tunnel exists ────────────────────────────────────────────
# Our own chains, so Docker's rules in this namespace (its DNS) are left alone.
#   forward: policy DROP; never to a Docker network; from the tunnel only to an address
#            inside a network this gateway carries; back only as replies FROM that network.
#            Nothing else passes.
#   input:   nothing new from the tunnel reaches the container itself.
fw() { iptables -w 5 "$@" 2>"$RUN/fw.err" || idle "the firewall rule '$*' was refused: $(head -n 1 "$RUN/fw.err" | tr -cd '[:alnum:] .,:()_/-' | cut -c1-120). This host's kernel may lack what ProxyLink needs (iptables NETMAP, conntrack)."; }
chain() { iptables -w 5 ${3:+-t "$3"} -N "$1" 2>/dev/null || true; fw ${3:+-t "$3"} -F "$1"; iptables -w 5 ${3:+-t "$3"} -C "$2" -j "$1" 2>/dev/null || fw ${3:+-t "$3"} -I "$2" 1 -j "$1"; }

# Replace the rules of our three chains with the ones for the networks in file $1, each
# table in one step (iptables-restore). The forward chain goes first, so a network that was
# taken away stops forwarding before anything else changes; and replies are accepted per
# network, so taking one away also ends what was already open to it. Returns 1 when the
# kernel refused, and the chains are then as they were (or, at worst, forward without its map,
# which forwards nothing).
apply_rules() {
    {
        echo '*filter'; echo ':PROXYLINK-FWD - [0:0]'
        for net in $LOCAL_NETS; do echo "-A PROXYLINK-FWD -d $net -j DROP"; done
        while read -r real map; do
            [ -n "$real" ] || continue
            echo "-A PROXYLINK-FWD -i $WG -o $OUT_IF -d $real -j ACCEPT"
            echo "-A PROXYLINK-FWD -i $OUT_IF -o $WG -s $real -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT"
        done < "$1"
        # An error message about one of those connections may come from a router on the way.
        echo "-A PROXYLINK-FWD -i $OUT_IF -o $WG -p icmp -m conntrack --ctstate RELATED -j ACCEPT"
        echo '-A PROXYLINK-FWD -j DROP'; echo 'COMMIT'
    } > "$RUN/filter.rules"
    {
        echo '*nat'; echo ':PROXYLINK-PRE - [0:0]'; echo ':PROXYLINK-POST - [0:0]'
        while read -r real map; do
            [ -n "$real" ] || continue
            # ProxyLink addresses your devices inside a range of its own; this maps each
            # address to the same position in your real network.
            echo "-A PROXYLINK-PRE -i $WG -d $map -j NETMAP --to $real"
            # Your devices see the traffic as coming from this container, so they answer to it.
            echo "-A PROXYLINK-POST -o $OUT_IF -d $real -j MASQUERADE"
        done < "$1"
        echo 'COMMIT'
    } > "$RUN/nat.rules"
    iptables-restore -w 5 --noflush < "$RUN/filter.rules" 2>"$RUN/fw.err" || return 1
    iptables-restore -w 5 --noflush < "$RUN/nat.rules" 2>"$RUN/fw.err" || return 1
    return 0
}

# What to start with: the first network, plus (agent on) what ProxyLink says now, or, when it
# cannot be reached, what this gateway carried last time.
printf '%s %s\n' "$LAN" "$ASSIGNED" > "$RUN/nets.new"
: > "$RUN/refused.new"
if [ "$AGENT" = "on" ]; then
    : > "$RUN/nets"; : > "$RUN/refused"
    if ask 10; then
        choose "$(cat "$RUN/want")"
    elif [ -s "$DATA/networks.env" ]; then
        # Our own file, and still input: only its shape is trusted, every network is checked again.
        saved=$(grep -Ex '[0-9./]+ [0-9./]+' "$DATA/networks.env" 2>/dev/null | awk '{ printf "%s%s>%s", (NR > 1 ? " " : ""), $1, $2 }' || true)
        choose "$saved"
        log "ProxyLink could not be asked yet; starting with the networks this gateway carried last time."
    fi
fi

fw -P FORWARD DROP
chain PROXYLINK-FWD FORWARD
fw -A PROXYLINK-FWD -j DROP
chain PROXYLINK-IN INPUT
fw -A PROXYLINK-IN -i "$WG" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
fw -A PROXYLINK-IN -i "$WG" -j DROP
chain PROXYLINK-PRE PREROUTING nat
chain PROXYLINK-POST POSTROUTING nat

if ! apply_rules "$RUN/nets.new"; then
    # With more than the first network: fall back to the first alone before giving up.
    printf '%s %s\n' "$LAN" "$ASSIGNED" > "$RUN/nets.new"
    apply_rules "$RUN/nets.new" \
        || idle "the firewall rules were refused: $(head -n 1 "$RUN/fw.err" | tr -cd '[:alnum:] .,:()_/-' | cut -c1-120). This host's kernel may lack what ProxyLink needs (iptables NETMAP, conntrack)."
fi
mv "$RUN/nets.new" "$RUN/nets"; mv "$RUN/refused.new" "$RUN/refused"
[ "$AGENT" = "on" ] && { cp "$RUN/nets" "$DATA/networks.env.tmp" 2>/dev/null && mv "$DATA/networks.env.tmp" "$DATA/networks.env" 2>/dev/null || true; }

# ── 6. The tunnel ────────────────────────────────────────────────────────────────────────
ip link add "$WG" type wireguard 2>"$RUN/wg.err" && : > "$RUN/made-tunnel" \
    || idle "this host's kernel has no WireGuard, or the container may not use it (it needs cap_add: NET_ADMIN). $(head -n 1 "$RUN/wg.err" 2>/dev/null | tr -cd '[:alnum:] .,:()_-' | cut -c1-120)"
# Keys are read from their files; no address is given yet, so nothing here depends on DNS.
wg set "$WG" private-key "$DATA/private.key" peer "$SERVER_KEY" preshared-key "$DATA/preshared.key" \
    allowed-ips "$ALLOWED" persistent-keepalive 25 2>"$RUN/wg.err" \
    || idle "WireGuard did not accept the settings. $(head -n 1 "$RUN/wg.err" 2>/dev/null | tr -cd '[:alnum:] .,:()_-' | cut -c1-120)"
ip -4 addr add "$VPN_IP/16" dev "$WG" 2>"$RUN/wg.err" && ip link set mtu 1420 up dev "$WG" 2>>"$RUN/wg.err" \
    || idle "the tunnel interface could not be brought up. $(head -n 1 "$RUN/wg.err" 2>/dev/null | tr -cd '[:alnum:] .,:()_-' | cut -c1-120)"

carried() { awk '{ printf "%s%s", (NR > 1 ? ", " : ""), $1 }' "$RUN/nets"; }
if [ "$AGENT" = "on" ]; then
    log "ready. Gateway $VPN_IP forwards to $(carried) only; the agent asks ProxyLink which networks it carries, and runs nothing. Connecting to ProxyLink."
else
    log "ready. Gateway $VPN_IP forwards to $LAN only; connecting to ProxyLink."
fi

# ── 7. Stay up ───────────────────────────────────────────────────────────────────────────
# ProxyLink's address is a NAME. WireGuard keeps the number it was given, so it is told again
# whenever the tunnel is quiet: at the start (also when DNS was not ready yet), after an
# outage, and if ProxyLink's address moves. A failed lookup is simply tried again.
#
# With the agent on, every second round (a minute) it asks which networks it carries. A
# changed list is checked and applied; a failed question, a refused rule or an answer that is
# not recognisably ProxyLink's changes NOTHING: the gateway keeps what it has.
said_ok=0
quiet=0
round=0
wait_rounds=0
while :; do
    last=$(wg show "$WG" latest-handshakes 2>/dev/null | awk '{ print $2; exit }')
    now=$(date +%s)
    if [ -n "${last:-}" ] && [ "$last" != "0" ] && [ $((now - last)) -le 180 ]; then
        [ "$said_ok" -eq 0 ] && { log "OK. Connected to ProxyLink."; said_ok=1; }
        quiet=0
    else
        timeout 20 wg set "$WG" peer "$SERVER_KEY" endpoint "$ENDPOINT" 2>/dev/null || true
        quiet=$((quiet + 1))
        [ "$quiet" -eq 7 ] && { log "no answer from ProxyLink for 3 minutes. Check this host's internet connection; if this gateway was removed in ProxyLink, stop this container."; said_ok=0; }
    fi

    round=$((round + 1))
    if [ "$AGENT" = "on" ] && [ $((round % 2)) -eq 0 ]; then
        if [ "$wait_rounds" -gt 0 ]; then
            wait_rounds=$((wait_rounds - 1))
        elif ask 15; then
            # The Docker networks are read again: one may have been attached since the start.
            # Read empty (it cannot be), the old answer is kept: the check must not go blind.
            nets_now=$(ip -4 -o addr show scope global 2>/dev/null | awk -v wg="$WG" '$2 != wg { print $4 }') || nets_now=
            [ -n "$nets_now" ] && LOCAL_NETS=$nets_now
            choose "$(cat "$RUN/want")"
            if cmp -s "$RUN/nets.new" "$RUN/nets"; then
                rm -f "$RUN/nets.failed"
            elif cmp -s "$RUN/nets.new" "$RUN/nets.failed" 2>/dev/null; then
                # The same list the kernel refused a minute ago: not tried, and not said, again.
                awk 'NR == FNR { have[$1] = 1; next } !($1 in have) { printf "%s>%s=rules\n", $1, $2 }' "$RUN/nets" "$RUN/nets.new" >> "$RUN/refused.new" 2>/dev/null || true
            elif apply_rules "$RUN/nets.new"; then
                rm -f "$RUN/nets.failed"
                mv "$RUN/nets.new" "$RUN/nets"
                cp "$RUN/nets" "$DATA/networks.env.tmp" 2>/dev/null && mv "$DATA/networks.env.tmp" "$DATA/networks.env" 2>/dev/null \
                    || log "the list of networks could not be saved in /data; it is applied, and will be asked again after a restart."
                log "networks changed. This gateway now forwards to $(carried) only."
                changed=1
            else
                # The kernel refused: put back what was there, and say which networks are not carried.
                cp "$RUN/nets.new" "$RUN/nets.failed" 2>/dev/null || true
                apply_rules "$RUN/nets" || true
                awk 'NR == FNR { have[$1] = 1; next } !($1 in have) { printf "%s>%s=rules\n", $1, $2 }' "$RUN/nets" "$RUN/nets.new" >> "$RUN/refused.new" 2>/dev/null || true
                log "the rules for a changed list of networks were refused: $(head -n 1 "$RUN/fw.err" 2>/dev/null | tr -cd '[:alnum:] .,:()_/-' | cut -c1-120). Nothing was changed."
            fi
            if ! cmp -s "$RUN/refused.new" "$RUN/refused"; then
                [ -s "$RUN/refused.new" ] && log "not carried, and why: $(tr '\n' ' ' < "$RUN/refused.new" | tr -cd '[:alnum:] .>=/-' | cut -c1-300)"
                mv "$RUN/refused.new" "$RUN/refused"
                changed=1
            fi
            # Tell ProxyLink at once what is carried now, so its page does not wait a minute to say so.
            if [ "${changed:-0}" = "1" ]; then changed=0; ask 15 || true; fi
        elif [ "${ASK_CODE:-}" = "404" ] || [ "${ASK_CODE:-}" = "429" ]; then
            # Not known there (removed in ProxyLink?) or asked too often: ask again in ten minutes.
            [ "${told_wait:-}" = "$ASK_CODE" ] || log "ProxyLink answered ${ASK_CODE} to the question about networks (404: this gateway is not known there, was it removed? 429: asked too often). Keeping the networks it has; asking again every ten minutes."
            told_wait=$ASK_CODE
            wait_rounds=10
        fi
    fi
    nap 30
done
