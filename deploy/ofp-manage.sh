#!/bin/sh
# OpenFarmPlanner - manage.py mit Projekt-Umgebung ausfuehren.
#
#   pct exec <CT-ID> -- /opt/openfarmplanner/bin/ofp-manage shell
#   pct exec <CT-ID> -- /opt/openfarmplanner/bin/ofp-manage changepassword admin
#
# Laeuft der Aufruf als root, wechselt das Skript zum Dienst-Benutzer -
# sonst entstuenden root-eigene Datenbank-/Cache-Dateien im Quellbaum.
set -eu

APP_DIR=__APP_DIR__
APP_USER=__APP_USER__

cd "$APP_DIR/source/backend"
if [ "$(id -u)" = "0" ]; then
	exec runuser -u "$APP_USER" -- env PYTHONPATH="$APP_DIR/local" HOME="$APP_DIR" \
		"$APP_DIR/venv/bin/python" manage.py "$@"
fi
exec env PYTHONPATH="$APP_DIR/local" "$APP_DIR/venv/bin/python" manage.py "$@"
