#!/bin/sh
# OpenFarmPlanner - Start-Wrapper fuer den systemd-Dienst (ExecStart).
#
# 1) hosts.env aus der AKTUELLEN IP schreiben (update-hosts.sh)
# 2) als Umgebungsvariablen exportieren (uebersteuert backend/.env, weil
#    Djangos load_dotenv vorhandene Variablen nie ueberschreibt)
# 3) Daphne starten (ASGI, nur 127.0.0.1 - nginx proxyt die Anfragen)
set -eu

APP_DIR=__APP_DIR__
RUN_DIR="${RUN_DIR:-/run/openfarmplanner}"

mkdir -p "$RUN_DIR"
"$APP_DIR/local/update-hosts.sh" >/dev/null

set -a
# shellcheck disable=SC1091
. "$RUN_DIR/hosts.env"
set +a

# Mail-Backend und Helfer liegen in $APP_DIR/local (unabhängig von der Unit).
PYTHONPATH="$APP_DIR/local${PYTHONPATH:+:$PYTHONPATH}"
export PYTHONPATH
cd "$APP_DIR/source/backend"
exec "$APP_DIR/venv/bin/python" -m daphne -b 127.0.0.1 -p __BACKEND_PORT__ --proxy-headers config.asgi:application
