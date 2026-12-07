#!/bin/bash
# =============================================================================
#  OpenFarmPlanner – In-Container-Setup (inner.sh)
#
#  Läuft als root IM LXC. Der Host-Installer (install/openfarmplanner.sh) lädt
#  diese Datei samt Assets aus diesem Repo (GitHub), schiebt sie per pct push
#  nach $ASSET_DIR und führt sie per pct exec aus. Idempotent: jeder Schritt
#  prüft seinen Zustand vorher, ein zweiter Lauf ändert nichts mehr.
#
#  Erwartete Umgebungsvariablen (setzt der Host-Installer):
#    PORT          Web-Port von nginx (0.0.0.0)                         Standard 8780
#    APP_COMMIT    gepinnter Upstream-Commit (OpenFarmPlanner/planner) Pflicht
#    APP_VERSION   Anzeige-Version (Tag/Branch)                        optional
#    MODE          install | update                                   Standard install
#    ASSET_DIR     deploy-Dateien aus diesem Repo     /root/openfarmplanner-assets
#    TRACE         1 = bash -x nach $ROOT_HOME/openfarmplanner-trace.log
#    LOG_FILE      Setup-Log (der Host schreibt die Ausgabe per tee hinein)
#  Optional: APP_REPO APP_DIR DATA_DIR ADMIN_EMAIL MEMORY_MB APP_USER
#  Systempfade sind für das Mock-Harness überschreibbar (ETC_DIR, SYSTEMD_DIR,
#  NGINX_DIR, NGINX_LOG_DIR, APT_CONF_DIR, USR_LOCAL_BIN, ROOT_HOME, LOG_DIR).
#
#  Ergebnis:
#    $APP_DIR/source         Upstream-Checkout (Commit $APP_COMMIT)
#    $APP_DIR/venv           Python + deploy/requirements.txt (Hash-geprüft)
#    $APP_DIR/local          Start-Wrapper, Mail-Backend, Helfer
#    $DATA_DIR               Mail-Ausgang + Medien (SQLite liegt in source/backend)
#    nginx :$PORT            PWA + Proxy → Daphne auf 127.0.0.1:$BACKEND_PORT
#    openfarmplanner.service (Restart=always)
# =============================================================================

set -Eeuo pipefail

# ----------------------------------------------------------------- Parameter
PORT="${PORT:-8780}"
BACKEND_PORT="${BACKEND_PORT:-8000}"
MODE="${MODE:-install}"
TRACE="${TRACE:-0}"
APP_COMMIT="${APP_COMMIT:?APP_COMMIT fehlt (Upstream-Commit)}"
APP_VERSION="${APP_VERSION:-}"
APP_REPO="${APP_REPO:-https://github.com/OpenFarmPlanner/planner.git}"
APP_DIR="${APP_DIR:-/opt/openfarmplanner}"
DATA_DIR="${DATA_DIR:-/var/lib/openfarmplanner}"
APP_USER="${APP_USER:-openfarmplanner}"
ADMIN_EMAIL="${ADMIN_EMAIL:-admin@openfarmplanner.local}"
ADMIN_USER="${ADMIN_USER:-admin}"
MEMORY_MB="${MEMORY_MB:-2048}"
ASSET_DIR="${ASSET_DIR:-/root/openfarmplanner-assets}"
LOG_FILE="${LOG_FILE:-/var/log/openfarmplanner-setup.log}"

# Systempfade (nur das Mock-Harness überschreibt sie).
ETC_DIR="${ETC_DIR:-/etc}"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
NGINX_DIR="${NGINX_DIR:-/etc/nginx}"
RUN_DIR="${RUN_DIR:-/run/openfarmplanner}"
NGINX_LOG_DIR="${NGINX_LOG_DIR:-/var/log/nginx}"
APT_CONF_DIR="${APT_CONF_DIR:-/etc/apt/apt.conf.d}"
USR_LOCAL_BIN="${USR_LOCAL_BIN:-/usr/local/bin}"
ROOT_HOME="${ROOT_HOME:-/root}"
LOG_DIR="${LOG_DIR:-/var/log}"

