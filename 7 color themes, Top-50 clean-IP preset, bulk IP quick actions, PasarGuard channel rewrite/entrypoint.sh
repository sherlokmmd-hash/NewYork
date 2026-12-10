#!/usr/bin/env bash
set -uo pipefail
ulimit -n 65535 2>/dev/null || ulimit -n 16384 2>/dev/null || true   # many users at once
DATA=/var/lib/pasarguard
RUN=/run/jinx
MODE="$(echo "${JINX_MODE:-panel}" | tr 'A-Z' 'a-z')"
if [ "$MODE" != "node" ]; then
  OWNER_PASSWORD_VALUE="${OWNER_PASSWORD:-}"
  if [ "${#OWNER_PASSWORD_VALUE}" -lt 20 ]; then
    echo "[sukot] ERROR: set a unique OWNER_PASSWORD (20+ characters) in Railway Variables before starting." >&2
    exit 1
  fi
  unset OWNER_PASSWORD_VALUE
  DEMO_RESELLER_MODE="$(echo "${DEMO_RESELLER:-off}" | tr 'A-Z' 'a-z')"
  case "$DEMO_RESELLER_MODE" in
    on|true|1|yes)
      RESELLER_PASSWORD_VALUE="${RESELLER_PASSWORD:-}"
      if [ "${#RESELLER_PASSWORD_VALUE}" -lt 20 ]; then
        echo "[sukot] ERROR: DEMO_RESELLER needs a unique RESELLER_PASSWORD (20+ characters)." >&2
        exit 1
      fi
      unset RESELLER_PASSWORD_VALUE
      ;;
  esac
