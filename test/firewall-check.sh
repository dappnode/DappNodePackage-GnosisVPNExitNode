#!/bin/bash
# Runs inside a throwaway privileged container (see test/firewall.sh), so the
# rules wg-hooks.sh installs land in a network namespace the test can discard.
# A veth pair named wggvpn stands in for WireGuard and a second namespace for a
# VPN client, so probes are really forwarded across wggvpn, not just checked
# against the ruleset.
set -euo pipefail

HOOK=/app/wg-hooks.sh
HEALTHCHECK=/app/gvpn-healthcheck.sh
WG_IF=wggvpn
CHAIN_PRIVATE=GVPN_PRIVATE
# The hook also runs the per-peer shaping; that is test/traffic-check.sh's
# subject, so stub it out here rather than mount it and depend on tc and ifb.
export GVPN_SHAPING_BIN=/bin/true
CLIENT_CIDR=10.128.0.0/24
SERVER_ADDRESS=10.128.0.1
CLIENT_ADDRESS=10.128.0.2
# The uplink is a dummy on a public-looking range, so the subnet wg-hooks.sh
# derives from it can't be confused with a static private range.
UPLINK=eth1
UPLINK_SUBNET=198.51.100.0/24
# Where the uplink comes back after a simulated network reconnect.
RECONNECTED_UPLINK=eth2
# TEST-NET-3, routed out the uplink: public but never reachable, so a probe to
# it can only prove that FORWARD accepted it.
PUBLIC_PROBE=203.0.113.1
CLIENT_NS=vpn-client
CLIENT_IF=veth-client
# The rules as `iptables -S` prints them. Neither names the uplink.
CLIENT_ACCEPT_SPEC="-i ${WG_IF} ! -o ${WG_IF} -j ACCEPT"
MASQUERADE_SPEC="-s ${CLIENT_CIDR} ! -o ${WG_IF} -j MASQUERADE"
# WireGuard's port and the fixed address node sends to, read from the hook so
# the test follows it, and the rule that keeps WireGuard's packets to node
# coming from that address.
WG_PORT="$(sed -n 's/^WG_PORT=//p' "${HOOK}")"
FIXED_ADDRESS="$(sed -n 's/^FIXED_ADDRESS=//p' "${HOOK}")"
WG_SOURCE_SPEC="-j SNAT --to-source ${FIXED_ADDRESS}:${WG_PORT}"
# A namespace standing in for node, behind a veth that carries both the
# address Docker assigns and the fixed one, as dncore_network's interface does.
NODE_NS=node
NODE_IF=veth-node
DNCORE_IF=dncore0
DOCKER_ADDRESS=172.33.0.4
NODE_ADDRESS=172.33.0.2

# Every destination the hook should drop, including the uplink subnet it
# reads at runtime.
DROPPED_NETS=(
  10.0.0.0/8
  172.16.0.0/12
  192.168.0.0/16
  100.64.0.0/10
  169.254.0.0/16
  127.0.0.0/8
  0.0.0.0/8
  224.0.0.0/3
  172.33.0.0/16
  "${UPLINK_SUBNET}"
)

failures=0
pass() { echo "ok: $*"; }
fail() {
  echo "FAIL: $*" >&2
  failures=$((failures + 1))
}

setup() {
  # The uplink is the default route, as dncore_network is on the real exit node,
  # so a private destination the hook missed would leave through it and match
  # the client ACCEPT. The container's own eth0 stays, as the package's other
  # network does, so forwarding out eth1 proves the rules don't assume eth0.
  ip link add "${UPLINK}" type dummy
  ip addr add 198.51.100.10/24 dev "${UPLINK}"
  ip link set "${UPLINK}" up
  ip route replace default dev "${UPLINK}"

  # The tunnel, and the client behind it.
  ip netns add "${CLIENT_NS}"
  ip link add "${WG_IF}" type veth peer name "${CLIENT_IF}"
  ip link set "${CLIENT_IF}" netns "${CLIENT_NS}"
  ip addr add "${SERVER_ADDRESS}/24" dev "${WG_IF}"
  ip link set "${WG_IF}" up
  ip -n "${CLIENT_NS}" addr add "${CLIENT_ADDRESS}/24" dev "${CLIENT_IF}"
  ip -n "${CLIENT_NS}" link set "${CLIENT_IF}" up
  ip -n "${CLIENT_NS}" link set lo up
  # Full tunnel: all client traffic goes through wggvpn (the client's
  # wireguard.allowed_ips defaults to 0.0.0.0/0).
  ip -n "${CLIENT_NS}" route add default via "${SERVER_ADDRESS}"

  # An address outside the uplink and tunnel networks, standing in for the
  # exit node's other interfaces.
  OTHER_ADDRESS="$(ip -4 -o addr show dev eth0 | awk '{ print $4 }' | cut -d/ -f1)"
  [ -n "${OTHER_ADDRESS}" ] || {
    echo "no IPv4 address on eth0 to probe the control API on" >&2
    exit 1
  }
}