SRC="$APP_DIR/source"
BE="$SRC/backend"
FE="$SRC/frontend"
VENV="$APP_DIR/venv"
TOOLS_VENV="$APP_DIR/tools-venv"
LOCAL="$APP_DIR/local"
BIN_DIR="$APP_DIR/bin"
ENV_FILE="$BE/.env"
CREDS_FILE="$ROOT_HOME/openfarmplanner-admin.txt"
GENERATED_REQ="$APP_DIR/requirements.generated.txt"
SERVICE="openfarmplanner"

APT_LOG="$LOG_DIR/openfarmplanner-apt.log"
PIP_LOG="$LOG_DIR/openfarmplanner-pip.log"
NPM_LOG="$LOG_DIR/openfarmplanner-npm.log"
BUILD_LOG="$LOG_DIR/openfarmplanner-build.log"
GIT_LOG="$LOG_DIR/openfarmplanner-git.log"
HEAD_SHA=""

# Dateien aus diesem Repo, die der Host nach $ASSET_DIR geschoben hat.
ASSETS_REQUIRED=(
	deploy/inner.sh
	deploy/requirements.txt
	deploy/nginx-openfarmplanner.conf
	deploy/openfarmplanner.service
	deploy/mailfile.py
	deploy/show-mail.py
	deploy/update-hosts.sh
	deploy/start-daphne.sh
	deploy/ofp-manage.sh
)

# PATH nur ERGÄNZEN (nie überschreiben) – /usr/local/bin fehlt im pct-exec-PATH.
for _p in /usr/local/sbin /usr/local/bin /usr/sbin /usr/bin /sbin /bin; do
	case ":${PATH:-}:" in
	*":$_p:") ;;
	*) export PATH="${PATH:-}${PATH:+:}$_p" ;;
	esac
done
export DEBIAN_FRONTEND=noninteractive
export LANG=C.UTF-8 LC_ALL=C.UTF-8

# ----------------------------------------------------------------- Ausgabe
c_info() { printf '[i] %s\n' "$*"; }
c_ok() { printf '\033[32m[OK]\033[0m %s\n' "$*"; }
c_warn() { printf '\033[33m[!]\033[0m %s\n' "$*"; }
c_err() { printf '\033[31m[X]\033[0m %s\n' "$*" >&2; }
die() { c_err "$*"; exit 1; }

tail_log() {
	# tail_log DATEI WAS – Fehler mit den letzten Zeilen des Tool-Logs (ganze Kette).
	local rc=$?
	c_err "$2 fehlgeschlagen (Exit $rc) – letzte 40 Zeilen aus $1:"
	tail -n 40 "$1" 2>/dev/null >&2 || c_err "(Log $1 nicht lesbar)"
	exit 1
}

print_diagnosis() {
	c_err "--- systemctl status $SERVICE ---"
	timeout 20 systemctl status "$SERVICE" --no-pager -n 20 >&2 2>/dev/null || c_err "(nicht verfügbar)"
	c_err "--- journalctl -u $SERVICE (letzte 40 Zeilen) ---"
	timeout 20 journalctl -u "$SERVICE" -n 40 --no-pager >&2 2>/dev/null || c_err "(nicht verfügbar)"
	if [ -f "$NGINX_LOG_DIR/openfarmplanner.error.log" ]; then
		c_err "--- nginx error.log (letzte 20 Zeilen) ---"
		tail -n 20 "$NGINX_LOG_DIR/openfarmplanner.error.log" >&2 2>/dev/null || true
	fi
}

on_error() {
	local code=$? line=$1 frame i=0
	trap - ERR
	c_err ""
	c_err "In-Container-Setup abgebrochen: Exit $code in Zeile $line."
	c_err "Befehl:  ${BASH_COMMAND}"
	while frame="$(caller "$i" 2>/dev/null)"; do
		c_err "Aufrufer: $frame"
		i=$((i + 1))
	done
	for frame in "$APT_LOG" "$PIP_LOG" "$NPM_LOG" "$BUILD_LOG" "$GIT_LOG"; do
		if [ -s "$frame" ]; then
			c_err "--- $(basename "$frame") (letzte 15 Zeilen) ---"
			tail -n 15 "$frame" >&2 2>/dev/null || true
		fi
	done
	print_diagnosis
	exit "$code"
}
trap 'on_error $? $LINENO' ERR

# ----------------------------------------------------------------- Helfer
chown_app() {
	# Ownership nur, wenn der Dienst-Benutzer existiert (Harness: kein Benutzer).
	if id "$APP_USER" >/dev/null 2>&1; then
		chown -R "$APP_USER:$APP_USER" "$1"
	fi
}