fi
mkdir -p "$DATA/node-certs" /var/lib/pg-node "$RUN"
rm -f "$RUN"/*.pid "$RUN/fatal"
: > "$RUN/host.log"; chmod 666 "$RUN/host.log"
# Railway may inject its own PORT and health-checks that port: nginx answers on it too, the domain stays on 8080
RPORT="${PORT:-8080}"; case "$RPORT" in ''|*[!0-9]*) RPORT=8080;; esac
# never take a port the parts inside use (panel 8000, fast ping 8099, owner service 8100/8101, core 62050, configs 10001-10099)
if [ "$RPORT" -eq 8000 ] || [ "$RPORT" -eq 8099 ] || [ "$RPORT" -eq 8100 ] || [ "$RPORT" -eq 8101 ] || [ "$RPORT" -eq 62050 ] \
   || { [ "$RPORT" -ge 10001 ] && [ "$RPORT" -le 10099 ]; } || [ "$RPORT" -lt 1 ] || [ "$RPORT" -gt 65535 ]; then RPORT=8080; fi
export PORT=8080   # nginx always listens on 8080, and also on the platform $PORT (Render/Koyeb/Northflank/Fly) via EXTRA below
export JINX_RPORT="$RPORT"
export JINX_DATA="$DATA" JINX_RUN="$RUN" JINX_MODE="$MODE"
echo "[sukot] mode: $MODE | region: ${RAILWAY_REPLICA_REGION:-${FLY_REGION:-${RENDER_REGION:-unknown}}} | domain: ${PUBLIC_DOMAIN:-${RAILWAY_PUBLIC_DOMAIN:-${RENDER_EXTERNAL_HOSTNAME:-${KOYEB_PUBLIC_DOMAIN:-not set yet}}}}"

# Owner credentials are provided only through Railway Variables; no public default is used.
unset SUDO_USERNAME SUDO_PASSWORD

if [ "$MODE" = "node" ]; then
  # ---- location mode: only core + nginx, files come from JINX_CODE ----
  python /code/jinxnode.py setup 2>&1 || exit 1
  NODE_LISTEN=0.0.0.0          # the panel reaches this core through Railway's TCP proxy (port 62050)
else
  # ---- node secrets: generated once, kept on the volume ----
  [ -f "$DATA/node_api_key" ] || python -c "import uuid;print(uuid.uuid4())" > "$DATA/node_api_key"
  # cert also valid for Railway TCP proxy hosts, so other regions can join as locations
  if [ ! -f "$DATA/node-certs/cert.pem" ] || [ ! -f "$DATA/node-certs/.san2" ]; then
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
      -keyout "$DATA/node-certs/key.pem" -out "$DATA/node-certs/cert.pem" -subj "/CN=jinx-node" \
      -addext "subjectAltName=IP:127.0.0.1,DNS:localhost,DNS:*.proxy.rlwy.net,DNS:*.up.railway.app" >/dev/null 2>&1 \
      && touch "$DATA/node-certs/.san2"
  fi
  NODE_LISTEN=127.0.0.1
  EXTRA=""; [ "$RPORT" != "$PORT" ] && EXTRA="listen ${RPORT}; listen [::]:${RPORT} ipv6only=on;"
  sed -e "s/__PORT__/${PORT}/g" -e "s/#__EXTRA_LISTEN__/${EXTRA}/" /etc/nginx/nginx.conf.template > /etc/nginx/nginx.conf
fi

# ---- unique config paths for this install (kept on the volume / taken from the code) ----
python /code/genpaths.py 2>&1 || exit 1
# IPv6 listeners (Railway private network / metal edge); dropped if this container has no IPv6
[ -s /proc/net/if_inet6 ] || sed -i 's/listen \[::\]:[0-9]* [^;]*;//g' /etc/nginx/nginx.conf
nginx -t 2>&1 || { sed -i 's/listen \[::\]:[0-9]* [^;]*;//g' /etc/nginx/nginx.conf; nginx -t 2>&1 || exit 1; }

# ---- supervisor: keeps ONE part alive; guard.py restarts a broken part by stopping it ----
supervise() {   # supervise <name> <command...>
  local name="$1"; shift
  while [ ! -f "$RUN/fatal" ]; do
    "$@" &
    echo $! > "$RUN/$name.pid"
    wait $!
    echo "[sukot] $name stopped, starting again in 3s"
    sleep 3
  done
}

run_node()  { cd /opt/pg-node && SERVICE_PORT=62050 NODE_HOST=$NODE_LISTEN SERVICE_PROTOCOL=grpc \
                API_KEY="$(cat $DATA/node_api_key)" \
                SSL_CERT_FILE="$DATA/node-certs/cert.pem" SSL_KEY_FILE="$DATA/node-certs/key.pem" \
                exec ./main 2>&1; }
run_panel() { cd /code && exec python main.py 2>&1; }
run_nginx() { exec nginx -g 'daemon off;' 2>&1; }
run_boot()  { cd /code && exec python bootstrap.py 2>&1; }
run_join()  { cd /code && exec python jinxnode.py join 2>&1; }
run_guard() { cd /code && exec python guard.py 2>&1; }

# nginx first: Railway's health check and the "getting ready" page on the domain answer within seconds
supervise nginx run_nginx &
if [ "$MODE" != "node" ]; then
  ( cd /code && python -m alembic upgrade head 2>&1 ) || echo "[sukot] migration warning, panel will retry"
fi
supervise node  run_node  &
if [ "$MODE" = "node" ]; then
  supervise join run_join &   # checks in with the panel every minute
else
  supervise panel run_panel &
  supervise boot  run_boot  &   # auto setup + owner key + locations
fi
supervise guard run_guard &   # guard bots + /jx-status

# ---- last line of defence: full service restart only if guard asks for it,
#      or the whole service does not answer for ~3 minutes ----
sleep 120; fails=0
while true; do
  if [ -f "$RUN/fatal" ]; then echo "[sukot] guard asked for a full restart ($(cat $RUN/fatal))"; break; fi
  if /usr/local/bin/jinx-healthcheck; then fails=0; else fails=$((fails+1)); fi
  if [ "$fails" -ge 6 ]; then echo "[sukot] watchdog: service not answering, restarting"; break; fi
  sleep 30
done
touch "$RUN/fatal"
for f in "$RUN"/*.pid; do kill "$(cat "$f")" 2>/dev/null; done
exit 1
