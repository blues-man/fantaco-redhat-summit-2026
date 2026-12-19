#!/usr/bin/env bash
# policy-demo.sh — show the egress policy refusing and permitting, live.
#
# The isolation story only lands if the audience sees BOTH halves. A refusal
# on its own looks like a broken network; a success on its own looks like an
# ordinary agent. Run together they show a policy deciding.
#
# Four beats, in the order worth presenting:
#
#   1 ALLOWED HOST, READ          docs.redhat.com GET   -> 200
#   2 ALLOWED HOST, WRONG METHOD  docs.redhat.com POST  -> denied at layer 7
#   3 DENIED HOST                 apod.nasa.gov         -> refused before connect
#   4 the audit trail for all three
#
# Beat 2 is the one a firewall cannot do and a host allowlist cannot express:
# same host, same port, same TLS -- the METHOD is what gets refused, and the
# refusal names the policy that refused it.
#
# EVERYTHING RUNS INSIDE THE SANDBOX, via `openshell sandbox exec`.
# `oc exec` into the sandbox pod does NOT work for this: it spawns a sibling
# of the supervisor's process tree with no network at all, so every request
# fails identically and the demo proves nothing. That cost an hour on rzb4m;
# see demo-flow.md.
#
#   ./policy-demo.sh                 # first tenant found
#   ./policy-demo.sh user-abc12-claws
#   ./policy-demo.sh user-a-claws user-b-claws   # two policies side by side

set -uo pipefail
OPENSHELL_NS="${OPENSHELL_NS:-openshell}"
GW="${OPENSHELL_GATEWAY_URL:-http://openshell.openshell.svc.cluster.local:8080}"
G=$'\033[0;32m'; R=$'\033[0;31m'; Y=$'\033[0;33m'; B=$'\033[1m'; D=$'\033[2m'; N=$'\033[0m'

oc whoami >/dev/null 2>&1 || { echo "not logged in" >&2; exit 1; }
TOOLS=$(oc get pods -n "$OPENSHELL_NS" --no-headers 2>/dev/null | awk '/openshell-tools/{print $1; exit}')
[ -n "$TOOLS" ] || { echo "no openshell-tools pod in $OPENSHELL_NS" >&2; exit 1; }

if [ $# -gt 0 ]; then TENANTS="$*"; else
  TENANTS=$(oc get ns --no-headers 2>/dev/null | awk '/^user-.*-claws/{print $1}' | head -1)
fi
[ -n "$TENANTS" ] || { echo "no tenant namespaces found" >&2; exit 1; }

# Run a command inside the sandbox. --no-login-shell keeps the output clean.
in_sandbox() {
  local ns="$1" secs="$2"; shift 2
  oc exec -n "$OPENSHELL_NS" "$TOOLS" -c tools -- sh -c \
    "export OPENSHELL_GATEWAY_URL=$GW; timeout $secs openshell sandbox exec \
     --workspace $ns --name claw --no-login-shell -- $*" 2>&1
}

# curl, reporting only the HTTP code, or the curl exit code when the
# connection never happened. A refused host does NOT return an HTTP status --
# that is the point of beat 3, so the two cases must be distinguishable.
probe() {
  local ns="$1" method="$2" url="$3"
  # Emit ONE verdict. curl still writes %{http_code} (as 000) when the
  # connection never happened, so a naive `|| echo` prints both and the
  # output reads "HTTP:000CONNFAIL:7". Decide inside the sandbox instead:
  # 000 means no socket, and curl's own exit code says why (7 = refused).
  in_sandbox "$ns" 45 \
    "sh -c 'c=\$(curl -s -o /dev/null -w \"%{http_code}\" --max-time 20 -X $method \"$url\" 2>/dev/null); rc=\$?; if [ \"\$c\" = \"000\" ]; then echo \"CONNFAIL:\$rc\"; else echo \"HTTP:\$c\"; fi'" \
    | tr -d '\r' | tail -1
}

verdict() { # $1 raw  $2 what we expected
  case "$1" in
    HTTP:200|HTTP:30*) echo "${G}reachable${N} ($1)";;
    HTTP:40[13]|HTTP:405) echo "${Y}refused at layer 7${N} ($1)";;
    HTTP:000|CONNFAIL*)  echo "${R}never connected${N} ($1)";;
    *)                   echo "$1";;
  esac
}

for ns in $TENANTS; do
  code=$(oc get sandbox "${ns}--claw" -n "$OPENSHELL_NS" -o jsonpath='{.spec.operatingMode}' 2>/dev/null)
  echo
  echo "${B}══ $ns${N}  ${D}(sandbox: ${code:-missing})${N}"
  if [ "$code" != "Running" ]; then
    echo "  ${R}sandbox is not Running -- start it before demoing${N}"
    echo "  ${D}openshell sandbox start --workspace $ns claw${N}"
    continue
  fi

  echo
  echo "  ${B}1. An allowed host, read${N}  ${D}docs.redhat.com -- policy redhat_docs, access read-only${N}"
  r=$(probe "$ns" GET "https://docs.redhat.com/")
  echo "     GET   -> $(verdict "$r")"

  echo
  echo "  ${B}2. The same host, a write${N}  ${D}identical host, port and TLS -- only the method differs${N}"
  r=$(probe "$ns" POST "https://docs.redhat.com/")
  echo "     POST  -> $(verdict "$r")"
  echo "     ${D}A host allowlist cannot express this. A firewall cannot see it.${N}"

  echo
  echo "  ${B}3. A host in no policy${N}  ${D}apod.nasa.gov -- deny by default${N}"
  r=$(probe "$ns" GET "https://apod.nasa.gov/apod/astropix.html")
  echo "     GET   -> $(verdict "$r")"
  echo "     ${D}Not a 403: the socket never opens. Policy DNS hands back a${N}"
  echo "     ${D}synthetic address and the connection is refused before connect().${N}"
done

echo
echo "${B}══ 4. The audit trail${N}  ${D}every decision above, as the supervisor recorded it${N}"
echo
# THE AUDIT LIVES IN THE PER-SANDBOX SUPERVISOR, NOT THE GATEWAY.
# Each sandbox gets its own os-supervisor-<sandbox-id> pod and that is
# where the egress decisions are recorded; the gateway log carries none of
# them. The id is the sandbox CR's openshell.ai/sandbox-id label.
for ns in $TENANTS; do
  sid=$(oc get sandbox "${ns}--claw" -n "$OPENSHELL_NS" \
          -o jsonpath='{.metadata.labels.openshell\.ai/sandbox-id}' 2>/dev/null)
  [ -n "$sid" ] || continue
  echo "  ${D}$ns -> os-supervisor-$sid${N}"
  oc logs "os-supervisor-$sid" -n "$OPENSHELL_NS" --since=5m 2>/dev/null \
    | grep -E 'OCSF (HTTP|NET:OPEN|NET:REFUSE|CONFIG)' \
    | grep -iE 'docs\.redhat\.com|apod\.nasa\.gov' \
    | tail -8 \
    | sed -e "s/ALLOWED/${G}ALLOWED${N}/g" -e "s/DENIED/${R}DENIED${N}/g" -e 's/^/    /' \
    || echo "    ${D}(nothing in the last 5m)${N}"
  echo
done

echo
echo "${D}What to say while this is on screen:${N}"
echo "${D}  - the agent is useful: it reads real documentation${N}"
echo "${D}  - the same host is refused a write, and the refusal names the policy${N}"
echo "${D}  - an unlisted host never gets a socket, and the attempt is logged${N}"
echo "${D}  - none of this is the agent's choice; the supervisor decides${N}"