as_app_user() {
	# Befehl als Dienst-Benutzer ausführen – sonst entstünden root-eigene
	# Datenbank-/Cache-Dateien im Quellbaum. Ohne Benutzer (Harness): direkt.
	if id "$APP_USER" >/dev/null 2>&1; then
		runuser -u "$APP_USER" -- env HOME="$APP_DIR" PYTHONPATH="$LOCAL" "$@"
	else
		env HOME="$APP_DIR" PYTHONPATH="$LOCAL" "$@"
	fi
}

render() {
	# render QUELLE ZIEL – Platzhalter ersetzen. Pfade enthalten weder | noch &.
	sed -e "s|__PORT__|$PORT|g" \
		-e "s|__BACKEND_PORT__|$BACKEND_PORT|g" \
		-e "s|__APP_DIR__|$APP_DIR|g" \
		-e "s|__DATA_DIR__|$DATA_DIR|g" \
		-e "s|__NGINX_LOG_DIR__|$NGINX_LOG_DIR|g" \
		-e "s|__APP_USER__|$APP_USER|g" \
		"$1" >"$2"
}

ensure_env_key() {
	# ensure_env_key SCHLUESSEL WERT – nur eintragen, wenn der Schlüssel fehlt.
	if ! grep -q "^$1=" "$ENV_FILE"; then
		printf '%s=%s\n' "$1" "$2" >>"$ENV_FILE"
	fi
}

load_hosts_env() {
	# Die IP-abhängigen Django-Einstellungen (ALLOWED_HOSTS, CSRF, PUBLIC_FRONTEND_URL)
	# gelten auch für manage.py – nicht nur für den Dienst (sonst bricht Django im
	# Produktionsmodus schon beim Import der Settings ab).
	RUN_DIR="${RUN_DIR:-/run/openfarmplanner}"
	"$LOCAL/update-hosts.sh" >/dev/null
	set -a
	# shellcheck disable=SC1091
	. "$RUN_DIR/hosts.env"
	set +a
}

apt_update() {
	local rc=0
	c_info "apt: update ..."
	if ! timeout 600 apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=30 \
		-o Acquire::https::Timeout=30 -o DPkg::Lock::Timeout=120 update >>"$APT_LOG" 2>&1; then
		rc=$?
		c_err "apt-get update fehlgeschlagen (Exit $rc) – relevante Zeilen aus $APT_LOG:"
		grep -nE '^(E:|Err:|W:)|Failed|Unable|Could not|Temporary failure' "$APT_LOG" | tail -n 20 >&2 || true
		tail -n 10 "$APT_LOG" >&2 || true
	fi
	return "$rc"
}

apt_install() {
	# apt_install BEZEICHNUNG PAKET... – Exit != 0 bei Fehler (Aufrufer entscheidet).
	local tag="$1" rc=0
	shift
	c_info "apt: installiere $tag ..."
	if ! timeout 900 apt-get -o Acquire::Retries=3 -o Acquire::http::Timeout=30 \
		-o Acquire::https::Timeout=30 -o DPkg::Lock::Timeout=120 \
		install -y -qq --no-install-recommends "$@" >>"$APT_LOG" 2>&1; then
		rc=$?
		c_err "apt-get install ($tag) fehlgeschlagen (Exit $rc) – relevante Zeilen aus $APT_LOG:"
		grep -nE '^(E:|Err:|W:)|Depends:|not going to be installed|Unable to|Failed to fetch|has no installation candidate' "$APT_LOG" |
			tail -n 20 >&2 || true
		tail -n 10 "$APT_LOG" >&2 || true
		return "$rc"
	fi
	c_ok "$tag installiert."
	return 0
}

# ----------------------------------------------------------------- Schritte
step_trace() {
	install -d -m 0755 "$LOG_DIR" "$(dirname "$LOG_FILE")"
	for log in "$APT_LOG" "$PIP_LOG" "$NPM_LOG" "$BUILD_LOG" "$GIT_LOG"; do
		: >"$log" 2>/dev/null || true
	done
	if [ "$TRACE" = "1" ]; then
		install -d -m 0700 "$ROOT_HOME"
		exec {TRACE_FD}>>"$ROOT_HOME/openfarmplanner-trace.log"
		BASH_XTRACEFD="$TRACE_FD"
		PS4='+ (${BASH_SOURCE##*/}:${LINENO}): ${FUNCNAME[0]:+${FUNCNAME[0]}(): }'
		set -x
	fi
}

