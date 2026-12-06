#!/bin/bash
# =============================================================================
#  OpenFarmPlanner-Proxmox – lokale Testumgebung aufbauen (ohne Container)
#
#  Baut alles, was tools/local-e2e.sh braucht:
#    $DEST/src      OpenFarmPlanner-Quellcheckout (gepinnt) + gebautes frontend/dist
#    $DEST/venv     Python-vEnv mit deploy/requirements.txt
#    $DEST/nginx-root  nginx-Binary + mime.types (per apt-get download, kein root)
#
#  Nutzung:
#    tools/prepare-test-env.sh [ZIEL] [UPSTREAM-REF]
#    DEST=/tmp/ofp-test tools/prepare-test-env.sh
#    → danach: siehe tools/local-e2e.sh
# =============================================================================
set -Eeuo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="${1:-${DEST:-/tmp/ofp-test}}"
REF="${2:-${APP_REF:-v1.340.2}}"
UPSTREAM="${UPSTREAM_REPO:-https://github.com/OpenFarmPlanner/planner.git}"
NGINX_PKG_DIR="$DEST/nginx-pkg"

step() { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

step "Voraussetzungen"
for cmd in git curl npm node python3 openssl; do
	have "$cmd" || { echo "[X] fehlt: $cmd" >&2; exit 1; }
done
echo "node $(node -v), npm $(npm -v), $(python3 -V 2>&1)"

step "Quellcheckout $REF → $DEST/src"
rm -rf "$DEST/src"
git clone --quiet --depth 1 --branch "$REF" "$UPSTREAM" "$DEST/src" 2>/dev/null ||
	git clone --quiet --depth 1 "$UPSTREAM" "$DEST/src"
git -C "$DEST/src" fetch -q --depth 1 origin "$REF" 2>/dev/null || true
git -C "$DEST/src" checkout -q --force --detach FETCH_HEAD 2>/dev/null || true
echo "HEAD: $(git -C "$DEST/src" rev-parse HEAD)"

step "Python-vEnv + Backend-Abhängigkeiten (Hash-geprüft)"
rm -rf "$DEST/venv"
# uv liefert einen eigenen Interpreter (3.13) und braucht kein ensurepip –
# das System-python3 vieler Desktops hat python3-venv nicht installiert.
# Je nach Aufrufart zeigt BASH_SOURCE auf das Verzeichnis oder die Datei selbst.
REPO_ROOT="$HERE"
[ -f "$REPO_ROOT/deploy/requirements.txt" ] || REPO_ROOT="$(cd "$HERE/.." && pwd)"
REQ="$REPO_ROOT/deploy/requirements.txt"
[ -f "$REQ" ] || { echo "[X] requirements.txt fehlt: $REQ" >&2; exit 1; }
if have uv; then
	# uv venv legt kein pip an → Pakete über uv pip in das Venv installieren.
	uv venv --python 3.13 "$DEST/venv" >/dev/null
	uv pip install --python "$DEST/venv/bin/python" -q -r "$REQ"
else
	python3 -m venv "$DEST/venv"
	"$DEST/venv/bin/pip" install -q --upgrade pip
	"$DEST/venv/bin/pip" install -q --no-cache-dir --disable-pip-version-check -r "$REQ"
fi
"$DEST/venv/bin/python" -c 'import django, rest_framework, channels, daphne; print("django", django.get_version(), "| DRF", rest_framework.VERSION)'

step "Frontend-Abhängigkeiten + Build"
cd "$DEST/src/frontend"
npm ci --no-audit --no-fund --loglevel=error
VITE_SEO_INDEXABLE=false npx vite build >/dev/null
[ -f dist/index.html ] || { echo "[X] dist/index.html fehlt" >&2; exit 1; }
[ -f dist/app-shell.html ] || cp dist/index.html dist/app-shell.html
echo "dist: $(du -sh dist | cut -f1)"

step "nginx-Binary (apt-get download, kein root)"
rm -rf "$DEST/nginx-root" "$NGINX_PKG_DIR"
mkdir -p "$NGINX_PKG_DIR"
(
	cd "$NGINX_PKG_DIR"
	apt-get download nginx-core nginx-common >/dev/null 2>&1 ||
		apt-get download nginx nginx-common >/dev/null 2>&1
)
for deb in "$NGINX_PKG_DIR"/*.deb; do dpkg -x "$deb" "$DEST/nginx-root"; done
NGINX_BIN="$(find "$DEST/nginx-root" -type f -name nginx -perm /u+x | head -n1)"
MIMES="$(find "$DEST/nginx-root" -name mime.types | head -n1)"
[ -n "$NGINX_BIN" ] && [ -n "$MIMES" ] || { echo "[X] nginx/mime.types nicht gefunden" >&2; exit 1; }
echo "nginx: $("$NGINX_BIN" -v 2>&1)"

cat <<EOF

== Bereit ==
  OFP_SRC=$DEST/src
  OFP_VENV=$DEST/venv
  NGINX_BIN=$NGINX_BIN
  MIMES=$MIMES

  Nächster Schritt:
    OFP_SRC=$DEST/src OFP_VENV=$DEST/venv NGINX_BIN=$NGINX_BIN MIMES=$MIMES \\
      bash $REPO_ROOT/tools/local-e2e.sh
EOF