# Packet count of the rule in CHAIN whose `iptables -S -v` line contains SPEC,
# with the `-c PACKETS BYTES` counters stripped. Counters are zeroed before
# every probe, so the count belongs to that probe. NAMESPACE reads another
# network namespace's rules.
counter() {
  local chain="$1" spec="$2" table="${3:-filter}" namespace="${4:-}" ipt=(iptables)
  [ -z "${namespace}" ] || ipt=(ip netns exec "${namespace}" iptables)
  "${ipt[@]}" -t "${table}" -S "${chain}" -v | awk -v want="${spec}" -v prefix="-A ${chain} " '
    {
      line = $0
      pkts = "missing"
      if (match(line, / -c [0-9]+ [0-9]+/)) {
        split(substr(line, RSTART + 4, RLENGTH - 4), counts, " ")
        pkts = counts[1]
        line = substr(line, 1, RSTART - 1) substr(line, RSTART + RLENGTH)
      }
      # This chain only, so a spec cannot match a rule somewhere else.
      if (index(line, prefix) == 1 && index(line, want) > 0) { print pkts; found = 1; exit }
    }
    END { if (!found) print "missing" }
  '
}

# expect_rule_count CHAIN SPEC COUNT DESCRIPTION
expect_rule_count() {
  local chain="$1" spec="$2" count="$3" description="$4" actual
  actual="$(iptables -t filter -S "${chain}" | grep -cF -- "${spec}" || true)"
  if [ "${actual}" -eq "${count}" ]; then
    pass "${description}"
  else
    fail "${description}: ${actual} rules match '${spec}' in ${chain}, expected ${count}"
  fi
}

expect_matched() {
  local chain="$1" spec="$2" description="$3" pkts
  pkts="$(counter "${chain}" "${spec}")"
  if [ "${pkts}" = missing ]; then
    fail "${description}: no rule '${spec}' in ${chain}"
  elif [ "${pkts}" -lt 1 ]; then
    fail "${description}: rule '${spec}' in ${chain} matched ${pkts} packets"
  else
    pass "${description}"
  fi
}

expect_unmatched() {
  local chain="$1" spec="$2" description="$3" pkts
  pkts="$(counter "${chain}" "${spec}")"
  if [ "${pkts}" = missing ]; then
    fail "${description}: no rule '${spec}' in ${chain}"
  elif [ "${pkts}" -ne 0 ]; then
    fail "${description}: rule '${spec}' in ${chain} matched ${pkts} packets"
  else
    pass "${description}"
  fi
}

# expect_no_private_drop DESCRIPTION: none of the private-range rules matched.
expect_no_private_drop() {
  local description="$1" net pkts
  for net in "${DROPPED_NETS[@]}"; do
    pkts="$(counter "${CHAIN_PRIVATE}" "-d ${net} -j DROP")"
    if [ "${pkts}" = missing ]; then
      fail "${description}: no rule for ${net} in ${CHAIN_PRIVATE}"
      return 0
    elif [ "${pkts}" -ne 0 ]; then
      fail "${description}: ${CHAIN_PRIVATE} dropped ${pkts} packets to ${net}"
      return 0
    fi
  done
  pass "${description}"
}