step_apt() {
	# Grube (bekannt): Der apt-Sandbox-Benutzer _apt darf resolv.conf nicht lesen
	# (getent ok, apt tot) → Datei lesbar machen und per Selbsttest prüfen.
	chmod 0644 "$ETC_DIR/resolv.conf" 2>/dev/null || true
	install -d -m 0755 "$APT_CONF_DIR"
	if id _apt >/dev/null 2>&1 && ! runuser -u _apt -- getent hosts deb.debian.org >/dev/null 2>&1; then
		c_warn "apt-Sandbox-Benutzer _apt löst keine Namen auf → APT::Sandbox::User=root"
		printf 'APT::Sandbox::User "root";\n' >"$APT_CONF_DIR/99openfarmplanner-sandbox"
	fi
	apt_update || exit 1
	# Grube (bekannt): das nackte Debian-Template hat kein curl → zuerst apt, dann Downloads.
	apt_install "Basispakete (curl, Python, Node, nginx, git, gettext)" \
		curl ca-certificates openssl git sqlite3 gettext python3 python3-venv nginx nodejs npm || exit 1
}

step_python() {
	local ver
	ver="$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])' 2>/dev/null || echo 0.0)"
	if ! python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 12) else 1)' 2>/dev/null; then
		die "Python $ver ist zu alt – OpenFarmPlanner braucht Python 3.12+ (Debian-13-Template verwenden)."
	fi
	c_ok "Python $ver"
}

node_ok() {
	command -v node >/dev/null 2>&1 && command -v npm >/dev/null 2>&1 || return 1
	# Vite 8 verlangt Node ^20.19.0 || >=22.12.0.
	node -e 'const [a,b]=process.versions.node.split(".").map(Number); process.exit((a>20||(a===20&&b>=19))?0:1)' 2>/dev/null
}

step_node() {
	if node_ok; then
		c_ok "Node $(node -v 2>/dev/null), npm $(npm -v 2>/dev/null) (Debian-Paket)"
		return 0
	fi
	# Debian 12 (Node 18) oder älter: NodeSource liefert baseline-sichere Debian-Pakete.
	c_warn "Node $(node -v 2>/dev/null || echo fehlt) reicht nicht für Vite 8 (braucht ≥ 20.19) – richte NodeSource (Node 22) ein ..."
	install -d -m 0755 "$ETC_DIR/apt/keyrings" "$ETC_DIR/apt/sources.list.d"
	if ! curl -fsSL --connect-timeout 15 --max-time 60 https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
		-o "$ETC_DIR/apt/keyrings/nodesource.gpg" >>"$APT_LOG" 2>&1; then
		c_err "NodeSource-GPG-Schlüssel nicht ladbar (Log: $APT_LOG)."
		tail -n 10 "$APT_LOG" >&2 || true
		exit 1
	fi
	printf 'deb [signed-by=%s/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main\n' "$ETC_DIR" \
		>"$ETC_DIR/apt/sources.list.d/nodesource.list"
	apt_update || exit 1
	apt_install "Node.js 22 (NodeSource)" nodejs || die "Node.js 22 konnte nicht installiert werden – Log: $APT_LOG"
	node_ok || die "Node $(node -v 2>/dev/null || echo fehlt) erfüllt die Anforderung nicht (≥ 20.19)."
	c_ok "Node $(node -v), npm $(npm -v) (NodeSource)"
}

step_user_dirs() {
	install -d -m 0755 "$APP_DIR" "$LOCAL" "$BIN_DIR" "$SRC" "$USR_LOCAL_BIN"
	install -d -m 0755 "$ETC_DIR/openfarmplanner"
	if ! id "$APP_USER" >/dev/null 2>&1; then
		useradd --system --home-dir "$APP_DIR" --shell /usr/sbin/nologin --user-group "$APP_USER"
		c_ok "Dienst-Benutzer $APP_USER angelegt."
	fi
	# 0755: nginx (www-data) muss Medien lesen; nur der Mail-Ausgang ist privat.
	install -d -m 0755 "$DATA_DIR" "$DATA_DIR/media"
	install -d -m 0750 "$DATA_DIR/mail"
	chown_app "$DATA_DIR"
	c_ok "Verzeichnisse: $APP_DIR, $DATA_DIR"
}

