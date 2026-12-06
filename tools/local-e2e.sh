#!/bin/bash
# =============================================================================
#  OpenFarmPlanner-Proxmox – lokaler End-to-End-Test OHNE Container
#
#  Prüft genau die Dateien aus deploy/ (nginx-Server-Block, Start-Wrapper,
#  Mail-Backend, Host-Ermittlung) gegen das echte, gebaute OpenFarmPlanner:
#     nginx (Binary) → Daphne → SQLite, Registrierung → Aktivierungs-Mail →
#     Aktivierung → Login, SPA-Login im Headless-Browser (Playwright).
#
#  Voraussetzungen (Entwicklungsrechner, kein root nötig):
#    - OFP_SRC      Quellcheckout von OpenFarmPlanner mit gebautem frontend/dist
#    - OFP_VENV     Python-vEnv mit deploy/requirements.txt (Python 3.12+)
#    - NGINX_BIN    nginx-Binary (z. B. per `apt-get download nginx-core` + dpkg -x)
#    - MIMES       .mime.types des gleichen Pakets
#    - Python 3 mit playwright + Chromium (für den Browser-Login; optional)
#
#  Nutzung:
#    OFP_SRC=/pfad/src OFP_VENV=/pfad/venv NGINX_BIN=/pfad/nginx \
#    MIMES=/pfad/nginx/mime.types tools/local-e2e.sh
# =============================================================================
set -Eeuo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEPLOY="$HERE/deploy"
OFP_SRC="${OFP_SRC:?OFP_SRC (Quellcheckout) fehlt}"
OFP_VENV="${OFP_VENV:?OFP_VENV (venv) fehlt}"
NGINX_BIN="${NGINX_BIN:?NGINX_BIN (nginx-Binary) fehlt}"
MIMES="${MIMES:?MIMES (mime.types) fehlt}"
WEB_PORT="${WEB_PORT:-8781}"
BACKEND_PORT="${BACKEND_PORT:-8000}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@example.org}"
WORK="${WORK:-$(mktemp -d /tmp/ofp-e2e.XXXXXX)}"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
check() { if eval "$2" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }
cleanup() {
	[ "${KEEP:-0}" = "1" ] || {
		[ -n "${NGINX_PID:-}" ] && kill "$NGINX_PID" 2>/dev/null || true
		[ -n "${DAPHNE_PID:-}" ] && kill "$DAPHNE_PID" 2>/dev/null || true
		rm -rf "$WORK"
	}
}
trap cleanup EXIT

APP_DIR="$WORK/opt/openfarmplanner"
DATA_DIR="$WORK/data"
LOCAL="$APP_DIR/local"
RUN_DIR="$WORK/run"
LOGS="$WORK/logs"
BE="$OFP_SRC/backend"
PY="$OFP_VENV/bin/python"
ORIGIN="http://127.0.0.1:$WEB_PORT"

# Dieselbe Ersetzung wie render() in deploy/inner.sh.
render() {
	sed -e "s|__PORT__|$WEB_PORT|g" -e "s|__BACKEND_PORT__|$BACKEND_PORT|g" \
		-e "s|__APP_DIR__|$APP_DIR|g" -e "s|__DATA_DIR__|$DATA_DIR|g" \
		-e "s|__NGINX_LOG_DIR__|$LOGS|g" -e "s|__APP_USER__|ofp-test|g" "$1" >"$2"
}

printf '\n== OpenFarmPlanner lokaler E2E-Test (Arbeitsverzeichnis %s) ==\n' "$WORK"
rm -rf "$APP_DIR" "$DATA_DIR" "$RUN_DIR" "$LOGS" "$WORK/tmp"
mkdir -p "$APP_DIR" "$LOCAL" "$DATA_DIR/mail" "$DATA_DIR/media" "$RUN_DIR" "$LOGS" "$WORK/tmp"
ln -sfn "$OFP_SRC" "$APP_DIR/source"
ln -sfn "$OFP_VENV" "$APP_DIR/venv"
# App-Shell wie inner.sh (ohne Chrome-Prerender)
[ -f "$OFP_SRC/frontend/dist/index.html" ] || { echo "frontend/dist fehlt – erst npm ci && npx vite build"; exit 1; }
[ -f "$OFP_SRC/frontend/dist/app-shell.html" ] || cp "$OFP_SRC/frontend/dist/index.html" "$OFP_SRC/frontend/dist/app-shell.html"
install -m 0644 "$DEPLOY/mailfile.py" "$DEPLOY/show-mail.py" "$LOCAL/"
render "$DEPLOY/update-hosts.sh" "$LOCAL/update-hosts.sh"
render "$DEPLOY/start-daphne.sh" "$LOCAL/start-daphne.sh"
chmod 0755 "$LOCAL/update-hosts.sh" "$LOCAL/start-daphne.sh"
render "$DEPLOY/nginx-openfarmplanner.conf" "$WORK/site.conf"
# Test lauscht nur auf Loopback.
sed -i 's|^\tlisten [0-9]*;|\tlisten 127.0.0.1:'"$WEB_PORT"';|' "$WORK/site.conf"
grep -q "listen 127.0.0.1:$WEB_PORT;" "$WORK/site.conf" || { echo "Port-Platzhalter nicht ersetzt"; exit 1; }

