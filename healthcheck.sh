#!/bin/sh
# Healthy = no standing error, and ProxyLink answered within the last three minutes.
[ -e /run/proxylink/error ] && exit 1
last=$(wg show wg0 latest-handshakes 2>/dev/null | awk '{ print $2; exit }')
[ -n "${last:-}" ] && [ "$last" != "0" ] || exit 1
[ $(( $(date +%s) - last )) -le 180 ]