step_assets() {
	local f
	for f in "${ASSETS_REQUIRED[@]}"; do
		f="${f#deploy/}"
		[ -s "$ASSET_DIR/$f" ] || die "Asset unvollständig: $ASSET_DIR/$f (Download abgebrochen – Installer erneut starten)."
	done
	install -m 0644 "$ASSET_DIR/mailfile.py" "$LOCAL/mailfile.py"
	install -m 0644 "$ASSET_DIR/show-mail.py" "$LOCAL/show-mail.py"
	render "$ASSET_DIR/update-hosts.sh" "$LOCAL/update-hosts.sh"
	render "$ASSET_DIR/start-daphne.sh" "$LOCAL/start-daphne.sh"
	render "$ASSET_DIR/ofp-manage.sh" "$BIN_DIR/ofp-manage"
	chmod 0755 "$LOCAL/update-hosts.sh" "$LOCAL/start-daphne.sh" "$BIN_DIR/ofp-manage"
	ln -sfn "$BIN_DIR/ofp-manage" "$USR_LOCAL_BIN/ofp-manage"
	c_ok "Helfer installiert: $LOCAL und ofp-manage"
}

step_source() {
	local attempt rc=0
	if [ ! -d "$SRC/.git" ]; then
		c_info "Lege Quell-Checkout an: $SRC"
		rm -rf "$SRC"
		install -d -m 0755 "$SRC"
		git -C "$SRC" init -q
		git -C "$SRC" remote add origin "$APP_REPO"
	else
		c_info "Aktualisiere Quell-Checkout: $SRC"
	fi
	for attempt in 1 2 3; do
		c_info "git fetch (Commit ${APP_COMMIT:0:12}, Versuch $attempt/3) ..."
		rc=0
		timeout 900 git -C "$SRC" fetch -q --depth 1 --no-tags origin "$APP_COMMIT" >>"$GIT_LOG" 2>&1 || rc=$?
		[ "$rc" -eq 0 ] && break
		if [ "$attempt" -lt 3 ]; then
			c_warn "git fetch fehlgeschlagen (Exit $rc) – neuer Versuch in 5 s (Log: $GIT_LOG)"
			sleep 5
		fi
	done
	if [ "$rc" -ne 0 ]; then
		c_err "Quellcode konnte nicht geladen werden (git fetch Exit $rc): $APP_REPO @ $APP_COMMIT"
		tail -n 15 "$GIT_LOG" >&2 || true
		exit 1
	fi
	git -C "$SRC" checkout -q --force --detach FETCH_HEAD
	HEAD_SHA="$(git -C "$SRC" rev-parse HEAD)"
	[ "$HEAD_SHA" = "$APP_COMMIT" ] || c_warn "Ref $APP_COMMIT wurde auf Commit $HEAD_SHA aufgelöst."
	# Installierte Version für --status festhalten.
	printf 'version=%s\ncommit=%s\n' "${APP_VERSION:-$HEAD_SHA}" "$HEAD_SHA" >"$APP_DIR/UPSTREAM_VERSION"
	chown_app "$BE"
	c_ok "Quellcode: OpenFarmPlanner @ ${HEAD_SHA:0:12}"
}

