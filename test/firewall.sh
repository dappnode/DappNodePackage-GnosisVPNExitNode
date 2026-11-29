#!/usr/bin/env bash
# Checks that a VPN client tunnelled through this exit node can't reach private
# addresses: first that the image runs the hook, then how the rules behave in a
# throwaway privileged container (see test/firewall-check.sh).
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

# wg-quick runs PostUp/PreDown from the rendered config, so a template that
# stops calling the hook ships an unfiltered exit node. Without
# --sync-wg-interface gnosis_vpn-server never runs wg-quick at all.
grep -q '^PostUp = /app/wg-hooks.sh up ' gnosisvpn-server/wggvpn.conf.tpl
grep -q '^PreDown = /app/wg-hooks.sh down ' gnosisvpn-server/wggvpn.conf.tpl
grep -q '^COPY .*wg-hooks.sh' gnosisvpn-server/Dockerfile
grep -q -- '--sync-wg-interface' gnosisvpn-server/entrypoint.sh
echo "ok: wggvpn.conf.tpl runs the hook, the image ships it, and the server syncs the interface"
# The health check is what reports an exit node that stopped forwarding.
grep -q '^COPY .*gvpn-healthcheck.sh' gnosisvpn-server/Dockerfile
grep -q '^HEALTHCHECK .*CMD \["/app/gvpn-healthcheck.sh"\]$' gnosisvpn-server/Dockerfile
echo "ok: the image ships gvpn-healthcheck.sh and runs it as its health check"
# wg-quick brings wggvpn up before PostUp runs the hook, so FORWARD must be
# DROP before the server starts.
grep -q '^iptables -P FORWARD DROP$' gnosisvpn-server/entrypoint.sh
echo "ok: entrypoint.sh closes FORWARD before the server brings wggvpn up"
# The hook pins WireGuard's source to the address node sends to, so both have
# to match what WireGuard listens on and what the server claims.
wg_port="$(sed -n 's/^ListenPort = //p' gnosisvpn-server/wggvpn.conf.tpl)"
grep -qx "WG_PORT=${wg_port}" gnosisvpn-server/wg-hooks.sh
fixed_address="$(sed -n 's/^ADDRESS=//p' gnosisvpn-server/gvpn-fixed-address.sh)"
grep -qx "FIXED_ADDRESS=${fixed_address}" gnosisvpn-server/wg-hooks.sh
echo "ok: wg-hooks.sh uses WireGuard's ListenPort ${wg_port} and the fixed address ${fixed_address}"

if [ -n "${FIREWALL_TEST_IMAGE:-}" ]; then
  # Tests the image's own /app/wg-hooks.sh, bash, iproute2 and iptables, so
  # nothing is mounted or installed. --entrypoint skips entrypoint.sh, which
  # would start the server, and --no-healthcheck the image's own health check,
  # which the suite runs itself.
  docker run --rm --privileged --entrypoint bash --no-healthcheck \
    -v "${PWD}/test/firewall-check.sh:/firewall-check.sh:ro" \
    "${FIREWALL_TEST_IMAGE}" \
    /firewall-check.sh
else
  docker run --rm --privileged \
    -v "${PWD}/gnosisvpn-server/wg-hooks.sh:/app/wg-hooks.sh:ro" \
    -v "${PWD}/gnosisvpn-server/gvpn-healthcheck.sh:/app/gvpn-healthcheck.sh:ro" \
    -v "${PWD}/test/firewall-check.sh:/firewall-check.sh:ro" \
    alpine:3 \
    sh -c 'apk add --no-cache --quiet bash iptables iproute2 ipset >/dev/null && bash /firewall-check.sh'
fi