cat >"$WORK/nginx.conf" <<EOF
worker_processes 1;
pid $WORK/nginx.pid;
error_log $WORK/nginx-error.log warn;
events { worker_connections 256; }
http {
	include $MIMES;
	default_type application/octet-stream;
	access_log off;
	client_body_temp_path $WORK/tmp/client_body;
	proxy_temp_path $WORK/tmp/proxy;
	fastcgi_temp_path $WORK/tmp/fastcgi;
	uwsgi_temp_path $WORK/tmp/uwsgi;
	scgi_temp_path $WORK/tmp/scgi;
	include $WORK/site.conf;
}
EOF

# --- nginx-Konfiguration prüfen (Syntax) ------------------------------------
"$NGINX_BIN" -t -c "$WORK/nginx.conf" -p "$WORK" >/dev/null 2>&1 &&
	ok "nginx -t: Server-Block aus deploy/ ist gültig" || { bad "nginx -t schlägt fehl"; "$NGINX_BIN" -t -c "$WORK/nginx.conf" -p "$WORK"; exit 1; }

# --- Django: .env wie inner.sh, migrieren, Admin ----------------------------
# Immer frisch starten: Test-DB und Test-.env entfernen.
ENV_FILE="$BE/.env"
rm -f "$ENV_FILE" "$BE/db.sqlite3" "$BE/db.sqlite3-wal" "$BE/db.sqlite3-shm"
ADMIN_PW="OFP-$(openssl rand -hex 8)"
ensure_env_key() { grep -q "^$1=" "$ENV_FILE" 2>/dev/null || printf '%s=%s\n' "$1" "$2" >>"$ENV_FILE"; }
SECRET="$(openssl rand -hex 32)"
ensure_env_key DEBUG False
ensure_env_key DJANGO_ENV production
ensure_env_key SECRET_KEY "$SECRET"
ensure_env_key URL_PREFIX ""
ensure_env_key SESSION_COOKIE_SECURE False
ensure_env_key CSRF_COOKIE_SECURE False
ensure_env_key SECURE_SSL_REDIRECT False
ensure_env_key SECURE_HSTS_SECONDS 0
ensure_env_key EMAIL_BACKEND mailfile.EmailBackend
ensure_env_key EMAIL_FILE_PATH "$DATA_DIR/mail"
ensure_env_key MEDIA_ROOT "$DATA_DIR/media"
ensure_env_key ADMIN_NOTIFICATION_EMAIL ""
ensure_env_key GUEST_DEMO_THROTTLE_RATE 100/hour
chmod 600 "$ENV_FILE"

# Wie load_hosts_env() in inner.sh: IP-abhängige Werte gelten auch für manage.py.
RUN_DIR="$RUN_DIR" "$LOCAL/update-hosts.sh" >/dev/null
set -a
# shellcheck disable=SC1091
. "$RUN_DIR/hosts.env"
set +a
export PYTHONPATH="$LOCAL"
cd "$BE"
"$PY" manage.py migrate --noinput >/dev/null
"$PY" manage.py collectstatic --noinput >/dev/null
if ! "$PY" manage.py shell -c 'import sys
from django.contrib.auth import get_user_model
sys.exit(0 if get_user_model().objects.filter(is_superuser=True).exists() else 1)'; then
	DJANGO_SUPERUSER_PASSWORD="$ADMIN_PW" "$PY" manage.py createsuperuser --noinput --username admin --email "$ADMIN_EMAIL" >/dev/null 2>&1
fi
unset PYTHONPATH
ok "Django vorbereitet (migrate, collectstatic, Admin $ADMIN_EMAIL)"

# --- Daphne über den echten Start-Wrapper, dann nginx -----------------------
env -u PYTHONPATH RUN_DIR="$RUN_DIR" "$LOCAL/start-daphne.sh" >"$WORK/daphne.log" 2>&1 &
DAPHNE_PID=$!
"$NGINX_BIN" -c "$WORK/nginx.conf" -p "$WORK" -g 'daemon off;' >"$WORK/nginx.out" 2>&1 &
NGINX_PID=$!
for i in $(seq 1 40); do
	[ "$(curl -s -o /dev/null -w '%{http_code}' "$ORIGIN/api/health/" 2>/dev/null || true)" = "200" ] && break
	sleep 1