# probe_from_client DESTINATION: one ICMP echo sent as the VPN client.
probe_from_client() {
  ip netns exec "${CLIENT_NS}" ping -c 1 -W 1 "$1" >/dev/null 2>&1 || true
}

zero_counters() {
  local chain
  for chain in FORWARD INPUT "${CHAIN_PRIVATE}"; do
    iptables -t filter -Z "${chain}"
  done
  iptables -t nat -Z POSTROUTING
}

# expect_masqueraded DESCRIPTION: the client MASQUERADE matched since the last
# zero_counters. NAT sees only a connection's first packet, and every ping is
# a new one.
expect_masqueraded() {
  local description="$1" pkts
  pkts="$(counter POSTROUTING "${MASQUERADE_SPEC}" nat)"
  if [ "${pkts}" = missing ]; then
    fail "${description}: no rule '${MASQUERADE_SPEC}' in POSTROUTING"
  elif [ "${pkts}" -lt 1 ]; then
    fail "${description}: the MASQUERADE matched ${pkts} packets"
  else
    pass "${description}"
  fi
}

# expect_check_passes / expect_check_fails PROBLEM DESCRIPTION: what
# `wg-hooks.sh check`, the health check, says about the current state.
expect_check_passes() {
  local description="$1" out
  if out="$("${HOOK}" check "${CLIENT_CIDR}" "${SERVER_ADDRESS}" 2>&1)"; then
    pass "${description}"
  else
    fail "${description}: check failed with: ${out//$'\n'/; }"
  fi
}
expect_check_fails() {
  local problem="$1" description="$2" out
  if out="$("${HOOK}" check "${CLIENT_CIDR}" "${SERVER_ADDRESS}" 2>&1)"; then
    fail "${description}: check passed"
  elif grep -qF -- "${problem}" <<<"${out}"; then
    pass "${description}"
  else
    fail "${description}: check failed without '${problem}': ${out//$'\n'/; }"
  fi
}

setup

# --- the hook installs isolation, and installing it twice does not stack ------
"${HOOK}" up "${CLIENT_CIDR}" "${SERVER_ADDRESS}"
"${HOOK}" up "${CLIENT_CIDR}" "${SERVER_ADDRESS}"

if iptables -t filter -S FORWARD | grep -qxF -- "-A FORWARD ${CLIENT_ACCEPT_SPEC}"; then
  pass "the client ACCEPT lets clients out any interface but the tunnel"
else
  fail "no client ACCEPT '${CLIENT_ACCEPT_SPEC}'"
fi
if iptables-save | grep -E -- '-A (FORWARD|POSTROUTING) .*-o eth[0-9]'; then
  fail "a forwarding rule names an uplink interface, which Docker can rename"
else
  pass "no forwarding rule names an uplink interface"
fi
expect_check_passes "the health check passes once the hook is up"

forward_policy="$(iptables -t filter -S FORWARD | sed -n '1p')"
if [ "${forward_policy}" = "-P FORWARD DROP" ]; then
  pass "FORWARD policy is DROP"
else
  fail "FORWARD policy is '${forward_policy}', expected '-P FORWARD DROP'"
fi

# hoprd opens new connections to the control API and WireGuard port from
# dncore_network, so INPUT must stay ACCEPT or the exit node breaks.
# Only the tunnel is filtered.
input_policy="$(iptables -t filter -S INPUT | sed -n '1p')"
if [ "${input_policy}" = "-P INPUT ACCEPT" ]; then
  pass "INPUT policy is ACCEPT, so hoprd can still reach the exit node"
else
  fail "INPUT policy is '${input_policy}', expected '-P INPUT ACCEPT'"
fi

# One of each, not a stack of them from the second `up`.
expect_rule_count FORWARD "-i ${WG_IF}" 3 "FORWARD has one private jump, one blocklist drop and one client accept"
expect_rule_count INPUT "-i ${WG_IF}" 2 "INPUT has exactly one ping accept and one client drop"

first_forward_rule="$(iptables -t filter -S FORWARD | sed -n '2p')"
if [ "${first_forward_rule}" = "-A FORWARD -i ${WG_IF} -j ${CHAIN_PRIVATE}" ]; then
  pass "the private-range jump is the first FORWARD rule"
