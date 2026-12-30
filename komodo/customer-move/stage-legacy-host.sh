#!/bin/bash
# Stage a legacy dockerized Countly host (tree in /opt/countly) for prod Komodo in the single
# /opt/countly layout. Run on the host, as root, after kernel-lts.sh.
#
#   /opt/countly/          customer files = COUNTLY_CUSTOMER_DIR (.env, ssl/, vhosts/, clickhouse/)
#   /opt/countly/komodo/   Periphery root: config, bin/periphery, keys/, stacks/<name>/compose
#   /opt/countly/legacy/   the legacy tree; rollback source until the first Deploy changes data
#   /mongodb-data /clickhouse-data /kafka-data   unchanged
#
# Subcommands, in this order:
#
#   sudo bash stage-legacy-host.sh legacy <TIER>
#       Moves /opt/countly/* into /opt/countly/legacy/, points the docker.service guard drop-in
#       at it, then RECREATES the legacy stack from there with `make up TIER=<TIER>` (about one
#       to two minutes of downtime). Without the recreate the running containers keep bind
#       mounts to paths that no longer exist, and the next restart or reboot breaks nginx and
#       alloy. <TIER> is the tier the legacy stack runs; the Makefile passes tiers/<TIER>.env,
#       which carries the memory limits and Node heaps (a bare `docker compose` does not, and
#       every container falls back to compose defaults: the jobserver OOM-loops at 1.5 GiB).
#       The legacy Makefile sets no project name, so Compose would name the project after the
#       folder ("legacy") and clash with the running "countly" containers: the script keeps the
#       running project name. Any later `make` in $LEG needs the same, e.g.
#         cd /opt/countly/legacy && sudo COMPOSE_PROJECT_NAME=countly make down TIER=<TIER> OBS=1
#       It also sets the MongoDB replica set member to mongodb:27017 when it is anything else
#       (some hosts carry an old container ID there, which the Komodo stack cannot resolve).
#
#   (install Periphery: setup-periphery.py --root-directory=/opt/countly/komodo, WITHOUT
#    --onboarding-key; see README.md)
#
#   sudo bash stage-legacy-host.sh periphery
#       Asks for the privileged onboarding key (paste it, nothing is shown) and writes it into
#       the config itself: a key on a sudo command line or in a sed lands in the sudo log in
#       plain text. Then moves the binary and config the installer put in /usr/local/bin and
#       /etc/komodo into /opt/countly/komodo; the systemd unit stays a regular file in
#       /etc/systemd/system and its ExecStart points there. Clears the key once connected.
#
# Then: Komodo sync + Pull, and from /opt/countly/komodo/stacks/<name>/compose:
#   COUNTLY_CUSTOMER_DIR=/opt/countly bash scripts/migrate-legacy.sh /opt/countly/legacy --tier <T>
set -euo pipefail
NEW=/opt/countly
LEG=$NEW/legacy
KOM=$NEW/komodo
UNIT=/etc/systemd/system/periphery.service
TS=$(date -u +%Y%m%dT%H%M%SZ)

