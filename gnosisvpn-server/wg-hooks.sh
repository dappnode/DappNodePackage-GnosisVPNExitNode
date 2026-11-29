#!/bin/bash
# wg-quick PostUp/PreDown hook for wggvpn (`wg-hooks.sh up|down`), and the
# image's health check (`wg-hooks.sh check`, via gvpn-healthcheck.sh).
#
# Sets the exit node's forwarding policy in this container's network namespace,
# where gnosis_vpn-server creates the WireGuard interface. VPN clients are
# untrusted, so they may only reach public destinations: not the DAppNode host,
# not other packages on dncore_network, not the LAN behind the host.
#
# Rule order is the guarantee: the private-range jump is first in FORWARD, the
# client ACCEPT is last, and the policy is DROP. Ported from wg-hooks.sh +
# iptables.rules in the gvpn-exit-os appliance image, which a DAppNode package
# can't reuse as-is because it never sees the host's network namespace (see
# README).
#
# No rule names the uplink. The container is on dncore_network and on the
# package's own network, and Docker names them eth0/eth1 in either order across
# recreates; a network reconnect can rename one while the container runs. A rule
# pinned to one name forwarded nothing once the default route left through the
# other, because FORWARD's policy dropped every client packet. So clients may
# leave through any interface but the tunnel itself, and isolation rests on
# GVPN_PRIVATE, which drops every non-public destination before that ACCEPT.
#
# It also keeps WireGuard's own packets to node coming from the fixed address
# node sends to (see WG_SOURCE_RULE).
set -euo pipefail

WG_IF="wggvpn"
# WireGuard's ListenPort in wggvpn.conf.tpl.
WG_PORT=51820
# The address node sends WireGuard traffic to. Must match ADDRESS in
# gvpn-fixed-address.sh, which adds it to the dncore_network interface next to
# the address Docker assigned.
FIXED_ADDRESS=172.33.255.254
PRIVATE_CHAIN="GVPN_PRIVATE"
# Filled by gvpn-blocklist-update.sh, which entrypoint.sh starts; this hook only
# drops traffic against it, and leaves the set in the kernel on `down` so the
# refresher keeps working across interface restarts.
BLOCKLIST_SET="${GVPN_BLOCKLIST_IPSET_NAME:-gvpn-blocklist}"
BLOCKLIST_MAXELEM="${GVPN_BLOCKLIST_MAXELEM:-131072}"
SHAPING_BIN="${GVPN_SHAPING_BIN:-/app/gvpn-peer-shaping.sh}"

usage() {
  echo "usage: ${0} up|down|check <client-cidr> <server-address>" >&2
  exit 64
}