else
  fail "first FORWARD rule is '${first_forward_rule}', expected the ${CHAIN_PRIVATE} jump"
fi

for net in "${DROPPED_NETS[@]}"; do
  if iptables -t filter -S "${CHAIN_PRIVATE}" | grep -qxF -- "-A ${CHAIN_PRIVATE} -d ${net} -j DROP"; then
    pass "${CHAIN_PRIVATE} drops ${net}"
  else
    fail "${CHAIN_PRIVATE} does not drop ${net}"
  fi
done

masquerade_count="$(iptables -t nat -S POSTROUTING | grep -cF -- "${MASQUERADE_SPEC}" || true)"
if [ "${masquerade_count}" -eq 1 ]; then
  pass "exactly one MASQUERADE rule for ${CLIENT_CIDR}"
else
  fail "found ${masquerade_count} MASQUERADE rules for ${CLIENT_CIDR}, expected 1"
fi
wg_source_count="$(iptables -t nat -S POSTROUTING | grep -cF -- "${WG_SOURCE_SPEC}" || true)"
if [ "${wg_source_count}" -eq 1 ]; then
  pass "exactly one rule pins WireGuard's source to ${FIXED_ADDRESS}:${WG_PORT}"
else
  fail "found ${wg_source_count} rules '${WG_SOURCE_SPEC}', expected 1"
fi

# --- a VPN client cannot reach private destinations ---------------------------
zero_counters
probe_from_client 192.168.1.1
expect_matched "${CHAIN_PRIVATE}" "-d 192.168.0.0/16" "client to a LAN address hits the private drop"
expect_unmatched FORWARD "${CLIENT_ACCEPT_SPEC}" "client to a LAN address is not forwarded"

zero_counters
probe_from_client 172.33.0.1
expect_matched "${CHAIN_PRIVATE}" "-d 172.33.0.0/16" "client to the DAppNode host hits the private drop"
expect_unmatched FORWARD "${CLIENT_ACCEPT_SPEC}" "client to the DAppNode host is not forwarded"

zero_counters
probe_from_client 198.51.100.20
expect_matched "${CHAIN_PRIVATE}" "-d ${UPLINK_SUBNET}" "client to another host on the exit's own network hits the private drop"
expect_unmatched FORWARD "${CLIENT_ACCEPT_SPEC}" "client to another host on the exit's own network is not forwarded"

zero_counters
probe_from_client 10.99.0.1
expect_matched "${CHAIN_PRIVATE}" "-d 10.0.0.0/8" "client to an address in the tunnel's own /8 hits the private drop"

# --- a VPN client still reaches public destinations ---------------------------
zero_counters
probe_from_client "${PUBLIC_PROBE}"
expect_matched FORWARD "${CLIENT_ACCEPT_SPEC}" "client to a public address is forwarded"
expect_masqueraded "client to a public address is masqueraded"
expect_no_private_drop "client to a public address is not dropped by the private ranges"