done

code() { curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$@" 2>/dev/null || true; }

# --- HTTP-Checks über nginx -------------------------------------------------
check "GET /api/health/ → 200 + status ready" \
	"curl -s $ORIGIN/api/health/ | grep -q '\"status\": *\"ready\"'"
check "GET / → 200 (SPA-Shell)" "[ \"\$(code $ORIGIN/)\" = 200 ]"
check "GET /login → 200 (SPA-Fallback)" "[ \"\$(code $ORIGIN/login)\" = 200 ]"
check "GET /app/dashboard → 200 (App-Shell-Fallback)" "[ \"\$(code $ORIGIN/app/dashboard)\" = 200 ]"
ASSET_ALL="$(curl -s "$ORIGIN/" | grep -o -E '/assets/[^"]+\.js' || true)"
ASSET="${ASSET_ALL%%$'\n'*}"
check "index.html verweist auf /assets/*.js" "[ -n '$ASSET' ]"
if [ -n "$ASSET" ]; then
	check "Asset $ASSET → 200 + JavaScript + lange Cache-Zeit" \
		"curl -sI $ORIGIN$ASSET | tr -d '\r' | grep -qi -E '^content-type: .*javascript' && curl -sI $ORIGIN$ASSET | tr -d '\r' | grep -qi -E '^cache-control: max-age=31536000'"
fi
check "sw.js → 200 mit no-cache" \
	"curl -sI $ORIGIN/sw.js | tr -d '\r' | grep -qi -E '^cache-control: (no-cache|max-age=0)'"
check "manifest.json → 200" "[ \"\$(code $ORIGIN/manifest.json)\" = 200 ]"
check "/static/admin/css/base.css → 200 (collectstatic + alias)" "[ \"\$(code $ORIGIN/static/admin/css/base.css)\" = 200 ]"
check "/admin/login/ → 200 (Django-Admin über Proxy)" "[ \"\$(code -L $ORIGIN/admin/login/)\" = 200 ]"
check "/.hidden → 403 (versteckte Dateien gesperrt)" "[ \"\$(code $ORIGIN/.hidden)\" = 403 ]"
check "/media/ → kein Listing (403/404)" "[ \"\$(code $ORIGIN/media/)\" = 403 ] || [ \"\$(code $ORIGIN/media/)\" = 404 ]"
check "fremder Host → 400 (ALLOWED_HOSTS)" "[ \"\$(code -H 'Host: boeser.example' $ORIGIN/api/health/)\" = 400 ]"
check "Sicherheits-Header vorhanden" \
	"curl -sI $ORIGIN/ | tr -d '\r' | grep -qi '^x-content-type-options: nosniff' && curl -sI $ORIGIN/ | tr -d '\r' | grep -qi '^x-frame-options'"
check "WebSocket-Upgrade erreicht Daphne (kein 502/404 von nginx)" \
	"curl -s -o /dev/null -w '%{http_code}' -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' --max-time 5 $ORIGIN/ws/notifications/ | grep -qv -E '^(404|502)$'"
check "robots.txt → Disallow (nicht indexierbar)" "curl -s $ORIGIN/robots.txt | grep -q 'Disallow: /'"

# --- Login des Admins über die API ------------------------------------------
CSRF="$(curl -s -c "$WORK/jar" -H "Origin: $ORIGIN" "$ORIGIN/api/auth/csrf/" | "$PY" -c 'import sys,json
try: print(json.load(sys.stdin).get("csrfToken",""))
except Exception: print("")')"
LOGIN="$(curl -s -b "$WORK/jar" -c "$WORK/jar" -o "$WORK/login.json" -w '%{http_code}' -H "Origin: $ORIGIN" \
	-H "Content-Type: application/json" -H "X-CSRFToken: $CSRF" \
	--data "{\"email\":\"$ADMIN_EMAIL\",\"password\":\"$ADMIN_PW\"}" "$ORIGIN/api/auth/login/")"
check "Admin-Login über nginx → 200" "[ \"\$LOGIN\" = 200 ]"
check "Session gilt: /api/auth/me/ → authenticated true" \
	"curl -s -b $WORK/jar -H 'Origin: $ORIGIN' $ORIGIN/api/auth/me/ | grep -q '\"authenticated\":true'"
