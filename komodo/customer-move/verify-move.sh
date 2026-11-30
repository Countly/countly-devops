#!/bin/bash
# Check that a legacy Docker host ended its move onto Komodo in the expected state.
# Read-only: it changes nothing, stops nothing and prints no secret.
#
#   sudo bash verify-move.sh <stack name>        e.g. sudo bash verify-move.sh bestanalytics
#
# Run it on the moved server after the first Komodo Deploy has finished. Every line is
# PASS, WARN or FAIL; the exit code is the number of FAILs (0 = the move is complete).
# The disk snapshots are not visible from the server: the last line prints the gcloud
# command that lists them.
set -uo pipefail

NAME="${1:?usage: sudo bash verify-move.sh <stack name>}"
[ "$(id -u)" = 0 ] || { echo "run it with sudo"; exit 2; }

BASE=/opt/countly
KOM=$BASE/komodo
STACK=$KOM/stacks/$NAME/compose
ENVF=$BASE/.env
FAILS=0 WARNS=0

pass() { printf '  PASS  %s\n' "$*"; }
warn() { printf '  WARN  %s\n' "$*"; WARNS=$((WARNS + 1)); }
fail() { printf '  FAIL  %s\n' "$*"; FAILS=$((FAILS + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1${3:+: $3}"; fi; }
env_get() { grep -E "^$1=" "$2" 2>/dev/null | tail -1 | cut -d= -f2-; }

echo "== Layout"
check "stack checkout $STACK" '[ -f "$STACK/BUNDLE.json" ]' "missing: was Pull/Deploy run for stack '$NAME'?"
check "customer settings $ENVF" '[ -f "$ENVF" ]'
if [ -d "$BASE/legacy" ]; then pass "old setup kept in $BASE/legacy"; else warn "$BASE/legacy is gone (fine only once the move is confirmed)"; fi
[ -f "$STACK/BUNDLE.json" ] || { echo; echo "Stopped: no stack checkout to compare against."; exit 1; }
RELEASE=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("version",""))' "$STACK/BUNDLE.json" 2>/dev/null)
LANE=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("lane",""))' "$STACK/BUNDLE.json" 2>/dev/null)
echo "        release ${RELEASE:-?}, lane ${LANE:-?}"

echo "== Komodo agent (Periphery)"
check "agent runs from $KOM" 'grep -q "$KOM/bin/periphery" /etc/systemd/system/periphery.service 2>/dev/null' "ExecStart does not point into $KOM"
check "agent service is active" 'systemctl is-active --quiet periphery'
check "no leftover /etc/komodo or /usr/local/bin/periphery" '[ ! -e /etc/komodo ] && [ ! -e /usr/local/bin/periphery ]' "run: sudo bash stage-legacy-host.sh periphery"
OKEY=$(env_get 'onboarding_key[[:space:]]*' "$KOM/periphery.config.toml" | tr -d ' "')
[ -z "$OKEY" ] && pass "onboarding key cleared from the agent config" || fail "onboarding key is still in $KOM/periphery.config.toml"
CAS=$(grep -E '^connect_as' "$KOM/periphery.config.toml" 2>/dev/null | cut -d= -f2- | tr -d ' "')
[ "$CAS" = "$NAME" ] && pass "agent connects as '$NAME'" || warn "agent connects as '${CAS:-?}', stack is '$NAME' (check the server name in the stack file)"

echo "== Containers"
LEGACY=$(docker ps -a --format '{{.Names}} {{.Label "com.docker.compose.project.working_dir"}}' | awk -v d="$BASE/legacy" 'index($2, d) == 1 {print $1}')
[ -z "$LEGACY" ] && pass "no container runs from the old setup" || fail "still from $BASE/legacy: $(echo $LEGACY)"
OTHER=$(docker ps -a --filter label=com.docker.compose.project=countly --format '{{.Names}} {{.Label "com.docker.compose.project.working_dir"}}' | awk -v d="$STACK" '$2 != d {print $1}')
[ -z "$OTHER" ] && pass "every 'countly' container belongs to the Komodo stack" || fail "not from $STACK: $(echo $OTHER)"
BAD=$(docker ps -a --filter label=com.docker.compose.project=countly --format '{{.Names}}={{.Status}}' | grep -i -E 'unhealthy|restarting|created|Exited \([1-9]' || true)
[ -z "$BAD" ] && pass "$(docker ps -q --filter label=com.docker.compose.project=countly | wc -l) containers running, none unhealthy, restarting or stuck" || fail "$(echo $BAD)"
MOUNTS=$(docker ps -q | xargs -r docker inspect --format '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}}{{"\n"}}{{end}}{{end}}' | grep "^$BASE/legacy" | sort -u || true)
[ -z "$MOUNTS" ] && pass "no running container uses files in $BASE/legacy" || fail "bind mounts into the old setup: $(echo $MOUNTS)"

echo "== Customer settings ($ENVF)"
[ -z "$(env_get COUNTLY_IMAGE "$ENVF")" ] && pass "no COUNTLY_IMAGE line (the stack sets the image)" || warn "COUNTLY_IMAGE is still in $ENVF (step 6)"
PROF=$(env_get COMPOSE_PROFILES "$ENVF")
for p in standard-extras browser; do
  case ",$PROF," in *",$p,"*) pass "COMPOSE_PROFILES has '$p'" ;; *) fail "COMPOSE_PROFILES ($PROF) has no '$p' (step 6)" ;; esac