step_venv() {
	local req="$ASSET_DIR/requirements.txt" want="" have=""
	if [ ! -x "$VENV/bin/python" ]; then
		c_info "Erstelle Python-vEnv: $VENV"
		python3 -m venv "$VENV"
	fi
	# Die gepinnte requirements.txt gehört zu EINEM Release. Bei --app-version
	# auf ein anderes Release passt der pdm.lock-Content-Hash nicht mehr → dann
	# zur Not direkt aus dem neuen pdm.lock exportieren.
	want="$(grep -m1 -oE 'pdm-lock-content-hash:[[:space:]]*sha256:[0-9a-f]+' "$req" | awk '{print $NF}' || true)"
	have="$(grep -m1 -oE '^content_hash[[:space:]]*=[[:space:]]*"sha256:[0-9a-f]+"' "$BE/pdm.lock" 2>/dev/null | grep -oE 'sha256:[0-9a-f]+' || true)"
	if [ -n "$want" ] && [ "$want" != "$have" ]; then
		c_warn "deploy/requirements.txt gehört zu einem anderen Release (pdm.lock: ${have:-unbekannt}) – exportiere frisch per pdm."
		python3 -m venv "$TOOLS_VENV"
		(timeout 600 "$TOOLS_VENV/bin/pip" install -q --disable-pip-version-check "pdm==2.29.5" "hishel==1.4.0" >>"$PIP_LOG" 2>&1) || tail_log "$PIP_LOG" "pdm-Installation"
		(cd "$BE" && timeout 300 "$TOOLS_VENV/bin/pdm" export --prod -f requirements -o "$GENERATED_REQ" >>"$PIP_LOG" 2>&1) || tail_log "$PIP_LOG" "pdm export"
		req="$GENERATED_REQ"
	fi
	c_info "pip: installiere Backend-Abhängigkeiten (Hash-geprüft) ..."
	(timeout 900 "$VENV/bin/pip" install --no-cache-dir --disable-pip-version-check -r "$req" >>"$PIP_LOG" 2>&1) || tail_log "$PIP_LOG" "pip install"
	c_ok "Backend-Abhängigkeiten installiert."
}

step_frontend() {
	local attempt rc=0
	if [ -f "$FE/dist/index.html" ] && [ "$(cat "$FE/dist/.ofp-build-commit" 2>/dev/null || true)" = "$HEAD_SHA" ]; then
		c_ok "Frontend-Build für ${HEAD_SHA:0:12} bereits vorhanden – übersprungen."
		return 0
	fi
	rm -f "$FE/dist/.ofp-build-commit"
	c_info "npm ci (~1170 Pakete, ~760 MB) – dauert 1–3 Minuten ..."
	for attempt in 1 2; do
		rc=0
		(cd "$FE" && timeout 1500 npm ci --no-audit --no-fund --loglevel=error >>"$NPM_LOG" 2>&1) || rc=$?
		[ "$rc" -eq 0 ] && break
		if [ "$attempt" -lt 2 ]; then
			c_warn "npm ci fehlgeschlagen (Exit $rc) – räume node_modules auf und versuche es erneut ..."
			rm -rf "$FE/node_modules"
			sleep 5
		fi
	done
	[ "$rc" -eq 0 ] || tail_log "$NPM_LOG" "npm ci"
	c_ok "npm ci fertig."
	# SEO-Prerender (postbuild) braucht Chrome und dient nur öffentlichen
	# Marketing-Seiten → übersprungen. robots.txt: VITE_SEO_INDEXABLE=false.
	export VITE_SEO_INDEXABLE=false
	if [ "$MEMORY_MB" -ge 3500 ]; then
		c_info "Frontend-Build: Typprüfung (tsc -b, ~2,3 GB RAM) + vite build ..."
		if ! (cd "$FE" && timeout 1500 npx tsc -b >>"$BUILD_LOG" 2>&1); then
			c_warn "Typprüfung fehlgeschlagen – fahre mit vite build fort (Details: $BUILD_LOG)"
			tail -n 15 "$BUILD_LOG" >&2 || true
		fi
	else
		c_info "Frontend-Build: vite build (Typprüfung übersprungen: unter 3,5 GB RAM; das Release ist upstream CI-geprüft) ..."
	fi
	(cd "$FE" && timeout 1500 npx vite build >>"$BUILD_LOG" 2>&1) || tail_log "$BUILD_LOG" "vite build"
	[ -f "$FE/dist/index.html" ] || die "frontend/dist/index.html fehlt nach dem Build (Log: $BUILD_LOG)."
	# SPA-Shell für /app/* (sonst erzeugt der Prerender-Schritt diese Datei).
	cp "$FE/dist/index.html" "$FE/dist/app-shell.html"
	printf '%s\n' "$HEAD_SHA" >"$FE/dist/.ofp-build-commit"
	rm -rf "$FE/node_modules"
	chmod -R a+rX "$FE/dist"
	c_ok "Frontend gebaut ($(du -sh "$FE/dist" | cut -f1))."
}

