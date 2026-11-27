#!/bin/bash
# The image's HEALTHCHECK (see the Dockerfile): unhealthy while VPN clients
# can't be forwarded to the internet, e.g. the forwarding rules are missing or
# there is no default route. Otherwise the exit node fails silently: sessions
# open and the tunnel-check ping answers, but nothing else gets through.
#
# `wg-hooks.sh check` does the checking, with the arguments wg-quick runs the
# hook with, read from the rendered wggvpn.conf so the two can't disagree.
# Docker keeps a check's output only in `docker inspect`, so a change of state
# is also written to the container log, where DAppNode shows it.
set -euo pipefail

CONF="${GVPN_WG_CONF:-/app/wggvpn.conf}"
HOOK="${GVPN_WG_HOOK:-/app/wg-hooks.sh}"
# The last result, so the container log gets one line per change rather than
# one per check.
STATE="${GVPN_HEALTH_STATE:-/tmp/gvpn-health}"
# PID 1's stderr is the container log.
LOG="${GVPN_HEALTH_LOG:-/proc/1/fd/2}"

log() {
  { echo "$*" >>"${LOG}"; } 2>/dev/null || true
}

status=0
args="$(sed -n 's|^PostUp = [^ ]*wg-hooks.sh up ||p' "${CONF}" 2>/dev/null || true)"
if [[ -z "${args}" ]]; then
  report="no PostUp hook in ${CONF}"
  status=1
else
  # Word splitting is the point: the two arguments the hook runs with.
  # shellcheck disable=SC2086
  report="$("${HOOK}" check ${args} 2>&1)" || status=1
fi
echo "${report}"

previous="$(cat "${STATE}" 2>/dev/null || true)"
if ((status == 0)); then
  if [[ -n "${previous}" && "${previous}" != ok ]]; then
    log "gvpn-health: VPN clients are forwarded again. ${report}"
  fi
  current=ok
else
  if [[ "${previous}" != "${report}" ]]; then
    log "gvpn-health: VPN clients can't be forwarded to the internet: ${report//$'\n'/; }"
  fi
  current="${report}"
fi
{ printf '%s' "${current}" >"${STATE}"; } 2>/dev/null || true
exit "${status}"