case "${1:-}" in
legacy)
  TIER="${2:?usage: stage-legacy-host.sh legacy <TIER> (the tier the legacy stack runs, e.g. T4-16)}"
  [ -f "$NEW/docker-compose.yml" ] && [ -f "$NEW/.env" ] && [ -f "$NEW/Makefile" ] || { echo "STOP: $NEW is not a legacy tree"; exit 1; }
  [ -f "$NEW/tiers/$TIER.env" ] || { echo "STOP: $NEW/tiers/$TIER.env does not exist"; exit 1; }
  [ ! -e "$LEG" ] || { echo "STOP: $LEG exists"; exit 1; }
  echo "  legacy .active-tier: $(cat "$NEW/.active-tier" 2>/dev/null || echo none); recreating with $TIER"
  # Two guard forms exist: the plain `ExecStartPre=/opt/countly/scripts/check-data-mounts.sh` and the
  # newer provision-docker-host.sh boot-guard `ExecStartPre=/bin/sh -c 'if [ -x "/opt/countly/scripts/..."'`
  # (hosts upgraded to the flat 27 layout, e.g. kp, wire, roche-switzerland).
  DROPIN=$(grep -l '^ExecStartPre=.*/opt/countly/scripts/check-data-mounts\.sh' /etc/systemd/system/docker.service.d/*.conf 2>/dev/null | head -1 || true)
  [ -n "$DROPIN" ] && [ ! -L "$DROPIN" ] || { echo "STOP: no docker.service drop-in with the legacy ExecStartPre"; exit 1; }
  OBS=""
  ! docker inspect countly-alloy >/dev/null 2>&1 || OBS=1
  PROJECT=$(docker inspect countly-mongodb --format '{{index .Config.Labels "com.docker.compose.project"}}' 2>/dev/null || true)
  [ -n "$PROJECT" ] || { echo "STOP: no running countly-mongodb to read the compose project name from"; exit 1; }
  echo "  compose project: $PROJECT"
  cp -a "$DROPIN" "/root/$(basename "$DROPIN").bak-$TS"

  echo "== $NEW -> $LEG"
  mkdir "$LEG"
  find "$NEW" -mindepth 1 -maxdepth 1 ! -name legacy ! -name komodo -exec mv -t "$LEG" {} +

  echo "== docker start guard -> $LEG (backup /root/$(basename "$DROPIN").bak-$TS)"
  sed -i -e "s#^Environment=COUNTLY_DEPLOY_DIR=/opt/countly\$#Environment=COUNTLY_DEPLOY_DIR=$LEG#" \
         -e "/^ExecStartPre=/s#/opt/countly/scripts/check-data-mounts\.sh#$LEG/scripts/check-data-mounts.sh#g" "$DROPIN"
  grep -E 'COUNTLY_DEPLOY_DIR|ExecStartPre' "$DROPIN"
  systemctl daemon-reload
  COUNTLY_DEPLOY_DIR=$LEG "$LEG/scripts/check-data-mounts.sh" | tail -4 || { echo "STOP: guard dry run failed; fix before any Docker restart"; exit 1; }

  echo "== recreate the legacy stack from $LEG (COMPOSE_PROJECT_NAME=$PROJECT make up TIER=$TIER${OBS:+ OBS=1})"
  ( cd "$LEG" && COMPOSE_PROJECT_NAME="$PROJECT" make up TIER="$TIER" ${OBS:+OBS=1} )
  echo "== bind mounts under /opt (all must be under $LEG)"
  docker ps -q | xargs docker inspect --format '{{range .Mounts}}{{if eq .Type "bind"}}{{.Source}}{{"\n"}}{{end}}{{end}}' \
    | grep '^/opt' | sed -E 's#^(/opt/countly/[^/]+).*#\1#' | sort | uniq -c
  docker compose ls
  curl -sk -o /dev/null -w "ping %{http_code}\n" --max-time 10 https://localhost/o/ping

  echo "== MongoDB replica set member (the Komodo stack expects mongodb:27017)"
  for _ in $(seq 1 30); do docker exec countly-mongodb mongosh --quiet --eval 'db.hello().isWritablePrimary' 2>/dev/null | grep -q true && break; sleep 2; done
  RSHOST=$(docker exec countly-mongodb mongosh --quiet --eval 'rs.conf().members.map(m => m.host).join(",")' 2>/dev/null || true)
  case "$RSHOST" in
    mongodb:27017) echo "  $RSHOST" ;;
    "") echo "STOP: could not read rs.conf(); fix before the Komodo Deploy"; exit 1 ;;
    *,*) echo "STOP: more than one member ($RSHOST); not a single-node host"; exit 1 ;;
    *) echo "  $RSHOST -> mongodb:27017"
       docker exec countly-mongodb mongosh --quiet --eval 'const c = rs.conf(); c.members[0].host = "mongodb:27017"; rs.reconfig(c).ok' ;;
  esac
  echo "Later make commands in $LEG need COMPOSE_PROJECT_NAME=$PROJECT in front of them."
  ;;
periphery)
  [ -x /usr/local/bin/periphery ] && [ -f /etc/komodo/periphery.config.toml ] || { echo "STOP: no fresh Periphery install"; exit 1; }
  grep -q "^root_directory = \"$KOM\"" /etc/komodo/periphery.config.toml || { echo "STOP: root_directory is not $KOM"; exit 1; }
  grep -q '/usr/local/bin/periphery --config-path /etc/komodo/periphery.config.toml' "$UNIT" || { echo "STOP: unexpected ExecStart"; exit 1; }
  [ ! -L "$UNIT" ] || { echo "STOP: $UNIT is a link"; exit 1; }
  [ ! -e "$KOM/periphery.config.toml" ] || { echo "STOP: $KOM/periphery.config.toml exists"; exit 1; }
  v=$(grep -E '^onboarding_key' /etc/komodo/periphery.config.toml | cut -d= -f2- | tr -d ' "')
  if [ -z "$v" ]; then
    # Read the key here and write it with shell builtins only, so it never appears in a
    # command line (sudo log, ps) or in shell history.
    [ -t 0 ] || { echo "STOP: no onboarding key in the config and no terminal to ask for one"; exit 1; }
    read -rsp "Paste the privileged onboarding key (nothing is shown), then Enter: " K; echo
    K=${K//[[:space:]\"]/}
    [ -n "$K" ] || { echo "STOP: empty key"; exit 1; }
    CFG=/etc/komodo/periphery.config.toml
    TMP=$(mktemp /etc/komodo/.cfg.XXXXXX)
    found=""
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        onboarding_key*|"#"*onboarding_key*) [ -n "$found" ] || printf 'onboarding_key = "%s"\n' "$K"; found=1 ;;
        *) printf '%s\n' "$line" ;;
      esac
    done < "$CFG" > "$TMP"
    [ -n "$found" ] || printf 'onboarding_key = "%s"\n' "$K" >> "$TMP"
    unset K
    chmod 600 "$TMP"; mv "$TMP" "$CFG"
    echo "  key written to $CFG"
  fi
  systemctl disable --now periphery
  mkdir -p "$KOM/bin"
  mv /etc/komodo/periphery.config.toml "$KOM/periphery.config.toml"
  chmod 600 "$KOM/periphery.config.toml"
  find /etc/komodo -mindepth 1 -maxdepth 1 -exec mv -n -t "$KOM" {} +
  rmdir /etc/komodo
  mv /usr/local/bin/periphery "$KOM/bin/periphery"
  sed -i "s#/usr/local/bin/periphery --config-path /etc/komodo/periphery.config.toml#$KOM/bin/periphery --config-path $KOM/periphery.config.toml#" "$UNIT"
  grep ExecStart "$UNIT"
  systemctl daemon-reload
  systemctl enable --now periphery
  for i in $(seq 1 20); do
    journalctl -u periphery --since '-1 min' --no-pager | grep -qE 'onboarding flow .* successful|Logged in|Connected' && break
    journalctl -u periphery --since '-1 min' --no-pager | grep -q 'Onboarding failed' && { echo "STOP: onboarding failed:"; journalctl -u periphery -n 3 --no-pager | cut -c1-250; exit 1; }
    sleep 2
  done
  # The key is only needed for the first connection: clear it.
  sed -i -E 's|^onboarding_key[[:space:]]*=.*|onboarding_key = ""|' "$KOM/periphery.config.toml"
  systemctl restart periphery
  sleep 5; systemctl is-active periphery
  ls -A "$KOM"
  echo "Now disable the onboarding key in Komodo if it was for this host only."
  ;;
*) echo "usage: stage-legacy-host.sh legacy <TIER> | periphery"; exit 2 ;;
esac
