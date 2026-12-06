#!/bin/sh
# OpenFarmPlanner - IP-abhaengige Django-Einstellungen zur Laufzeit bestimmen.
#
# Wird vor jedem Start des Dienstes (start-daphne.sh) und vom Installer
# (--update) aufgerufen und schreibt $RUN_DIR/hosts.env mit
#   ALLOWED_HOSTS, CSRF_TRUSTED_ORIGINS, CORS_ALLOWED_ORIGINS,
#   PUBLIC_FRONTEND_URL, FRONTEND_URL
# So uebersteht der Dienst eine IP-Aenderung (DHCP) ohne Nacharbeit.
# Ausgabe auf stdout: die primaere URL (http://<IP>:<PORT>).
#
# Eigene DNS-Namen zusaetzlich erlauben (optional, als root editierbar):
#   /etc/openfarmplanner/extra-hosts.env  mit z. B.
#     EXTRA_ALLOWED_HOSTS="farm.lan,feld.hof"
#     EXTRA_ORIGINS="http://farm.lan:__PORT__"
set -eu

PORT=__PORT__
RUN_DIR="${RUN_DIR:-/run/openfarmplanner}"
EXTRA_FILE="${EXTRA_FILE:-/etc/openfarmplanner/extra-hosts.env}"
OUT="$RUN_DIR/hosts.env"

CT_NAME="$(hostname)"
IPv4="$(hostname -I 2>/dev/null | tr ' \t' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n 1 || true)"
[ -n "$IPv4" ] || IPv4="127.0.0.1"

EXTRA_ALLOWED_HOSTS=""
EXTRA_ORIGINS=""
if [ -r "$EXTRA_FILE" ]; then
	# shellcheck disable=SC1090
	. "$EXTRA_FILE"
fi

ALLOWED="$CT_NAME,$CT_NAME.local,$CT_NAME.lan,localhost,127.0.0.1,$IPv4"
ORIGINS="http://$IPv4:$PORT,http://127.0.0.1:$PORT,http://$CT_NAME:$PORT,http://$CT_NAME.local:$PORT,http://$CT_NAME.lan:$PORT,http://localhost:$PORT"
for host in $(printf '%s' "$EXTRA_ALLOWED_HOSTS" | tr ',' ' '); do
	ALLOWED="$ALLOWED,$host"
done
for origin in $(printf '%s' "$EXTRA_ORIGINS" | tr ',' ' '); do
	ORIGINS="$ORIGINS,$origin"
done

# Leerstuecke raus, Dubletten raus, kommagetrennt zurueck.
dedupe() {
	tr ', ' '\n' | awk 'NF && !seen[$0]++' | paste -sd, -
}
ALLOWED="$(printf '%s' "$ALLOWED" | dedupe)"
ORIGINS="$(printf '%s' "$ORIGINS" | dedupe)"

if [ "$IPv4" = "127.0.0.1" ]; then
	PRIMARY="http://$CT_NAME:$PORT"
else
	PRIMARY="http://$IPv4:$PORT"
fi

umask 022
mkdir -p "$RUN_DIR"
{
	printf 'ALLOWED_HOSTS=%s\n' "$ALLOWED"
	printf 'CSRF_TRUSTED_ORIGINS=%s\n' "$ORIGINS"
	printf 'CORS_ALLOWED_ORIGINS=%s\n' "$ORIGINS"
	printf 'PUBLIC_FRONTEND_URL=%s\n' "$PRIMARY"
	printf 'FRONTEND_URL=%s\n' "$PRIMARY"
} > "$OUT.tmp"
mv "$OUT.tmp" "$OUT"
echo "$PRIMARY"