step_django_env() {
	# backend/.env bleibt bei --update erhalten (SECRET_KEY!), fehlende Schlüssel
	# werden ergänzt. IP-abhängige Werte setzt start-daphne.sh zur Laufzeit.
	local secret
	install -d -m 0755 "$BE"
	if [ ! -f "$ENV_FILE" ]; then
		umask 077
		: >"$ENV_FILE"
		umask 022
	fi
	# Kein `tr </dev/urandom | head`: SIGPIPE (141) unter pipefail → ohne Pipe.
	secret="$(openssl rand -hex 32)"
	ensure_env_key DEBUG False
	ensure_env_key DJANGO_ENV production
	ensure_env_key SECRET_KEY "$secret"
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
	chown_app "$ENV_FILE"
	c_ok "Django-Konfiguration: $ENV_FILE"
}

step_django_db() {
	chown_app "$BE"
	cd "$BE"
	c_info "Django: migrate (240 Migrationen) ..."
	as_app_user "$VENV/bin/python" manage.py migrate --noinput
	c_ok "Datenbank-Migrationen angewendet."
	c_info "Django: collectstatic ..."
	as_app_user "$VENV/bin/python" manage.py collectstatic --noinput >/dev/null
	c_ok "Static-Dateien gesammelt (nginx liefert /static/ aus)."
	# Übersetzungen (.mo) sind bei Upstream nicht eingecheckt; ohne sie sind
	# Backend-Texte Englisch. Fehlt msgfmt oder schlägt es fehl: nur Warnung.
	if command -v msgfmt >/dev/null 2>&1 && as_app_user "$VENV/bin/python" manage.py compilemessages \
		--settings=config.settings_test --ignore=.venv >>"$LOG_FILE" 2>&1; then
		c_ok "Übersetzungen compiliert."
	else
		c_warn "compilemessages übersprungen (gettext fehlt oder Fehler) – Backend-Meldungen eventuell Englisch."
	fi
}

step_django_admin() {
	local pw
	cd "$BE"
	if as_app_user "$VENV/bin/python" manage.py shell -c 'import sys
from django.contrib.auth import get_user_model
sys.exit(0 if get_user_model().objects.filter(is_superuser=True).exists() else 1)' >/dev/null 2>&1; then
		c_ok "Admin-Konto vorhanden (unverändert)."
		return 0
	fi
	# Kein `tr </dev/urandom | head`: SIGPIPE (141) unter pipefail → ohne Pipe.
	pw="OFP-$(openssl rand -hex 8)"
	DJANGO_SUPERUSER_PASSWORD="$pw" as_app_user "$VENV/bin/python" manage.py createsuperuser \
		--noinput --username "$ADMIN_USER" --email "$ADMIN_EMAIL"
	umask 077
	{
		printf 'url=http://<CT-IP>:%s\n' "$PORT"
		printf 'login=%s\n' "$ADMIN_EMAIL"
		printf 'password=%s\n' "$pw"
	} >"$CREDS_FILE"
	umask 022
	c_ok "Admin-Konto angelegt: $ADMIN_EMAIL"
}

step_systemd() {
	install -d -m 0755 "$SYSTEMD_DIR"
	install -m 0644 "$ASSET_DIR/openfarmplanner.service" "$SYSTEMD_DIR/$SERVICE.service"
	systemctl daemon-reload
	systemctl enable "$SERVICE" >/dev/null 2>&1 || true
	systemctl restart "$SERVICE"
	c_ok "Dienst $SERVICE.service aktiviert und gestartet (Restart=always)."

	# Selbsttest der IP-Ermittlung: hosts.env muss die LAN-IP enthalten, sonst
	# antwortet Django aus dem LAN mit HTTP 400 (DisallowedHost). Der Dienst
	# schreibt hosts.env beim Start (start-daphne.sh → update-hosts.sh).
	local hl_file hl_ip hl_tries
	hl_file="$RUN_DIR/hosts.env"
	hl_ip=""
	for hl_tries in $(seq 1 30); do
		[ -r "$hl_file" ] || { sleep 1; continue; }
		hl_ip="$(sed -n 's/^ALLOWED_HOSTS=//p' "$hl_file" | head -n1 || true)"
		case ",$hl_ip," in
		*,127.0.0.1,*) sleep 1 ;;
		*) break ;;
		esac
	done
	if [ -z "$hl_ip" ] || ! grep -qE '(^|,)[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(,|$)' <<<"$hl_ip"; then
		c_err "Die CT-IP konnte nicht ermittelt werden – ALLOWED_HOSTS enthält keine LAN-Adresse."
		c_err "Das Web-UI wäre nur von 127.0.0.1 erreichbar (LAN → HTTP 400 DisallowedHost)."
		c_err "$hl_file:"
		cat "$hl_file" >&2 2>/dev/null || c_err "(nicht lesbar)"
		c_err "hostname -I im Container: '$(hostname -I 2>/dev/null || echo leer)'"
		c_err "ip -4 addr: $(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | tr '\n' ' ')"
		c_err "Prüfen: RestrictAddressFamilies=… AF_NETLINK in der Unit."
		exit 1
	fi
	c_ok "ALLOWED_HOSTS mit LAN-IP: $hl_ip"
}

