#!/bin/bash
# =============================================================================
#  OpenFarmPlanner – Sicherung IM Container erzeugen.
#
#  Der Host-Installer (install/openfarmplanner.sh --backup) schiebt dieses
#  Skript per pct push in den Container und führt es aus. Ausgabe auf stdout
#  (einzige Zeile): Pfad des Tarballs im Container – der Installer zieht ihn
#  per pct pull auf den Host.
#
#  Inhalt: SQLite-DB (konsistent per .backup – im WAL-Modus reicht die Datei
#  allein nicht), Mail-Ausgang + Medien, backend/.env (SECRET_KEY!) und die
#  Admin-Zugangsdaten. Rücksicherung: siehe README "Backup & Restore".
# =============================================================================
set -Eeuo pipefail

APP_DIR="${APP_DIR:-/opt/openfarmplanner}"
DATA_DIR="${DATA_DIR:-/var/lib/openfarmplanner}"
OUT_DIR="${OUT_DIR:-/tmp}"
STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="$OUT_DIR/openfarmplanner-backup-$STAMP.tar.gz"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

DB="$APP_DIR/source/backend/db.sqlite3"
[ -f "$DB" ] || { echo "[X] Datenbank nicht gefunden: $DB" >&2; exit 1; }
command -v sqlite3 >/dev/null 2>&1 || { echo "[X] sqlite3 fehlt im Container." >&2; exit 1; }

mkdir -p "$TMP/openfarmplanner/data"
sqlite3 "$DB" ".backup '$TMP/openfarmplanner/db.sqlite3'"
cp -a "$DATA_DIR/." "$TMP/openfarmplanner/data/"
cp -a "$APP_DIR/source/backend/.env" "$TMP/openfarmplanner/dotenv"
if [ -f /root/openfarmplanner-admin.txt ]; then
	cp -a /root/openfarmplanner-admin.txt "$TMP/openfarmplanner/"
fi
[ -f "$APP_DIR/UPSTREAM_VERSION" ] && cp -a "$APP_DIR/UPSTREAM_VERSION" "$TMP/openfarmplanner/"
tar -czf "$OUT" -C "$TMP" openfarmplanner
chmod 600 "$OUT"
echo "$OUT"