# --- the health check notices what breaks forwarding --------------------------
iptables -D FORWARD ${CLIENT_ACCEPT_SPEC}
expect_check_fails "missing the client ACCEPT" "the health check fails without the client ACCEPT"
iptables -A FORWARD ${CLIENT_ACCEPT_SPEC}
iptables -t nat -D POSTROUTING ${MASQUERADE_SPEC}
expect_check_fails "missing the client MASQUERADE" "the health check fails without the MASQUERADE"
iptables -t nat -A POSTROUTING ${MASQUERADE_SPEC}
wg_source_rule="$(iptables -t nat -S POSTROUTING | grep -F -- "${WG_SOURCE_SPEC}" || true)"
[ -z "${wg_source_rule}" ] || iptables -t nat ${wg_source_rule/#-A/-D}
expect_check_fails "missing the WireGuard source-address SNAT" "the health check fails without the WireGuard source SNAT"
[ -z "${wg_source_rule}" ] || iptables -t nat ${wg_source_rule}
ip route del default dev "${UPLINK}"
expect_check_fails "no IPv4 default route" "the health check fails with no default route"
ip route replace default dev "${UPLINK}"
# A network attached after `up` whose subnet nothing drops yet.
ip link add late0 type dummy
ip addr add 192.0.2.10/24 dev late0
ip link set late0 up
expect_check_fails "missing the drop of 192.0.2.0/24" "the health check fails for a subnet attached after up"
ip link del late0
expect_check_passes "the health check passes again once all of that is restored"

# gvpn-healthcheck.sh runs the check with the arguments from the rendered
# wggvpn.conf, and logs a line to the container log only when the result changes.
health_dir="$(mktemp -d)"
printf 'PostUp = /app/wg-hooks.sh up %s %s\n' "${CLIENT_CIDR}" "${SERVER_ADDRESS}" >"${health_dir}/wggvpn.conf"
run_healthcheck() {
  GVPN_WG_CONF="${health_dir}/wggvpn.conf" GVPN_HEALTH_STATE="${health_dir}/state" \
    GVPN_HEALTH_LOG="${health_dir}/log" "${HEALTHCHECK}" >/dev/null 2>&1
}
log_lines() { cat "${health_dir}/log" 2>/dev/null | wc -l | tr -d ' '; }
if run_healthcheck && [ "$(log_lines)" -eq 0 ]; then
  pass "the image's health check passes, and logs nothing while healthy"
else
  fail "the image's health check failed, or logged, with the hook up"
fi
ip route del default dev "${UPLINK}"
run_healthcheck && fail "the image's health check passed with no default route" ||
  pass "the image's health check fails with no default route"
run_healthcheck || true
if [ "$(log_lines)" -eq 1 ] && grep -qF "no IPv4 default route" "${health_dir}/log"; then
  pass "the container log gets one line for the failure, not one per check"
else
  fail "expected one log line naming the missing default route, got: $(cat "${health_dir}/log" 2>/dev/null)"
fi
ip route replace default dev "${UPLINK}"
if run_healthcheck && [ "$(log_lines)" -eq 2 ] && tail -n 1 "${health_dir}/log" | grep -qF "forwarded again"; then
  pass "the image's health check recovers, and logs that it did"
else
  fail "the image's health check did not recover or log it: $(cat "${health_dir}/log" 2>/dev/null)"
fi
rm -rf "${health_dir}"

# --- the client's tunnel-verification ping still reaches the exit -------------
zero_counters
probe_from_client "${SERVER_ADDRESS}"
expect_matched INPUT "-i ${WG_IF} -p icmp -m icmp --icmp-type 8 -j ACCEPT" "client ping to the WireGuard address is accepted"
expect_unmatched INPUT "-i ${WG_IF} -j DROP" "client ping to the WireGuard address is not dropped"

# --- ...and nothing else from the tunnel reaches the exit ---------------------
# The drop is protocol- and port-agnostic, so an echo to the exit's own
# address proves the control API on it is unreachable.
zero_counters
probe_from_client "${OTHER_ADDRESS}"
expect_matched INPUT "-i ${WG_IF} -j DROP" "client to the exit's other addresses is dropped"

# --- WireGuard's packets reach node from the fixed address --------------------
# What killed LT sessions after a stall: WireGuard retried a handshake from the
# interface's Docker address, and hoprd closed the session's bridge, on which
# only FIXED_ADDRESS:WG_PORT may send. nc bound to WG_PORT sends the way
# WireGuard does once it has forgotten the address: the kernel picks the source.
ip netns add "${NODE_NS}"
ip link add "${DNCORE_IF}" type veth peer name "${NODE_IF}"
ip link set "${NODE_IF}" netns "${NODE_NS}"
ip addr add "${DOCKER_ADDRESS}/16" dev "${DNCORE_IF}"
ip addr add "${FIXED_ADDRESS}/32" dev "${DNCORE_IF}"
ip link set "${DNCORE_IF}" up
ip -n "${NODE_NS}" addr add "${NODE_ADDRESS}/16" dev "${NODE_IF}"
ip -n "${NODE_NS}" link set "${NODE_IF}" up
# node counts what reaches it: from FIXED_ADDRESS:WG_PORT, or from anywhere else.
ip netns exec "${NODE_NS}" iptables -A INPUT -p udp -s "${FIXED_ADDRESS}" --sport "${WG_PORT}" -j ACCEPT
ip netns exec "${NODE_NS}" iptables -A INPUT -p udp -j DROP
FROM_FIXED_SPEC="--sport ${WG_PORT} -j ACCEPT"
FROM_ELSEWHERE_SPEC="-p udp -j DROP"

# send_as_wireguard PORT: one datagram from WG_PORT to node's PORT.
send_as_wireguard() {
  echo probe | nc -u -p "${WG_PORT}" -w 1 "${NODE_ADDRESS}" "$1" >/dev/null 2>&1 || true
}
node_received() { counter INPUT "$1" filter "${NODE_NS}"; }

zero_counters
ip netns exec "${NODE_NS}" iptables -Z INPUT
send_as_wireguard 40000
from_fixed="$(node_received "${FROM_FIXED_SPEC}")"
from_elsewhere="$(node_received "${FROM_ELSEWHERE_SPEC}")"
if [ "${from_fixed}" -ge 1 ] && [ "${from_elsewhere}" -eq 0 ]; then
  pass "WireGuard's packet to node leaves from ${FIXED_ADDRESS}:${WG_PORT}, not the Docker address"
else
  fail "node got ${from_fixed} packets from ${FIXED_ADDRESS}:${WG_PORT} and ${from_elsewhere} from elsewhere, expected 1 and 0"
fi

# node already has a flow open to FIXED_ADDRESS:WG_PORT from this port, as
# hoprd's bridge does. The rewritten packet would collide with it, so the
# kernel drops it; it must never arrive from another address.
echo open | ip netns exec "${NODE_NS}" nc -u -p 40001 -w 1 "${FIXED_ADDRESS}" "${WG_PORT}" >/dev/null 2>&1 || true
zero_counters
ip netns exec "${NODE_NS}" iptables -Z INPUT
send_as_wireguard 40001
snat_matched="$(counter POSTROUTING "${WG_SOURCE_SPEC}" nat)"
from_elsewhere="$(node_received "${FROM_ELSEWHERE_SPEC}")"
if [ "${snat_matched}" = missing ] || [ "${snat_matched}" -lt 1 ]; then
  fail "the WireGuard source SNAT never saw the packet that collides with node's flow (${snat_matched})"
elif [ "${from_elsewhere}" -ne 0 ]; then
  fail "node got ${from_elsewhere} packets from an address other than ${FIXED_ADDRESS}:${WG_PORT}"
else
  pass "a WireGuard packet that collides with node's open flow is dropped, not sent from the Docker address"
fi

# A VPN client's own traffic from port WG_PORT is forwarded, not WireGuard's,
# so it must be masqueraded and never take the fixed address. The MASQUERADE
# is lifted for one probe, so the source rule sees the packet whatever the
# order of the two.
iptables -t nat -D POSTROUTING ${MASQUERADE_SPEC}
zero_counters
echo probe | ip netns exec "${CLIENT_NS}" nc -u -p "${WG_PORT}" -w 1 "${PUBLIC_PROBE}" 9 >/dev/null 2>&1 || true
snat_matched="$(counter POSTROUTING "${WG_SOURCE_SPEC}" nat)"
iptables -t nat -A POSTROUTING ${MASQUERADE_SPEC}
expect_matched FORWARD "${CLIENT_ACCEPT_SPEC}" "a client's UDP from port ${WG_PORT} is forwarded"
if [ "${snat_matched}" = 0 ]; then
  pass "a client's UDP from port ${WG_PORT} is not given the fixed address"
else
  fail "the WireGuard source SNAT matched ${snat_matched} forwarded client packets"
fi
expect_check_passes "the health check passes with node's network attached"

# --- down removes everything the hook installed -------------------------------
"${HOOK}" down "${CLIENT_CIDR}" "${SERVER_ADDRESS}"

if iptables -t filter -S "${CHAIN_PRIVATE}" >/dev/null 2>&1; then
  fail "${CHAIN_PRIVATE} still exists after down"
else
  pass "${CHAIN_PRIVATE} is gone after down"
fi
if iptables -t filter -S FORWARD | grep -qF -- "-i ${WG_IF}"; then
  fail "FORWARD still has ${WG_IF} rules after down"
else
  pass "FORWARD has no ${WG_IF} rules after down"
fi
forward_policy_after_down="$(iptables -t filter -S FORWARD | sed -n '1p')"
if [ "${forward_policy_after_down}" = "-P FORWARD DROP" ]; then
  pass "FORWARD stays DROP after down"
else
  fail "FORWARD policy is '${forward_policy_after_down}' after down, expected DROP"
fi
if iptables -t nat -S POSTROUTING | grep -qF -- "-j MASQUERADE"; then
  fail "POSTROUTING still masquerades after down"
else
  pass "POSTROUTING has no MASQUERADE rule after down"
fi
if iptables -t nat -S POSTROUTING | grep -qF -- "${WG_SOURCE_SPEC}"; then
  fail "POSTROUTING still rewrites WireGuard's source after down"
else
  pass "POSTROUTING has no WireGuard source SNAT after down"
fi

# --- a hook that fails half way leaves the namespace closed -------------------
# Fail each install step in turn with a mocked iptables on PATH, then check the
# half-installed state still isolates clients: policy DROP, and the private
# jump before any ACCEPT.
closed_after_partial_install() {
  local policy first
  policy="$(iptables -t filter -S FORWARD | sed -n '1p')"
  [ "${policy}" = "-P FORWARD DROP" ] || return 1
  first="$(iptables -t filter -S FORWARD | sed -n '2p')"
  if iptables -t filter -S FORWARD | grep -q -- "-j ACCEPT"; then
    [ "${first}" = "-A FORWARD -i ${WG_IF} -j ${CHAIN_PRIVATE}" ] || return 1
  fi
  if iptables -t filter -S INPUT | grep -q -- "-i ${WG_IF} .*-j ACCEPT"; then
    iptables -t filter -S INPUT | grep -qxF -- "-A INPUT -i ${WG_IF} -j DROP" || return 1
  fi
  return 0
}

mock_bin="$(mktemp -d)"
real_iptables="$(command -v iptables)"
cat >"${mock_bin}/iptables" <<MOCK
#!/bin/bash
# Deletes are always allowed, so the cleanup that starts every install works.
if [ -n "\${FAIL_ON:-}" ] && [[ "\$*" == *"\${FAIL_ON}"* ]] && [[ "\$*" != *"-D "* ]]; then
  echo "mock iptables: failing on '\$*'" >&2
  exit 1
fi
exec "${real_iptables}" "\$@"
MOCK
chmod +x "${mock_bin}/iptables"

for step in "-j ACCEPT" "--ctstate" "--icmp-type"; do
  "${HOOK}" down "${CLIENT_CIDR}" "${SERVER_ADDRESS}"
  if FAIL_ON="${step}" PATH="${mock_bin}:${PATH}" \
    "${HOOK}" up "${CLIENT_CIDR}" "${SERVER_ADDRESS}" 2>/dev/null; then
    fail "the hook reported success although installing '${step}' failed"
  else
    pass "the hook fails when installing '${step}' fails"
  fi
  if closed_after_partial_install; then
    pass "a half-installed hook (failed '${step}') still isolates VPN clients"
  else
    fail "after failing '${step}' a VPN client is no longer isolated"
  fi
done
"${HOOK}" down "${CLIENT_CIDR}" "${SERVER_ADDRESS}"

# Without the WireGuard source SNAT sessions are fragile, not open or blocked,
# so the hook installs everything else, says so, and the health check reports it.
if out="$(FAIL_ON="--to-source" PATH="${mock_bin}:${PATH}" \
  "${HOOK}" up "${CLIENT_CIDR}" "${SERVER_ADDRESS}" 2>&1)"; then
  if grep -qF "cannot pin WireGuard's source" <<<"${out}"; then
    pass "the hook still installs when the WireGuard source SNAT fails, and says so"
  else
    fail "the hook did not log the failed WireGuard source SNAT: ${out//$'\n'/; }"
  fi
else
  fail "the hook failed because the WireGuard source SNAT could not be installed: ${out//$'\n'/; }"
fi
expect_rule_count FORWARD "-i ${WG_IF}" 3 "without the WireGuard source SNAT all FORWARD rules are still installed"
expect_check_fails "missing the WireGuard source-address SNAT" "the health check reports the missing WireGuard source SNAT"
"${HOOK}" down "${CLIENT_CIDR}" "${SERVER_ADDRESS}"

# --- a hook that cannot read the attached subnets refuses to install --------
# Without them only the static ranges cover the exit's own networks, so an `ip`
# failure must stop the hook.
real_ip="$(command -v ip)"
cat >"${mock_bin}/ip" <<MOCK
#!/bin/bash
if [[ "\$*" == *"route show"* ]]; then
  echo "mock ip: failing on '\$*'" >&2
  exit 1
fi
exec "${real_ip}" "\$@"
MOCK
chmod +x "${mock_bin}/ip"

if PATH="${mock_bin}:${PATH}" \
  "${HOOK}" up "${CLIENT_CIDR}" "${SERVER_ADDRESS}" 2>/dev/null; then
  fail "the hook reported success although reading the routes failed"
else
  pass "the hook fails when reading the routes fails"
fi
if closed_after_partial_install; then
  pass "a hook that could not read the routes still isolates VPN clients"
else
  fail "after failing to read the routes a VPN client is no longer isolated"
fi
"${HOOK}" down "${CLIENT_CIDR}" "${SERVER_ADDRESS}"
rm -rf "${mock_bin}"

# --- with no default route the hook installs isolation anyway ---------------
# The rules name no interface, so they forward as soon as a default route
# appears; refusing would leave the exit node down after it did.
ip route del default dev "${UPLINK}"
if "${HOOK}" up "${CLIENT_CIDR}" "${SERVER_ADDRESS}" 2>/dev/null; then
  pass "the hook installs with no default route"
else
  fail "the hook failed with no default route"
fi
expect_rule_count FORWARD "-i ${WG_IF}" 3 "with no default route the hook still installs all FORWARD rules"
ip route replace default dev "${UPLINK}"
zero_counters
probe_from_client "${PUBLIC_PROBE}"
expect_matched FORWARD "${CLIENT_ACCEPT_SPEC}" "client to a public address is forwarded once a default route appears, without re-running the hook"

# --- a network reconnect renames the uplink while the hook is up -------------
# What broke the LT exit node: Docker reattached dncore_network as another ethN,
# so rules installed for the old name forwarded nothing. Here eth1 disappears
# and the same subnet comes back as eth2 with the default route, and the hook
# is not run again.
ip link del "${UPLINK}"
ip link add "${RECONNECTED_UPLINK}" type dummy
ip addr add 198.51.100.11/24 dev "${RECONNECTED_UPLINK}"
ip link set "${RECONNECTED_UPLINK}" up
ip route replace default dev "${RECONNECTED_UPLINK}"

zero_counters
probe_from_client "${PUBLIC_PROBE}"
expect_matched FORWARD "${CLIENT_ACCEPT_SPEC}" "after the reconnect a client to a public address is still forwarded"
expect_masqueraded "after the reconnect a client to a public address is still masqueraded"

zero_counters
probe_from_client 198.51.100.20
expect_matched "${CHAIN_PRIVATE}" "-d ${UPLINK_SUBNET}" "after the reconnect the exit's own network is still dropped"
expect_unmatched FORWARD "${CLIENT_ACCEPT_SPEC}" "after the reconnect the exit's own network is not forwarded"

zero_counters
probe_from_client 172.33.0.1
expect_matched "${CHAIN_PRIVATE}" "-d 172.33.0.0/16" "after the reconnect the DAppNode host is still dropped"
expect_check_passes "after the reconnect the health check still passes"
"${HOOK}" down "${CLIENT_CIDR}" "${SERVER_ADDRESS}"

if [ "${failures}" -ne 0 ]; then
  echo "--- final ruleset ---" >&2
  iptables -t filter -S >&2
  iptables -t nat -S >&2
  echo "${failures} check(s) failed" >&2
  exit 1
fi
echo "all firewall checks passed"