done
if grep -qE '^BROWSER_ENDPOINT=$' "$ENVF"; then fail "BROWSER_ENDPOINT is set but empty: reports can't render (step 6)"; else pass "BROWSER_ENDPOINT is usable"; fi
UIMODE=$(env_get COUNTLY_UI_MODE "$STACK/.komodo.env")
[ "$UIMODE" = disabled ] && pass "old dashboard only (COUNTLY_UI_MODE=disabled)" || warn "COUNTLY_UI_MODE is '${UIMODE:-unset}' in the stack environment, the template sets 'disabled'"

echo "== Countly"
API=countly-countly-api-1
APPV=$(docker exec "$API" node -e 'console.log(require("/opt/countly/package.json").version)' 2>/dev/null)
WANT="${RELEASE%%-*}"
[ -n "$APPV" ] && [ "$APPV" = "$WANT" ] && pass "app version $APPV matches the stack release" || fail "app version '${APPV:-?}', stack release '${RELEASE:-?}'"
CHV=$(docker exec countly-clickhouse clickhouse-client -q 'select version()' 2>/dev/null)
if [ -n "$CHV" ] && [ "$(printf '%s\n26.8.6\n' "$CHV" | sort -V | head -1)" = 26.8.6 ]; then pass "ClickHouse $CHV (26.8.6 or newer)"; else fail "ClickHouse '${CHV:-?}' is below 26.8.6 or not answering"; fi
SINK=$(curl -fsS -m 10 localhost:8083/connectors/clickhouse-sink/status 2>/dev/null)
[ "$(grep -o '"state":"RUNNING"' <<<"$SINK" | wc -l)" -ge 2 ] && pass "Kafka sink and its task are RUNNING" || fail "Kafka sink is not RUNNING: ${SINK:-no answer on localhost:8083}"
B=$(docker ps --format '{{.Names}}' | grep -c '^countly-countly-browser-' || true)
[ "$B" -ge 2 ] && pass "$B report browser containers running" || fail "report browser containers running: $B, expected 2"
CHROME=$(docker exec "$API" node -e 'require("http").get("http://127.0.0.1:9222/json/version",r=>{let b="";r.on("data",d=>b+=d);r.on("end",()=>{try{console.log(JSON.parse(b).Browser)}catch(e){}})}).on("error",()=>{})' 2>/dev/null)
[ -n "$CHROME" ] && pass "the API reaches the browser ($CHROME)" || fail "the API can't reach the browser on 127.0.0.1:9222"
PING=$(curl -sk -m 10 -o /dev/null -w '%{http_code}' https://localhost/o/ping)
[ "$PING" = 200 ] && pass "/o/ping answers 200" || fail "/o/ping answers ${PING:-nothing}"
REQS=$(docker logs --since 10m countly-nginx 2>&1 | grep -c -E '"(GET|POST) /i[/?]' || true)
[ "$REQS" -gt 0 ] && pass "$REQS SDK requests (/i) in the last 10 minutes" || warn "no SDK requests (/i) in the last 10 minutes (expected on a test server)"

echo "== Docker start guard"
DROPIN=$(grep -l '^Environment=COUNTLY_DEPLOY_DIR=' /etc/systemd/system/docker.service.d/*.conf 2>/dev/null | head -1)
DDIR=$(grep -h '^Environment=COUNTLY_DEPLOY_DIR=' /etc/systemd/system/docker.service.d/*.conf 2>/dev/null | head -1 | cut -d= -f3-)
[ "$DDIR" = "$STACK" ] && pass "guard checks the stack folder ($DROPIN)" || fail "guard points at '${DDIR:-nothing}', expected $STACK"

echo
VM=$(curl -fsS -m 5 -H 'Metadata-Flavor: Google' http://metadata.google.internal/computeMetadata/v1/instance/name 2>/dev/null || hostname)
echo "Snapshots (step 7) are checked from your own computer:"
echo "  gcloud compute snapshots list --project countly-01 --filter=\"sourceDisk~$VM\" --format=\"table(name,creationTimestamp,sourceDisk.basename())\""
echo
echo "Result: $FAILS FAIL, $WARNS WARN"
exit "$FAILS"