check "Falsches Passwort → nicht 200" \
	"[ \"\$(curl -s -o /dev/null -w '%{http_code}' -b $WORK/jar -H 'Origin: $ORIGIN' -H 'Content-Type: application/json' -H 'X-CSRFToken: $CSRF' --data '{\"email\":\"$ADMIN_EMAIL\",\"password\":\"falsch\"}' $ORIGIN/api/auth/login/)\" != 200 ]"

# --- Registrierung → Mail-Datei → Aktivierung → Login ------------------------
REG="$(curl -s -o "$WORK/reg.json" -w '%{http_code}' -c "$WORK/jar2" -H "Origin: $ORIGIN" \
	-H "Content-Type: application/json" -H "X-CSRFToken: $CSRF" \
	--data '{"email":"hof@example.org","password":"Gutes-Passwort-123","password_confirm":"Gutes-Passwort-123"}' \
	"$ORIGIN/api/auth/register/")"
check "Registrierung → 201" "[ \"\$REG\" = 201 ]"
check "Registrierung ohne email_send_failed" "! grep -q email_send_failed $WORK/reg.json"
sleep 1
check "Aktivierungs-Mail liegt als .eml im Ausgang" "ls $DATA_DIR/mail/*.eml >/dev/null 2>&1"
LINK_ALL="$("$PY" "$LOCAL/show-mail.py" --dir "$DATA_DIR/mail" --links-only 2>/dev/null || true)"
LINK="${LINK_ALL%%$'\n'*}"
check "show-mail.py extrahiert einen Aktivierungs-Link" "[[ '$LINK' == http* ]]"
# Aus dem Link uid/token für die API ziehen (Frontend-Route /activate?uid=..&token=..)
UID_="$(sed -E 's/.*[?&]uid=([^&]+).*/\1/' <<<"$LINK")"
TOKEN="$(sed -E 's/.*[?&]token=([^&]+).*/\1/' <<<"$LINK")"
if [ -n "$UID_" ] && [ -n "$TOKEN" ] && [ "$UID_" != "$LINK" ]; then
	ACT="$(curl -s -o "$WORK/act.json" -w '%{http_code}' -H "Origin: $ORIGIN" -H "Content-Type: application/json" \
		-H "X-CSRFToken: $CSRF" --data "{\"uid\":\"$UID_\",\"token\":\"$TOKEN\"}" "$ORIGIN/api/auth/activate/")"
	check "Konto über Link-Daten aktivieren → 200" "[ \"\$ACT\" = 200 ]"
	LOGIN2="$(curl -s -o /dev/null -w '%{http_code}' -H "Origin: $ORIGIN" -H "Content-Type: application/json" \
		-H "X-CSRFToken: $CSRF" --data '{"email":"hof@example.org","password":"Gutes-Passwort-123"}' "$ORIGIN/api/auth/login/")"
	check "Neues Konto kann sich anmelden → 200" "[ \"\$LOGIN2\" = 200 ]"
else
	bad "Aktivierungs-Link enthält uid/token (Link: $LINK)"
fi

# --- Browser-Login (Playwright, optional) -----------------------------------
if command -v python3 >/dev/null 2>&1 && python3 -c 'import playwright' 2>/dev/null; then
	if python3 - "$ORIGIN" "$ADMIN_EMAIL" "$ADMIN_PW" "$WORK" <<'PY'
import sys
from playwright.sync_api import sync_playwright
origin, email, password, work = sys.argv[1:5]
with sync_playwright() as p:
    browser = p.chromium.launch()
    page = browser.new_page(viewport={"width": 1280, "height": 800})
    errors = []
    page.on("pageerror", lambda e: errors.append(str(e)))
    page.goto(origin + "/login", wait_until="networkidle", timeout=60000)
    page.screenshot(path=work + "/01-login.png")
    page.fill("input[type=email], input[name=email]", email)
    page.fill("input[type=password]", password)
    page.evaluate("document.querySelector('button[type=submit]').click()")
    page.wait_for_url("**/app/**", timeout=30000)
    page.wait_for_load_state("networkidle", timeout=60000)
    page.screenshot(path=work + "/02-app.png")
    title = page.title()
    body = page.inner_text("body")
    print("URL nach Login:", page.url)
    print("Titel:", title)
    print("Sichtbarer Text (Auszug):", body[:160].replace("\n", " | "))
    real_errors = [e for e in errors if "ResizeObserver" not in e]
    browser.close()
    sys.exit(1 if real_errors else 0)
PY
	then ok "Browser-Login: /login → /app/* ohne JS-Fehler (Screenshots: $WORK/0*.png)"
	else bad "Browser-Login (Details oben)"
	fi
else
	printf '  \033[33mSKIP\033[0m Browser-Login (playwright nicht installiert)\n'
fi

printf '\n== Ergebnis: %d bestanden, %d fehlgeschlagen ==\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