step_nginx() {
	local site="$NGINX_DIR/sites-available/openfarmplanner"
	install -d -m 0755 "$NGINX_DIR/sites-available" "$NGINX_DIR/sites-enabled" "$NGINX_LOG_DIR"
	render "$ASSET_DIR/nginx-openfarmplanner.conf" "$site"
	chmod 0644 "$site"
	ln -sfn "$site" "$NGINX_DIR/sites-enabled/$SERVICE"
	rm -f "$NGINX_DIR/sites-enabled/default"
	if ! timeout 60 nginx -t >>"$LOG_FILE" 2>&1; then
		c_err "nginx-Konfiguration ungültig (Ausgabe von nginx -t):"
		timeout 60 nginx -t >&2 2>&1 || true
		exit 1
	fi
	systemctl enable nginx >/dev/null 2>&1 || true
	systemctl restart nginx
	c_ok "nginx läuft auf Port $PORT (Proxy → 127.0.0.1:$BACKEND_PORT)."
}

step_health() {
	local i body="" code="" asset=""
	c_info "Warte auf API (http://127.0.0.1:$PORT/api/health/) ..."
	for i in $(seq 1 45); do
		body="$(curl -s --max-time 5 "http://127.0.0.1:$PORT/api/health/" 2>/dev/null || true)"
		if grep -q '"status": *"ready"' <<<"$body"; then
			break
		fi
		sleep 1
		if [ "$i" -eq 45 ]; then
			c_err "API antwortet nach 45 s nicht mit status=ready (zuletzt: '${body:-leer}')."
			print_diagnosis
			exit 1
		fi
	done
	c_ok "API bereit: $body"
	code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:$PORT/" 2>/dev/null || true)"
	if [ "$code" != "200" ]; then
		c_err "Web-UI antwortet mit HTTP '$code' (erwartet 200)."
		tail -n 20 "$NGINX_LOG_DIR/openfarmplanner.error.log" >&2 2>/dev/null || true
		exit 1
	fi
	# Erstes JS-Modul der index.html muss als echtes JavaScript ausgeliefert werden.
	asset="$(curl -s --max-time 10 "http://127.0.0.1:$PORT/" 2>/dev/null | grep -o -E '/assets/[^"]+\.js' | head -n1 || true)"
	if [ -n "$asset" ]; then
		code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:$PORT$asset" 2>/dev/null || true)"
		[ "$code" = "200" ] || { c_err "Frontend-Asset $asset liefert HTTP '$code' (erwartet 200)."; exit 1; }
	fi
	c_ok "Web-UI: HTTP 200 (Shell${asset:+ und $asset} über nginx)."
	if command -v nft >/dev/null 2>&1 && [ -n "$(timeout 20 nft list ruleset 2>/dev/null)" ]; then
		c_warn "Im Container sind nftables-Regeln aktiv – Port $PORT muss für das LAN offen sein:"
		timeout 20 nft list ruleset 2>/dev/null | head -n 30 >&2 || true
	fi
}

step_done() {
	rm -rf "$TOOLS_VENV"
	apt-get clean >/dev/null 2>&1 || true
	c_ok "Setup abgeschlossen (Modus $MODE, OpenFarmPlanner ${HEAD_SHA:0:12})."
}

# ----------------------------------------------------------------- Hauptprogramm
step_trace
step_apt
step_python
step_node
step_user_dirs
step_assets
step_source
step_venv
step_frontend
step_django_env
load_hosts_env
step_django_db
step_django_admin
step_systemd
step_nginx
step_health
step_done