[[ $# -eq 3 ]] || usage
action="$1"
client_cidr="$2"
server_address="$3"

# Destinations a VPN client must never reach: RFC1918 (the LAN and Docker's
# default network pool), CGNAT, link-local, loopback, "this network" and
# multicast/reserved.
PRIVATE_NETS=(
  10.0.0.0/8
  172.16.0.0/12
  192.168.0.0/16
  100.64.0.0/10
  169.254.0.0/16
  127.0.0.0/8
  0.0.0.0/8
  224.0.0.0/3
  # DAppNode's dncore_network (every package and the dappmanager). It is not in
  # RFC1918, so without this entry the dappmanager stays reachable.
  172.33.0.0/16
)

PRIVATE_JUMP=(FORWARD -i "${WG_IF}" -j "${PRIVATE_CHAIN}")
BLOCKLIST_DST_DROP=(FORWARD -i "${WG_IF}" -m set --match-set "${BLOCKLIST_SET}" dst -j DROP)
BLOCKLIST_SRC_DROP=(FORWARD -o "${WG_IF}" -m set --match-set "${BLOCKLIST_SET}" src -j DROP)
CLIENT_ACCEPT=(FORWARD -i "${WG_IF}" ! -o "${WG_IF}" -j ACCEPT)
# shellcheck disable=SC2054  # the comma belongs to --ctstate, not the array
RETURN_ACCEPT=(FORWARD -o "${WG_IF}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT)
# The GnosisVPN client pings the WireGuard server address (`connection.ping`,
# default 10.128.0.1) to verify the tunnel. Accept only that echo request;
# everything else from clients is dropped, the control API on port 8000 included.
PING_ACCEPT=(INPUT -s "${client_cidr}" -d "${server_address}/32" -i "${WG_IF}" -p icmp -m icmp --icmp-type 8 -j ACCEPT)
CLIENT_DROP=(INPUT -i "${WG_IF}" -j DROP)
NAT_RULE=(POSTROUTING -s "${client_cidr}" ! -o "${WG_IF}" -j MASQUERADE)
# WireGuard answers node from the address node wrote to, FIXED_ADDRESS, until a
# handshake goes unanswered. Then it forgets that address, and the kernel picks
# the interface's own Docker address instead. hoprd only accepts packets from
# FIXED_ADDRESS:WG_PORT on a session's bridge and closes the bridge for good on
# anything else ("data from foreign client not allowed"), so a short stall left
# the session dead. This rewrites the source of WireGuard's own packets (a
# local source, UDP from WG_PORT) to FIXED_ADDRESS:WG_PORT. Forwarded client
# traffic has no local source, so it is not touched. The port is fixed: a
# packet that would collide with a flow node already has open is dropped rather
# than sent from another port, which hoprd would reject just the same, and the
# client's next handshake through node restores the right address.
WG_SOURCE_RULE=(POSTROUTING -p udp --sport "${WG_PORT}" -m addrtype --src-type LOCAL
  ! -s "${FIXED_ADDRESS}/32" -j SNAT --to-source "${FIXED_ADDRESS}:${WG_PORT}")

# The interface the IPv4 default route leaves through, or nothing if there is
# none. Only logged and checked: no rule depends on it. awk reads all input, so
# ip never hits a closed pipe.
default_route_dev() {
  ip -4 route show default |
    awk '!dev { for (i = 1; i < NF; i++) if ($i == "dev") dev = $(i + 1) } END { if (dev) print dev }'
}

# Every subnet this container is directly attached to, whatever DAppNode
# assigned, so isolation doesn't rely on the static entries above. Read from
# the kernel's routes for all interfaces: client traffic may leave through any
# of them.
attached_networks() {
  # awk reads all input, so ip never hits a closed pipe and pipefail only
  # reports a real ip failure.
  if ! ip -4 route show proto kernel scope link | awk '{ print $1 }'; then
    echo "wg-hooks: cannot read this container's routes" >&2
    return 1
  fi
}

private_nets() {
  local attached
  attached="$(attached_networks)" || return 1
  printf '%s\n' "${PRIVATE_NETS[@]}" "${attached}" | awk 'NF && !seen[$0]++'
}

up() {
  # gnosis_vpn-server can bring the interface up again without PreDown (hard
  # kill, interface sync), so clear old rules first to avoid duplicates.
  down

  # Rules for a missing interface match nothing and raise no error, which
  # would silently leave the control API reachable. Refuse instead.
  if ! ip link show dev "${WG_IF}" >/dev/null 2>&1; then
    echo "wg-hooks: ${WG_IF} does not exist; refusing to install forwarding rules" >&2
    exit 1
  fi
  # In the server log, so the path out shows without a shell in the container.
  # No default route is not fatal: the rules name no interface, so they forward
  # as soon as one appears. The health check reports it meanwhile.
  local via
  via="$(default_route_dev)" || via=""
  if [[ -n "${via}" ]]; then
    echo "wg-hooks: VPN clients leave through ${via}, the default route" >&2
  else
    echo "wg-hooks: no IPv4 default route yet; VPN clients reach nothing until there is one" >&2
  fi

  # Fail closed first: a client packet arriving mid-install is dropped.
  iptables -P FORWARD DROP
  iptables -N "${PRIVATE_CHAIN}" 2>/dev/null || iptables -F "${PRIVATE_CHAIN}"
  # Collected first, not read from a process substitution (bash ignores its
  # failure): a range that can't be determined must stop the hook.
  local nets net
  nets="$(private_nets)"
  while IFS= read -r net; do
    iptables -A "${PRIVATE_CHAIN}" -d "${net}" -j DROP
  done <<<"${nets}"
  # The blocklist rules resolve the set name, so it has to exist first. The
  # refresher fills this same set in place with ipset swap.
  ipset create "${BLOCKLIST_SET}" hash:net family inet maxelem "${BLOCKLIST_MAXELEM}" -exist

  # -I without a rule number inserts at the head, ahead of anything else, so
  # every drop lands in front of the client ACCEPT below.
  iptables -I "${BLOCKLIST_DST_DROP[@]}"
  iptables -I "${BLOCKLIST_SRC_DROP[@]}"
  iptables -I "${PRIVATE_JUMP[@]}"
  iptables -A "${CLIENT_ACCEPT[@]}"
  iptables -A "${RETURN_ACCEPT[@]}"
  iptables -I "${CLIENT_DROP[@]}"
  iptables -I "${PING_ACCEPT[@]}"

  # tc and the ifb/sch_* modules come from the DAppNode host's kernel, which this
  # container cannot load modules into. A host without them gets an unshaped exit
  # node and this line in the log, rather than no exit node at all.
  if ! "${SHAPING_BIN}" up; then
    echo "wg-hooks: per-peer shaping failed; VPN clients are not rate limited" >&2
  fi

  iptables -t nat -A "${NAT_RULE[@]}"

  # Not fatal: without it sessions are fragile, not open or blocked, and the
  # health check reports it.
  if ! iptables -t nat -A "${WG_SOURCE_RULE[@]}"; then
    echo "wg-hooks: cannot pin WireGuard's source to ${FIXED_ADDRESS}; a session that stalls may not recover" >&2
  fi
}

down() {
  iptables -t nat -D "${WG_SOURCE_RULE[@]}" 2>/dev/null || true
  iptables -t nat -D "${NAT_RULE[@]}" 2>/dev/null || true
  "${SHAPING_BIN}" down 2>/dev/null || true
  iptables -D "${PING_ACCEPT[@]}" 2>/dev/null || true
  iptables -D "${CLIENT_DROP[@]}" 2>/dev/null || true
  iptables -D "${RETURN_ACCEPT[@]}" 2>/dev/null || true
  iptables -D "${CLIENT_ACCEPT[@]}" 2>/dev/null || true
  iptables -D "${PRIVATE_JUMP[@]}" 2>/dev/null || true
  iptables -D "${BLOCKLIST_SRC_DROP[@]}" 2>/dev/null || true
  iptables -D "${BLOCKLIST_DST_DROP[@]}" 2>/dev/null || true
  iptables -F "${PRIVATE_CHAIN}" 2>/dev/null || true
  iptables -X "${PRIVATE_CHAIN}" 2>/dev/null || true
  # FORWARD stays DROP on purpose: nothing forwards without the interface, and
  # a hook that failed half way must not leave the namespace open.
  # The blocklist set stays too: emptying it on every interface sync would
  # leave the blocklist inactive until the next refresh.
}

# Read-only: whether everything `up` installs is in place and VPN clients can
# reach the internet right now. Prints each problem and fails if there is one.
# For the image's HEALTHCHECK, through gvpn-healthcheck.sh.
check() {
  local problems=() rules net nets via

  ip link show dev "${WG_IF}" >/dev/null 2>&1 || problems+=("${WG_IF} does not exist")

  rules="$(iptables -t filter -S FORWARD 2>&1)" || problems+=("cannot read FORWARD: ${rules}")
  [[ "$(sed -n 1p <<<"${rules}")" == "-P FORWARD DROP" ]] ||
    problems+=("FORWARD policy is not DROP")
  [[ "$(sed -n 2p <<<"${rules}")" == "-A ${PRIVATE_JUMP[*]}" ]] ||
    problems+=("the ${PRIVATE_CHAIN} jump is not the first FORWARD rule")

  require_rule filter "the private-range jump" "${PRIVATE_JUMP[@]}"
  require_rule filter "the blocklist drop to clients' destinations" "${BLOCKLIST_DST_DROP[@]}"
  require_rule filter "the blocklist drop on the way back" "${BLOCKLIST_SRC_DROP[@]}"
  require_rule filter "the client ACCEPT" "${CLIENT_ACCEPT[@]}"
  require_rule filter "the return-traffic ACCEPT" "${RETURN_ACCEPT[@]}"
  require_rule filter "the tunnel-check ping ACCEPT" "${PING_ACCEPT[@]}"
  require_rule filter "the INPUT drop from clients" "${CLIENT_DROP[@]}"
  require_rule nat "the client MASQUERADE" "${NAT_RULE[@]}"
  require_rule nat "the WireGuard source-address SNAT" "${WG_SOURCE_RULE[@]}"

  # Read again, not taken from `up`: a network attached since then must be
  # dropped too.
  if nets="$(private_nets)"; then
    while IFS= read -r net; do
      require_rule filter "the drop of ${net}" "${PRIVATE_CHAIN}" -d "${net}" -j DROP
    done <<<"${nets}"
  else
    problems+=("cannot read the attached subnets")
  fi

  via="$(default_route_dev)" || via=""
  [[ -n "${via}" ]] || problems+=("no IPv4 default route")
  [[ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" == 1 ]] ||
    problems+=("net.ipv4.ip_forward is not 1 on the DAppNode host")

  if ((${#problems[@]})); then
    printf '%s\n' "${problems[@]}"
    return 1
  fi
  echo "VPN clients leave through ${via}, the default route"
}

# require_rule TABLE DESCRIPTION RULE...: adds to check's problems if RULE is not
# in TABLE.
require_rule() {
  local table="$1" description="$2"
  shift 2
  iptables -t "${table}" -C "$@" >/dev/null 2>&1 || problems+=("missing ${description}")
}

main() {
  case "${action}" in
    up) up ;;
    down) down ;;
    check) check ;;
    *) usage ;;
  esac
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
