#!/bin/bash
# =============================================================================
#  OpenFarmPlanner – Proxmox-Installer (Community-Scripts-Stil)
#
#  Erstellt einen unprivilegierten LXC (Debian 13) mit dem echten
#  OpenFarmPlanner (openfarmplanner.org, AGPL-3.0): Anbauplanung für
#  Gemüsebaubetriebe und SoLaWi – Pflanzpläne, Anbaukalender, Beete, Aufgaben,
#  Saatgutbedarf, Ernten, Fruchtfolge.
#    Frontend: React 19 + Vite (PWA; wird im Container gebaut)
#    Backend:  Django 5.2 + DRF + Channels (SQLite); Daphne nur auf Loopback
#    Web-UI:   http://<CT-IP>:8780  (nginx: PWA + Reverse-Proxy)
#
#  Einzeiler (auf dem Proxmox-Host als root):
#    bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenFarmPlannerServer/main/install/openfarmplanner.sh)"
#
#  Optionen:
#    --id <CTID>          Container-ID (Standard: nächste freie ID)
#    --hostname <NAME>    Container-Hostname (Standard: openfarmplanner)
#    --cores <N>          vCPU-Kerne (Standard: 2)
#    --memory <MB>        RAM in MB (Standard: 2048; ab 4096 mit Typprüfung beim Build)
#    --disk <GB>          Disk in GB (Standard: 8)
#    --storage <NAME>     Storage für rootfs (Standard: automatisch – Thin-Pool bevorzugt)
#    --bridge <NAME>      Netzwerk-Bridge (Standard: erste vmbrX)
#    --ip <CIDR>          statische IP statt DHCP, z. B. 192.168.178.50/24
#    --gateway <IP>       Gateway zur statischen IP (Standard: x.x.x.1)
#    --app-version <REF>  OpenFarmPlanner-Version: Tag, Branch, Commit oder "latest"
#                         (Standard: v1.340.2)
#    --admin-email <ADDR> Anmelde-E-Mail des Admin-Kontos (Standard: admin@openfarmplanner.local)
#    --force              vorhandenen OpenFarmPlanner-Container ersetzen (löscht alle Daten)
#    --yes                Rückfragen bejahen
#    --update             Bestehende Installation aktualisieren (Code + Abhängigkeiten)
#    --uninstall          Container löschen (fragt nach, es sei denn --yes)
#    --status             Status, URL, Version, Zugangsdaten anzeigen
#    --logs [N]           letzte N Log-Zeilen des Dienstes (Standard: 80)
#    --mail [N]           Aktivierungs-/Einladungs-Mails aus dem lokalen Ausgang anzeigen
#    --backup [DATEI]     Sicherung (DB, Medien, Mails, .env) auf den Host ziehen
#    --help               Hilfe anzeigen
#
#  Volles Trace (jeder Befehl) bei Installationsproblemen:
#    OPENFARMPLANNER_TRACE=1 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenFarmPlannerServer/main/install/openfarmplanner.sh)"
#    → Trace: /tmp/openfarmplanner-trace.log (Host) und /root/openfarmplanner-trace.log (Container)
# =============================================================================

set -Eeuo pipefail

# ----------------------------------------------------------------- Variablen
APP_ID="openfarmplanner"          # Dienstname, Systemuser, Installer-Dateiname
APP_TITLE="OpenFarmPlanner"
APP_VERSION_INSTALLER="1.0.3"     # Version dieses Installers
CT_HOSTNAME="openfarmplanner"     # Name des Containers
SERVICE_NAME="openfarmplanner"
BACKEND_PORT=8000                 # Daphne, nur 127.0.0.1 im Container

# Dieses Repo (Installer + Deploy-Dateien)
REPO_SLUG="HatchetMan111/OpenFarmPlannerServer"
REPO_RAW="https://raw.githubusercontent.com/${REPO_SLUG}"
REPO_URL="https://github.com/${REPO_SLUG}"
BRANCH="main"
# Einziger Ort, an dem der Einzeiler steht (single-quoted, damit er 1:1 gedruckt wird).
# shellcheck disable=SC2016
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenFarmPlannerServer/main/install/openfarmplanner.sh)"'

# Upstream: OpenFarmPlanner, gepinnt auf ein Release (Tag → Commit).
UPSTREAM_SLUG="OpenFarmPlanner/planner"
UPSTREAM_GIT="https://github.com/${UPSTREAM_SLUG}.git"
APP_REF="v1.340.2"
APP_COMMIT="76f85208e3847e3f6120b9dfbeb6b26ec740be3f"

WEB_PORT=8780                     # Web-UI (nginx, bindet 0.0.0.0), vom LAN aus erreichbar
CT_APP_DIR="/opt/openfarmplanner" # Code, venv im Container
CT_DATA_DIR="/var/lib/openfarmplanner" # Mail-Ausgang + Medien (SQLite liegt im Quellbaum)
CT_ASSET_DIR="/root/openfarmplanner-assets"
SETUP_LOG="/var/log/openfarmplanner-setup.log"
CREDS_FILE="/root/openfarmplanner-admin.txt"

# Dateien aus deploy/, die der Host lädt und in den Container schiebt.
ASSETS=(
	inner.sh
	requirements.txt
	nginx-openfarmplanner.conf
	openfarmplanner.service
	mailfile.py
	show-mail.py
	update-hosts.sh
	start-daphne.sh
	ofp-manage.sh
)
BACKUP_ASSET="backup-in-ct.sh"

DEFAULT_CORES=2
DEFAULT_MEMORY=2048
DEFAULT_DISK=8
DEFAULT_STORAGE=""                # leer = automatisch (Rangliste in choose_storage)
DEFAULT_BRIDGE=""                 # leer = erste vmbrX aus /etc/network/interfaces
DEFAULT_ADMIN_EMAIL="admin@openfarmplanner.local"
INTERFACES_FILE="${OFP_INTERFACES_FILE:-/etc/network/interfaces}"

CORES="$DEFAULT_CORES"
MEMORY="$DEFAULT_MEMORY"
DISK="$DEFAULT_DISK"
STORAGE="$DEFAULT_STORAGE"
BRIDGE="$DEFAULT_BRIDGE"
CT_IP=""
CT_GW=""
APP_VERSION_ARG=""
ADMIN_EMAIL="$DEFAULT_ADMIN_EMAIL"
FORCE_ID=""
MODE="install"
FORCE="0"
ASSUME_YES="0"
LOG_LINES="80"
MAIL_LIMIT="5"
BACKUP_FILE=""

CTID=""
IP=""
STORAGE_CHOSEN=""
STORAGE_TYPE=""
INSTALLER_SHA=""

# ----------------------------------------------------------------- Farben
# VOR dem Log-Umleiten bewerten: hinter tee ist stdout nie mehr ein Terminal.
if [ -t 1 ]; then
	C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
	C_RED=$'\033[31m'; C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'
else
	C_RESET=""; C_BOLD=""; C_DIM=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""
fi

info() { printf '%s[i]%s %s\n' "$C_BLUE" "$C_RESET" "$*"; }
ok() { printf '%s[OK]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
err() { printf '%s[X]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
header() { printf '\n%s%s%s\n' "$C_BOLD" "$*" "$C_RESET"; }
die() { err "$*"; exit 1; }

# ----------------------------------------------------------------- Log + Trace
LOG_FILE="/tmp/openfarmplanner-install-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG_FILE") 2>&1
TEE_PID=$!

# WICHTIG (bekannte Grube): tee endet erst bei EOF auf seinem stdin – also die
# FDs ZUERST schließen und DANACH warten, sonst blockiert der EXIT-Trap ewig.
flush_log() {
	exec 1>&- 2>&- 2>/dev/null || true
	wait "$TEE_PID" 2>/dev/null || true
}
trap flush_log EXIT

usage() {
	cat <<EOF
${C_BOLD}OpenFarmPlanner – Proxmox-Installer${C_RESET}
Anbauplanung für Gemüsebaubetriebe und SoLaWi – lokal im LXC (Pflanzpläne, Anbaukalender,
Beete, Aufgaben, Saatgutbedarf, Ernten, Fruchtfolge).

${C_BOLD}Installation:${C_RESET}
  ${ONE_LINER}

${C_BOLD}Optionen:${C_RESET}
  --id <CTID>          Container-ID (Standard: nächste freie ID)
  --hostname <NAME>    Hostname (Standard: ${CT_HOSTNAME})
  --cores <N>          vCPU-Kerne (Standard: ${DEFAULT_CORES})
  --memory <MB>        RAM in MB (Standard: ${DEFAULT_MEMORY}; ab 4096 mit Typprüfung beim Build)
  --disk <GB>          Disk in GB (Standard: ${DEFAULT_DISK})
  --storage <NAME>     Storage für rootfs (Standard: automatisch – Thin-Pool vor dir-Storage)
  --bridge <NAME>      Netzwerk-Bridge (Standard: erste vmbrX)
  --ip <CIDR>          statische IP statt DHCP, z. B. 192.168.178.50/24
  --gateway <IP>       Gateway zur statischen IP (Standard: x.x.x.1)
  --app-version <REF>  OpenFarmPlanner-Version: Tag, Branch, Commit oder "latest"
                       (Standard: ${APP_REF})
  --admin-email <ADDR> Anmelde-E-Mail des Admin-Kontos (Standard: ${DEFAULT_ADMIN_EMAIL})
  --force              vorhandenen OpenFarmPlanner-Container ersetzen (löscht alle Daten)
  --yes                Rückfragen bejahen
  --update             Bestehende Installation aktualisieren
  --uninstall          Container löschen (fragt nach, es sei denn --yes)
  --status             Status, URL, Version, Zugangsdaten anzeigen
  --logs [N]           letzte N Log-Zeilen des Dienstes (Standard: ${LOG_LINES})
  --mail [N]           Aktivierungs-/Einladungs-Mails aus dem lokalen Ausgang (Standard: ${MAIL_LIMIT})
  --backup [DATEI]     Sicherung (DB, Medien, Mails, .env) auf den Host ziehen
  --help, -h           Diese Hilfe

${C_BOLD}Beispiele:${C_RESET}
  ${ONE_LINER} --id 214
  ${ONE_LINER} --memory 4096
  ${ONE_LINER} --update
  ${ONE_LINER} --update --app-version latest
  ${ONE_LINER} --status
  ${ONE_LINER} --logs 200
  ${ONE_LINER} --mail
  ${ONE_LINER} --backup
  OPENFARMPLANNER_TRACE=1 ${ONE_LINER}   # volles Trace: /tmp/openfarmplanner-trace.log

${C_BOLD}Nach der Installation:${C_RESET}
  Web-UI   http://<CONTAINER-IP>:${WEB_PORT}
  Admin    http://<CONTAINER-IP>:${WEB_PORT}/admin
  API-Doku http://<CONTAINER-IP>:${WEB_PORT}/api/docs
EOF
}

# ----------------------------------------------------------------- Argumente
# Grube (bekannt): `bash -c "$(wget -qLO - URL)" --id 214` belegt \$0 statt \$1.
# Daher: wenn \$0 mit '-' beginnt, ist es der erste Parameter.
if [[ "${0:-}" == -* ]]; then
	set -- "$0" "$@"
fi
# `bash -c "..." -- --update` belegt \$0 mit "--": der Trenner landet dann in \$1.
if [ "${1:-}" = "--" ]; then
	shift
fi

need_value() { [ -n "${2:-}" ] || die "Option $1 erwartet einen Wert."; }
is_uint() { [[ "${2:-}" =~ ^[0-9]+$ ]]; }

while [ $# -gt 0 ]; do
	case "$1" in
	--) shift ;;
	--id) need_value "$1" "${2:-}"; FORCE_ID="$2"; shift 2 ;;
	--hostname) need_value "$1" "${2:-}"; CT_HOSTNAME="$2"; shift 2 ;;
	--cores) need_value "$1" "${2:-}"; CORES="$2"; shift 2 ;;
	--memory) need_value "$1" "${2:-}"; MEMORY="$2"; shift 2 ;;
	--disk) need_value "$1" "${2:-}"; DISK="$2"; shift 2 ;;
	--storage) need_value "$1" "${2:-}"; STORAGE="$2"; shift 2 ;;
	--bridge) need_value "$1" "${2:-}"; BRIDGE="$2"; shift 2 ;;
	--ip) need_value "$1" "${2:-}"; CT_IP="$2"; shift 2 ;;
	--gateway) need_value "$1" "${2:-}"; CT_GW="$2"; shift 2 ;;
	--app-version) need_value "$1" "${2:-}"; APP_VERSION_ARG="$2"; shift 2 ;;
	--admin-email) need_value "$1" "${2:-}"; ADMIN_EMAIL="$2"; shift 2 ;;
	--force) FORCE="1"; shift ;;
	--yes | -y) ASSUME_YES="1"; shift ;;
	--update) MODE="update"; shift ;;
	--uninstall) MODE="uninstall"; shift ;;
	--status) MODE="status"; shift ;;
	--logs)
		MODE="logs"
		shift
		if is_uint "${1:-}" "${1:-}"; then LOG_LINES="$1"; shift; fi
		;;
	--mail)
		MODE="mail"
		shift
		if is_uint "${1:-}" "${1:-}"; then MAIL_LIMIT="$1"; shift; fi
		;;
	--backup)
		MODE="backup"
		shift
		if [ -n "${1:-}" ] && [[ "$1" != -* ]]; then BACKUP_FILE="$1"; shift; fi
		;;
	--help | -h) usage; exit 0 ;;
	*) err "Unbekannte Option: $1"; usage >&2; exit 1 ;;
	esac
done

# Werte prüfen (früh und mit klarer Meldung statt späterem pct-Fehler).
is_uint cores "$CORES" || die "--cores erwartet eine ganze Zahl (erhalten: '$CORES')."
is_uint memory "$MEMORY" || die "--memory erwartet eine ganze Zahl in MB (erhalten: '$MEMORY')."
is_uint disk "$DISK" || die "--disk erwartet eine ganze Zahl in GB (erhalten: '$DISK')."
[ "$CORES" -ge 1 ] || die "--cores muss mindestens 1 sein."
[ "$MEMORY" -ge 1024 ] || die "--memory muss mindestens 1024 MB sein (Frontend-Build)."
[ "$DISK" -ge 6 ] || die "--disk muss mindestens 6 GB sein."
if [ -n "$FORCE_ID" ]; then
	is_uint id "$FORCE_ID" && [ "$FORCE_ID" -ge 100 ] || die "--id erwartet eine Zahl ab 100 (erhalten: '$FORCE_ID')."
fi
[[ "$CT_HOSTNAME" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]] ||
	die "--hostname darf nur Kleinbuchstaben, Ziffern und Bindestriche enthalten (erhalten: '$CT_HOSTNAME')."
if [ -n "$CT_IP" ]; then
	[[ "$CT_IP" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/[0-9]{1,2}$ ]] || die "--ip erwartet CIDR, z. B. 192.168.178.50/24 (erhalten: '$CT_IP')."
fi
[[ "$ADMIN_EMAIL" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]] ||
	die "--admin-email erwartet eine E-Mail-Adresse (erhalten: '$ADMIN_EMAIL')."

if [ "${OPENFARMPLANNER_TRACE:-0}" = "1" ]; then
	TRACE_FILE="/tmp/openfarmplanner-trace.log"
	: >"$TRACE_FILE" 2>/dev/null || true
	exec {TRACE_FD}>>"$TRACE_FILE"
	BASH_XTRACEFD="$TRACE_FD"
	PS4='+ (${BASH_SOURCE##*/}:${LINENO}): ${FUNCNAME[0]:+${FUNCNAME[0]}(): }'
	set -x
fi

# ----------------------------------------------------------------- Fehlerkette
# Grube (bekannt): mit nur `set -e` feuert der ERR-Trap NICHT innerhalb von
# Funktionen → set -E (errtrace) ist Pflicht. Immer die ganze Kette drucken:
# Befehl, Aufrufer, Setup-Log im Container, journalctl, nginx, Installer-Log.
print_diagnostics() {
	local status=""
	err "--- pct status ---"
	if [ -n "$CTID" ] && pct status "$CTID" >/dev/null 2>&1; then
		status="$(pct status "$CTID" 2>/dev/null | awk '{print $2}')"
		err "Container $CTID: ${status:-unbekannt}"
		if [ "$status" = "running" ]; then
			err "--- Setup-Log im Container ($SETUP_LOG, letzte 60 Zeilen) ---"
			timeout 20 pct exec "$CTID" -- tail -n 60 "$SETUP_LOG" >&2 2>/dev/null || err "(Setup-Log nicht lesbar)"
			err "--- journalctl -u $SERVICE_NAME (letzte 40 Zeilen) ---"
			timeout 20 pct exec "$CTID" -- journalctl -u "$SERVICE_NAME" -n 40 --no-pager >&2 2>/dev/null || err "(journal nicht lesbar)"
			err "--- Tool-Logs apt/npm/build (letzte 15 Zeilen je Datei) ---"
			timeout 20 pct exec "$CTID" -- bash -c "for f in /var/log/openfarmplanner-*.log; do [ -s \"\$f\" ] && { echo \"## \$f\"; tail -n 15 \"\$f\"; }; done" >&2 2>/dev/null || true
		fi
	else
		err "(Container noch nicht angelegt oder ID unbekannt)"
	fi
	err "--- Installer-Log: $LOG_FILE ---"
}

on_error() {
	local code=$? line=$1 frame i=0
	trap - ERR
	err ""
	err "Abbruch: Exit-Code $code in Zeile $line."
	err "Befehl:  ${BASH_COMMAND}"
	while frame="$(caller "$i" 2>/dev/null)"; do
		err "Aufrufer: $frame"
		i=$((i + 1))
	done
	print_diagnostics
	err ""
	err "Nächste Schritte:"
	err "  1) Obige Logs prüfen – Setup-Log, journalctl und Tool-Logs zeigen die Ursache."
	if [ "$MODE" != "install" ] || [ "$FORCE" = "1" ]; then
		err "  2) Erneut versuchen:  ${ONE_LINER} --update${FORCE_ID:+ --id $FORCE_ID}"
	else
		err "  2) Erneut versuchen:  ${ONE_LINER}${FORCE_ID:+ --id $FORCE_ID} --force"
	fi
	err "  3) Volles Trace (jeder Befehl mit Exit-Code):"
	err "     OPENFARMPLANNER_TRACE=1 ${ONE_LINER}${FORCE_ID:+ --id $FORCE_ID}"
	err "     Trace: /tmp/openfarmplanner-trace.log (Host), /root/openfarmplanner-trace.log (Container)"
	err "  4) Log anzeigen:      ${ONE_LINER} --logs${FORCE_ID:+ --id $FORCE_ID}"
	exit "$code"
}
trap 'on_error $? $LINENO' ERR

# ----------------------------------------------------------------- Helfer
need_root() {
	[ "$(id -u)" -eq 0 ] || die "Dieses Skript muss als root auf dem Proxmox-Host ausgeführt werden."
}

need_cmd() {
	command -v "$1" >/dev/null 2>&1 || die "Benötigter Befehl fehlt: $1 (läuft das Skript auf dem Proxmox-Host?)"
}

confirm() {
	# confirm "Frage" → Exit 0 = ja. Ohne Terminal braucht es --yes.
	# /dev/tty kann als Gerät existieren, aber trotzdem nicht lesbar sein
	# (Container ohne Control-Terminal, ddentity: "Kein passendes Gerät") –
	# deshalb erst LESEN, dann auswerten. Ein Fehler beim Lesen ist ein
	# fehlendes Terminal, kein „nein“.
	local answer=""
	[ "$ASSUME_YES" = "1" ] && return 0
	if [ ! -r /dev/tty ]; then
		err "Kein Terminal für eine Rückfrage vorhanden – bitte '--yes' anhängen."
		return 1
	fi
	printf '%s [j/N]: ' "$1" >&2
	if ! IFS= read -r answer </dev/tty 2>/dev/null; then
		err ""
		err "Kein Terminal für eine Rückfrage vorhanden – bitte '--yes' anhängen."
		return 1
	fi
	[[ "$answer" =~ ^[JjYy]$ ]]
}

# Host-Architektur – Template-Arch MUSS zum Host passen (arm64-Grube).
host_arch() {
	local arch
	arch="$(dpkg --print-architecture 2>/dev/null || echo "")"
	case "$arch" in
	amd64 | arm64) echo "$arch" ;;
	"")
		case "$(uname -m)" in
		x86_64) echo amd64 ;;
		aarch64 | arm64) echo arm64 ;;
		*) echo amd64 ;;
		esac
		;;
	*) echo "$arch" ;;
	esac
}

# Nächste freie ID – CT- und VM-IDs teilen sich einen Nummernkreis.
find_free_id() {
	local used id
	used="$( { pct list 2>/dev/null | awk 'NR>1 {print $1}'; qm list 2>/dev/null | awk 'NR>1 {print $1}'; } | sort -u || true)"
	for id in $(seq 100 999999); do
		if ! grep -qx "$id" <<<"$used"; then
			echo "$id"
			return 0
		fi
	done
	return 1
}

ct_exists() { pct status "$1" >/dev/null 2>&1; }
ct_is_running() { [ "$(pct status "$1" 2>/dev/null | awk '{print $2}')" = "running" ]; }

# Container anhand des Namens finden. Grube (bekannt): die Spalten von
# `pct list` variieren (Lock-Spalte meist leer) → Name steht IMMER zuletzt.
# Fallback: hostname aus jeder CT-Config prüfen.
find_ct_id() {
	local line id name
	while read -r line; do
		[ -n "$line" ] || continue
		id="$(awk '{print $1}' <<<"$line")"
		name="$(awk '{print $NF}' <<<"$line")"
		if [ "$name" = "$CT_HOSTNAME" ] || [ "$name" = "$APP_ID" ]; then
			echo "$id"
			return 0
		fi
	done < <(pct list 2>/dev/null | tail -n +2 || true)
	while read -r id _; do
		if pct config "$id" 2>/dev/null | grep -qx "hostname: $CT_HOSTNAME"; then
			echo "$id"
			return 0
		fi
	done < <(pct list 2>/dev/null | tail -n +2 || true)
	return 1
}

# --id gewinnt, sonst Suche. Gibt die ID auf stdout zurück (für $(...)).
locate_ct() {
	if [ -n "$FORCE_ID" ]; then
		ct_exists "$FORCE_ID" || die "Container $FORCE_ID existiert nicht (pct list prüfen)."
		echo "$FORCE_ID"
		return 0
	fi
	find_ct_id || die "Kein OpenFarmPlanner-Container (Hostname '$CT_HOSTNAME') gefunden – bei abweichendem Namen --id setzen."
}

# Grube (bekannt): pct exec auf gestopptem CT → Exit 255. Verwaltungspfade
# starten einen gestoppten Container daher selbst.
ensure_ct_running() {
	local id="$1" i
	if ! ct_is_running "$id"; then
		info "Container $id ist gestoppt – starte ihn ..."
		pct start "$id"
		for i in $(seq 1 60); do
			sleep 1
			ct_is_running "$id" && break
		done
		ct_is_running "$id" || die "Container $id startet nicht (Timeout 60 s) – Diagnose: pct start $id"
		ok "Container $id läuft."
	fi
	return 0
}

# Grube (bekannt): pct exec Exit != 0 unter pipefail → || true IN die Substitution.
# Nur IPv4 – für die URL und den HTTP-Check vom Host.
ct_ip() {
	local ip
	ip="$(timeout 20 pct exec "$1" -- hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -n1 || true)"
	echo "$ip"
}

ct_memory() {
	local mem
	mem="$(pct config "$1" 2>/dev/null | awk '/^memory:/ {print $2}' || true)"
	echo "${mem:-$MEMORY}"
}

wait_ct_network() {
	local id="$1" i
	info "Warte auf Netz im Container (DHCP) ..."
	for i in $(seq 1 90); do
		if [ -n "$(ct_ip "$id")" ]; then
			ok "Container hat eine IPv4-Adresse."
			return 0
		fi
		sleep 1
	done
	return 1
}

# Nameserver des Hosts (erste zwei Nicht-Loopback) + öffentliche als Anker.
host_nameservers() {
	local ns
	ns="$(awk '/^nameserver/ && $2 !~ /^127\./ && $2 != "::1" {print $2}' /etc/resolv.conf 2>/dev/null | head -n 2 || true)"
	# shellcheck disable=SC2086  # Worttrennung ist hier gewollt
	printf '%s\n' $ns 1.1.1.1 8.8.8.8 | awk '!seen[$0]++' | head -n 3
}

dns_probe() {
	# DREI Erfolge in Folge verlangen: ein einzelner getent-Erfolg winkt
	# wackeligem DNS durch (Grube aus GitHub-Backup 1bc459b).
	local id="$1" i ok_count=0
	for i in 1 2 3; do
		if timeout 15 pct exec "$id" -- getent hosts deb.debian.org >/dev/null 2>&1; then
			ok_count=$((ok_count + 1))
		else
			ok_count=0
		fi
	done
	[ "$ok_count" -ge 3 ]
}

verify_ct_dns() {
	local id="$1" ns_list
	if dns_probe "$id"; then
		ok "DNS im Container funktioniert (3/3 Auflösungen)."
		return 0
	fi
	warn "DNS im Container ist defekt oder instabil – setze Fallback-Nameserver ..."
	ns_list="$(host_nameservers)"
	timeout 20 pct exec "$id" -- bash -c "printf '%s\n' $ns_list > /etc/resolv.conf; chmod 0644 /etc/resolv.conf" || true
	pct set "$id" --nameserver "$ns_list" 2>/dev/null || warn "pct set --nameserver fehlgeschlagen (fortgesetzt)."
	if dns_probe "$id"; then
		ok "DNS funktioniert jetzt (Nameserver: $(tr '\n' ' ' <<<"$ns_list"))."
		return 0
	fi
	err "DNS im Container funktioniert auch mit Fallback-Nameservern nicht."
	err "Diagnose:"
	timeout 20 pct exec "$id" -- cat /etc/resolv.conf >&2 2>/dev/null || true
	timeout 20 pct exec "$id" -- ip -4 addr show >&2 2>/dev/null || true
	timeout 20 pct exec "$id" -- ip -4 route show >&2 2>/dev/null || true
	die "Netzwerk/DNS im Container prüfen (DHCP, Bridge, Firewall des Hosts)."
}

# Template arch-korrekt wählen. OpenFarmPlanner braucht Python ≥ 3.12 → nur
# Debian 13. Live-Grube: Namen tragen Versions-Suffixe
# (debian-13-standard_13.6-1_amd64.tar.zst) und im Cache liegen oft amd64 UND
# arm64 → nach Host-Arch filtern, sonst unbootbarer Container bei Exit 0.
template_pattern() { echo "debian-13-standard[_0-9.-]*_${1}\.tar\.zst"; }

find_template() {
	local arch="$1" pattern name
	pattern="$(template_pattern "$arch")"
	# Grube (Live 2026-12-07): `pveam list` druckt ZWEI Spalten (NAME + SIZE).
	# `awk '{print $NF}'` lieferte „123.93MB" → pct create: "unable to parse
	# directory volume name 'vztmpl/123.93MB'". Der Dateiname wird deshalb
	# direkt per grep -oE extrahiert (Pattern ist auf den ganzen Namen geankert).
	# 1) lokaler Cache
	name="$(pveam list local 2>/dev/null | grep -oE "$pattern" | sort -rV | head -n1 || true)"
	if [ -n "$name" ]; then
		echo "cache:$name"
		return 0
	fi
	# 2) Katalog
	name="$(pveam available 2>/dev/null | grep -oE "$pattern" | sort -rV | head -n1 || true)"
	if [ -n "$name" ]; then
		echo "download:$name"
		return 0
	fi
	return 1
}

template_diagnosis() {
	err "Diagnose:"
	err "  Host-Architektur: $(uname -m) (Template-Arch: $1)"
	err "  pveam available | grep debian-13 :"
	pveam available 2>/dev/null | grep -i 'debian-13' | head -n 5 >&2 || true
	err "  pveam list local:"
	pveam list local 2>/dev/null | head -n 5 >&2 || true
	err "Bitte prüfen: pveam update; Storage 'local' mit Content 'vztmpl'?"
}

provide_template() {
	local arch="$1" where name
	# info/ok hier nach stderr: der Aufrufer hängt das Ergebnis an $(...) an, und
	# stdout-Inhalte würden in die Variable geraten (Grube aus früheren Lives).
	info "Suche Debian-13-Template für $ARCH ..." >&2
	pveam update >/dev/null 2>&1 || warn "pveam update fehlgeschlagen – fahre mit dem vorhandenen Katalog fort." >&2
	where="$(find_template "$arch" || true)"
	name="${where#*:}"
	if [ -z "$where" ]; then
		# 3) Not-Fallback: direkter Download aus dem Proxmox-Template-Repo
		name="debian-13-standard_${arch}.tar.zst"
		warn "Kein Debian-13-Template in pveam (Arch $arch) – versuche direkten Download von GitHub." >&2
		mkdir -p /var/lib/vz/template/cache 2>/dev/null || true
		if ! curl -fsSL --connect-timeout 15 --max-time 300 \
			"https://github.com/proxmox/container-templates/raw/master/${name}" \
			-o "/var/lib/vz/template/cache/${name}"; then
			err "Kein Debian-13-Template für $arch verfügbar (pveam und direkter Download fehlgeschlagen)."
			template_diagnosis "$arch"
			exit 1
		fi
		ok "Template direkt geladen: $name" >&2
		echo "$name"
		return 0
	fi
	if [ "${where%%:*}" = "download" ]; then
		info "Lade Template aus dem Katalog: $name" >&2
		if ! pveam download local "$name"; then
			err "pveam download local $name fehlgeschlagen."
			template_diagnosis "$arch"
			exit 1
		fi
		ok "Template geladen: $name" >&2
	else
		ok "Template bereits im Cache: $name" >&2
	fi
	echo "$name"
}

# ----------------------------------------------------------------- Storage-Wahl
# "Name Typ Verfügbar(GB)" aller AKTIVEN Storages mit rootfs-Content.
# `pvesm status`-Spalten variieren je nach PVE-Version (Bytes oder
# human-readable). Grube (Live 2026-12-07): neuere PVE schreibt "157.00 GiB"
# MIT Leerzeichen → Zahl und Einheit sind ZWEI Felder, dadurch verschiebt sich
# der Header-Spaltenindex ("Available" steht dann auf dem Used-Wert) und der
# Thin-Pool meldete "0.0 GB frei". Available ist IMMER die letzte Spalte →
# von hinten lesen: $(NF-1) + $NF, falls $NF eine Einheit ist.
storage_table() {
	local raw
	raw="$(pvesm status --content rootdir 2>/dev/null || true)"
	[ -n "$raw" ] || return 0
	awk '
		function to_gb(v,  u, n) {
			n = v + 0
			u = v
			gsub(/[0-9.,]/, "", u)
			u = toupper(u)
			if (u == "") return n / 1073741824      # klassische Ausgabe: Bytes
			if (u ~ /^K/) return n / 1048576
			if (u ~ /^M/) return n / 1024
			if (u ~ /^G/) return n
			if (u ~ /^T/) return n * 1024
			if (u ~ /^P/) return n * 1048576
			return n / 1073741824
		}
		NR == 1 { next }
		NF >= 3 && $3 == "active" {
			if ($NF ~ /^[KMGTPE]i?B?$/) v = $(NF - 1) $NF   # "157.00" + "GiB"
			else v = $NF                                     # "157.00GiB" oder Bytes
			printf "%s %s %.1f\n", $1, $2, to_gb(v)
		}
	' <<<"$raw"
}

# Gibt "Name|Typ|VerfügbarGB" des gewählten Storages zurück.
choose_storage() {
	local table="$1"
	if [ -n "$STORAGE" ]; then
		if awk -v w="$STORAGE" '$1 == w { print $1 "|" $2 "|" $3; found = 1 } END { exit !found }' <<<"$table"; then
			return 0
		fi
		err "Storage '$STORAGE' ist nicht aktiv oder unterstützt keine Container-Disks (Content 'rootdir')."
		err "Verfügbar sind:"
		if [ -n "$table" ]; then
			awk '{ printf "    %s (%s, %.1f GB frei)\n", $1, $2, $3 }' <<<"$table" >&2
		else
			err "    (keine – pvesm status prüfen)"
		fi
		return 1
	fi
	[ -n "$table" ] || return 1
	# Rangliste: 1 lvmthin · 2 zfspool · 3 lvm · 4 zfs · 5 dir (sonstige) ·
	# 6 dir "local" (Host-Root-Platte) · 7 sonst. Zu wenig Platz → hinten an.
	# Gleicher Rang: größter freier Platz gewinnt.
	awk -v need="$DISK" '
		function rank(name, type) {
			if (type == "lvmthin") return 1
			if (type == "zfspool") return 2
			if (type == "lvm") return 3
			if (type == "zfs") return 4
			if (type == "dir" && name != "local") return 5
			if (type == "dir") return 6
			return 7
		}
		{ r = rank($1, $2); if ($3 < need + 1) r += 100; printf "%d %.1f %s|%s|%s\n", r, -$3, $1, $2, $3 }
	' <<<"$table" | sort -k1,1n -k2,2n | awk 'NR == 1 { sub(/^[^ ]+ [^ ]+ /, ""); print }'
}

detect_bridge() {
	local b
	b="$(awk '/^auto[ \t]+vmbr[0-9]+/ { print $2; exit }' "$INTERFACES_FILE" 2>/dev/null || true)"
	[ -n "$b" ] || b="$(grep -o -E 'vmbr[0-9]+' "$INTERFACES_FILE" 2>/dev/null | head -n1 || true)"
	echo "${b:-vmbr0}"
}

# ----------------------------------------------------------------- GitHub
# Commit-SHA eines Refs (Installer-Repo oder Upstream) – best effort.
github_ref_sha() {
	local repo="$1" ref="$2" sha=""
	sha="$(curl -fsSL --max-time 15 "https://api.github.com/repos/${repo}/commits/${ref}" 2>/dev/null \
		| grep -o -E '"sha": *"[0-9a-f]{40}"' | head -n1 | grep -o -E '[0-9a-f]{40}' || true)"
	echo "$sha"
}

github_latest_tag() {
	curl -fsSL --max-time 15 "https://api.github.com/repos/${UPSTREAM_SLUG}/releases/latest" 2>/dev/null \
		| grep -o -E '"tag_name": *"[^"]+"' | head -n1 | sed -E 's/.*: *"([^"]*)"/\1/' || true
}

# Setzt APP_REF (Anzeige) und APP_COMMIT (Checkout). Ohne --app-version gelten
# die Pins oben. Schlägt die API fehl, löst git im Container den Ref selbst auf.
resolve_app_ref() {
	local ref="$APP_REF" sha=""
	[ -n "$APP_VERSION_ARG" ] || return 0
	ref="$APP_VERSION_ARG"
	if [ "$ref" = "latest" ]; then
		ref="$(github_latest_tag)"
		[ -n "$ref" ] || die "Konnte das neueste OpenFarmPlanner-Release nicht ermitteln (GitHub-API) – Tag direkt angeben, z. B. --app-version v1.340.2."
	fi
	if [ "$ref" = "$APP_REF" ]; then
		return 0
	fi
	APP_REF="$ref"
	if [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
		APP_COMMIT="$ref"
		return 0
	fi
	sha="$(github_ref_sha "$UPSTREAM_SLUG" "$ref")"
	APP_COMMIT="${sha:-$ref}"
}

# Installationsdateien aus diesem Repo laden. Gegen Raw-CDN-Lag gehärtet:
# 1) frisch mit Cache-Buster, 2)+3) gepinnt auf den Commit-SHA.
fetch_url_ok() {
	local url="$1" target="$2" tmp
	tmp="$(mktemp)"
	if curl -fsSL --connect-timeout 15 --max-time 90 "$url" -o "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
		case "$target" in
		*.sh) head -n1 "$tmp" | grep -q '^#!' || { rm -f "$tmp"; return 1; } ;;
		esac
		mv "$tmp" "$target"
		return 0
	fi
	rm -f "$tmp"
	return 1
}

fetch_assets() {
	local dir="$1" name base attempt url
	install -d -m 0700 "$dir"
	if [ -z "$INSTALLER_SHA" ]; then
		INSTALLER_SHA="$(github_ref_sha "$REPO_SLUG" "$BRANCH")"
		INSTALLER_SHA="${INSTALLER_SHA:-$BRANCH}"
	fi
	for name in "${ASSETS[@]}" "$BACKUP_ASSET"; do
		base="$REPO_RAW/$INSTALLER_SHA/deploy/$name"
		for attempt in 1 2 3; do
			url="$base"
			if [ "$attempt" = "1" ]; then url="${base}?cb=$(date +%s)-$$"; fi
			if fetch_url_ok "$url" "$dir/$name"; then break; fi
			if [ "$attempt" -lt 3 ]; then sleep 2; fi
		done
		if [ ! -s "$dir/$name" ]; then
			err "Download fehlgeschlagen: deploy/$name"
			err "URL: $base"
			err "Bitte Internet-/DNS-Verbindung des Proxmox-Hosts prüfen."
			return 1
		fi
	done
	ok "Installationsdateien geladen ($(( ${#ASSETS[@]} + 1 )) Dateien, Installer-Repo @ ${INSTALLER_SHA:0:12})."
}

push_assets() {
	local id="$1" dir="$2" name
	pct exec "$id" -- mkdir -p -m 0700 "$CT_ASSET_DIR"
	for name in "${ASSETS[@]}"; do
		pct push "$id" "$dir/$name" "$CT_ASSET_DIR/$name"
	done
	if [ "$MODE" = "backup" ]; then
		pct push "$id" "$dir/$BACKUP_ASSET" "$CT_ASSET_DIR/$BACKUP_ASSET"
	fi
}

run_inner() {
	local id="$1" mode="$2" mem="$3"
	pct exec "$id" -- env PORT="$WEB_PORT" BACKEND_PORT="$BACKEND_PORT" APP_COMMIT="$APP_COMMIT" \
		APP_VERSION="$APP_REF" APP_REPO="$UPSTREAM_GIT" MODE="$mode" ADMIN_EMAIL="$ADMIN_EMAIL" \
		MEMORY_MB="$mem" TRACE="${OPENFARMPLANNER_TRACE:-0}" LOG_FILE="$SETUP_LOG" \
		bash -c "set -o pipefail; bash $CT_ASSET_DIR/inner.sh 2>&1 | tee -a $SETUP_LOG"
}

http_code_in_ct() {
	# curl -w '%{http_code}' liefert bei Verbindungsfehler bereits 000 – kein zusätzliches || echo.
	timeout 25 pct exec "$1" -- curl -sL --max-time 15 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${WEB_PORT}$2" 2>/dev/null || true
}

http_code_host() {
	curl -sL --connect-timeout 5 --max-time 15 -o /dev/null -w '%{http_code}' "$1" 2>/dev/null || true
}

# Admin-Zugangsdaten aus dem Container (3 Zeilen url/login/password oder leer).
read_credentials() {
	timeout 20 pct exec "$1" -- cat "$CREDS_FILE" 2>/dev/null || true
}

print_credentials() {
	# print_credentials TEXT – Zugangsdaten aus den 3 Zeilen hübsch drucken.
	local login password
	login="$(sed -n 's/^login=//p' <<<"$1" | head -n1 || true)"
	password="$(sed -n 's/^password=//p' <<<"$1" | head -n1 || true)"
	if [ -n "$login" ] && [ -n "$password" ]; then
		printf '  %sAnmeldung%s      E-Mail %s · Passwort %s\n' "$C_BOLD" "$C_RESET" "$login" "$password"
		printf '  %s' "$C_DIM"
		printf 'Anmelden in der Web-UI mit dieser E-Mail (Login erfolgt per E-Mail, nicht Benutzername).%s\n' "$C_RESET"
		printf '  %s' "$C_DIM"
		printf 'Falls du das Passwort in der App geändert hast, gilt das neue. Django-Admin: %s/admin (Benutzer "admin").%s\n' "http://${IP:-<IP>}:${WEB_PORT}" "$C_RESET"
	else
		printf '  %sAnmeldung%s      kein Admin-Konto gespeichert – anlegen mit:%s\n' "$C_BOLD" "$C_RESET" "$C_RESET"
		printf '    pct exec %s -- ofp-manage createsuperuser\n' "${CTID:-<id>}"
	fi
}

installed_version() {
	timeout 20 pct exec "$1" -- cat "$CT_APP_DIR/UPSTREAM_VERSION" 2>/dev/null || true
}

# ----------------------------------------------------------------- Status
show_status() {
	local id svc="" ngx="" enabled="" health="" ver="" latest="" url=""
	header "OpenFarmPlanner – Status"
	id="$(locate_ct)"
	CTID="$id"
	if ! ct_is_running "$id"; then
		warn "Container $id ($CT_HOSTNAME) ist gestoppt – Start: pct start $id"
		pct config "$id" 2>/dev/null | grep -E '^(memory|cores|rootfs|onboot):' || true
		exit 0
	fi
	IP="$(ct_ip "$id")"
	svc="$(timeout 20 pct exec "$id" -- systemctl is-active "$SERVICE_NAME" 2>/dev/null || true)"
	ngx="$(timeout 20 pct exec "$id" -- systemctl is-active nginx 2>/dev/null || true)"
	enabled="$(timeout 20 pct exec "$id" -- systemctl is-enabled "$SERVICE_NAME" 2>/dev/null || true)"
	health="$(http_code_in_ct "$id" "/api/health/")"
	ver="$(installed_version "$id")"
	url="$(timeout 20 pct exec "$id" -- sed -n 's/^PUBLIC_FRONTEND_URL=//p' /run/openfarmplanner/hosts.env 2>/dev/null | head -n1 || true)"
	ok "Container:   $id ($CT_HOSTNAME) – läuft, $(ct_memory "$id") MB RAM"
	ok "Dienste:     $SERVICE_NAME.service ${svc:-unbekannt} (${enabled:-unbekannt}), nginx ${ngx:-unbekannt}"
	ok "API-Health:  HTTP ${health:-?} (erwartet 200)"
	if [ -n "$ver" ]; then
		ok "Version:     OpenFarmPlanner $(sed -n 's/^version=//p' <<<"$ver") (Commit $(sed -n 's/^commit=//p' <<<"$ver" | cut -c1-12))"
	fi
	latest="$(github_latest_tag)"
	if [ -n "$latest" ] && [ "$latest" != "$(sed -n 's/^version=//p' <<<"$ver")" ]; then
		info "Neuestes Upstream-Release: $latest – Update: ${ONE_LINER} --update --app-version $latest"
	fi
	ok "Web-UI:      ${url:-http://${IP:-<IP>}:${WEB_PORT}}"
	if [ -n "$IP" ]; then
		ok "Vom Host:    http://${IP}:${WEB_PORT}/ → HTTP $(http_code_host "http://${IP}:${WEB_PORT}/")"
	fi
	echo
	echo "${C_BOLD}Zugangsdaten${C_RESET}"
	print_credentials "$(read_credentials "$id")"
	echo
	echo "${C_BOLD}Mails im Ausgang${C_RESET}  ${ONE_LINER} --mail   (Aktivierungs-/Einladungslinks)"
	echo "${C_BOLD}Sicherung${C_RESET}        ${ONE_LINER} --backup"
}

do_logs() {
	local id
	header "OpenFarmPlanner – Logs (letzte $LOG_LINES Zeilen)"
	id="$(locate_ct)"
	CTID="$id"
	ensure_ct_running "$id"
	pct exec "$id" -- journalctl -u "$SERVICE_NAME" -n "$LOG_LINES" --no-pager
	echo
	info "Setup-Log (letzte 30 Zeilen):"
	pct exec "$id" -- tail -n 30 "$SETUP_LOG" 2>/dev/null || true
	echo
	info "Live verfolgen:  pct exec $id -- journalctl -u $SERVICE_NAME -f"
}

do_mail() {
	local id
	header "OpenFarmPlanner – Mails im lokalen Ausgang (neueste $MAIL_LIMIT)"
	id="$(locate_ct)"
	CTID="$id"
	ensure_ct_running "$id"
	info "Aktivierungs-, Einladungs- und Passwort-Mails landen im Container als Dateien"
	info "(kein Mailserver nötig). Links öffnen, um ein Konto zu aktivieren:"
	echo
	pct exec "$id" -- "$CT_APP_DIR/venv/bin/python" "$CT_APP_DIR/local/show-mail.py" --limit "$MAIL_LIMIT"
}

do_backup() {
	local id tmp ct_file target size
	header "OpenFarmPlanner – Sicherung"
	id="$(locate_ct)"
	CTID="$id"
	ensure_ct_running "$id"
	resolve_app_ref
	tmp="$(mktemp -d)"
	if ! fetch_assets "$tmp" || ! push_assets "$id" "$tmp"; then
		rm -rf "$tmp"
		die "Sicherungskript konnte nicht in den Container gebracht werden."
	fi
	ct_file="$(timeout 300 pct exec "$id" -- bash "$CT_ASSET_DIR/$BACKUP_ASSET" 2>/dev/null | tail -n1 || true)"
	rm -rf "$tmp"
	[ -n "$ct_file" ] || die "Sicherung im Container fehlgeschlagen (Details oben)."
	target="${BACKUP_FILE:-/root/$(basename "$ct_file")}"
	pct pull "$id" "$ct_file" "$target" || die "Sicherung konnte nicht auf den Host kopiert werden ($ct_file)."
	pct exec "$id" -- rm -f "$ct_file" >/dev/null 2>&1 || true
	chmod 600 "$target" 2>/dev/null || true
	# du darf niemals den Erfolg killen (unlesbares Ziel, Race) → Größe optional.
	size="$(du -h "$target" 2>/dev/null | cut -f1 || true)"
	ok "Sicherung erstellt: $target${size:+ ($size)}"
	ok "Inhalt: SQLite-DB, Medien, Mail-Ausgang, backend/.env, Zugangsdaten, Version"
	info "Rücksicherung: siehe README (Abschnitt Backup & Restore)."
}

# ----------------------------------------------------------------- Deinstallieren
do_uninstall() {
	local id
	header "OpenFarmPlanner – Deinstallieren"
	id="$(locate_ct)"
	CTID="$id"
	if ct_is_running "$id"; then
		warn "Alle Anbaupläne, Ernten und Fotos liegen im Container und gehen verloren."
		warn "Vorher sichern:  ${ONE_LINER} --backup"
	fi
	confirm "Container $id WIRKLICH löschen?" || { info "Abgebrochen – es wurde nichts verändert."; exit 0; }
	warn "Lösche Container $id (inkl. aller Daten) ..."
	pct stop "$id" >/dev/null 2>&1 || true
	pct destroy "$id" --purge 2>/dev/null || pct destroy "$id" || die "Container $id konnte nicht gelöscht werden – läuft er noch? pct status $id"
	ok "Container $id wurde gelöscht."
}

# ----------------------------------------------------------------- Update
do_update() {
	local id tmp mem
	header "OpenFarmPlanner – Update"
	id="$(locate_ct)"
	CTID="$id"
	ensure_ct_running "$id"
	verify_ct_dns "$id"
	resolve_app_ref
	info "Ziel-Version: OpenFarmPlanner $APP_REF (Commit ${APP_COMMIT:0:12})"
	tmp="$(mktemp -d)"
	if ! fetch_assets "$tmp"; then rm -rf "$tmp"; die "Installationsdateien nicht ladbar."; fi
	push_assets "$id" "$tmp"
	rm -rf "$tmp"
	mem="$(ct_memory "$id")"
	run_inner "$id" "update" "$mem"
	if ! verify_installation "$id"; then
		die "Die Verifikation ist fehlgeschlagen – Details siehe oben.
  Logs:   ${ONE_LINER} --logs
  Status: ${ONE_LINER} --status"
	fi
	header "Update abgeschlossen"
	summary_block "$id"
}

# ----------------------------------------------------------------- Verifikation
verify_installation() {
	local id="$1" code health ver
	header "Verifikation"
	if ! timeout 20 pct exec "$id" -- systemctl is-active --quiet "$SERVICE_NAME" >/dev/null 2>&1; then
		err "$SERVICE_NAME.service ist NICHT aktiv."
		timeout 20 pct exec "$id" -- systemctl status "$SERVICE_NAME" --no-pager -n 20 >&2 2>/dev/null || true
		return 1
	fi
	ok "Service läuft: $SERVICE_NAME.service ist aktiv ($(timeout 20 pct exec "$id" -- systemctl is-enabled "$SERVICE_NAME" 2>/dev/null || echo 'unbekannt'))"
	if ! timeout 20 pct exec "$id" -- systemctl is-active --quiet nginx >/dev/null 2>&1; then
		err "nginx ist NICHT aktiv."
		timeout 20 pct exec "$id" -- journalctl -u nginx -n 20 --no-pager >&2 2>/dev/null || true
		return 1
	fi
	ok "nginx ist aktiv."

	health="$(timeout 25 pct exec "$id" -- curl -sL --max-time 15 "http://127.0.0.1:${WEB_PORT}/api/health/" 2>/dev/null || true)"
	code="$(http_code_in_ct "$id" "/api/health/")"
	if [ "$code" = "200" ] && grep -q '"status": *"ready"' <<<"$health"; then
		ok "API /api/health → HTTP 200 $health"
	else
		err "API /api/health antwortet mit HTTP '${code}' (erwartet 200 + status ready): ${health:-leer}"
		return 1
	fi
	code="$(http_code_in_ct "$id" "/")"
	if [ "$code" = "200" ]; then
		ok "Web-UI antwortet im Container: http://127.0.0.1:${WEB_PORT}/ → HTTP 200"
	else
		err "Web-UI antwortet mit HTTP '${code}' (erwartet 200)."
		return 1
	fi

	# Login/Consent/Registrierung sind POSTs und brauchen ein Cookie, das der
	# Browser ueber http:// auch SPEICHERT. Upstream setzt bei DEBUG=False hart
	# Secure; nginx entfernt das Flag (proxy_cookie_flags). Hier pruefen, dass es
	# wirklich weg ist – sonst scheitert spaeter jeder POST still im Browser.
	local cookie_line
	cookie_line="$(timeout 25 pct exec "$id" -- curl -sS -D - -o /dev/null --max-time 15 \
		"http://127.0.0.1:${WEB_PORT}/api/auth/csrf/" 2>/dev/null | grep -i '^set-cookie: *csrftoken=' | head -n1 || true)"
	if [ -z "$cookie_line" ]; then
		err "Der CSRF-Cookie fehlt (GET /api/auth/csrf/ setzt keinen csrftoken)."
		return 1
	fi
	if grep -qi '; *secure' <<<"$cookie_line"; then
		err "Der CSRF-Cookie traegt noch das Secure-Flag – ueber http:// verwirft ihn der Browser,"
		err "jeder POST (Login, Registrierung, Consent) scheitert dann mit 'Anfrage fehlgeschlagen'."
		err "Betroffen: proxy_cookie_flags im nginx-Server-Block (/etc/nginx/sites-available/openfarmplanner)."
		err "Cookie: ${cookie_line}"
		return 1
	fi
	ok "CSRF-Cookie ohne Secure-Flag – Login/Consent funktionieren ueber http://"
	ver="$(installed_version "$id")"
	if [[ "$APP_COMMIT" =~ ^[0-9a-f]{40}$ ]]; then
		if [ "$(sed -n 's/^commit=//p' <<<"$ver")" = "$APP_COMMIT" ]; then
			ok "Version im Container: OpenFarmPlanner $APP_REF (Commit ${APP_COMMIT:0:12})"
		else
			warn "Version im Container: $(tr '\n' ' ' <<<"$ver") – erwartet Commit ${APP_COMMIT:0:12}"
		fi
	else
		info "Installierter Commit: $(sed -n 's/^commit=//p' <<<"$ver" | cut -c1-12) (angefordert: $APP_COMMIT)"
	fi
	if pct config "$id" 2>/dev/null | grep -qx "onboot: 1"; then
		ok "Autostart: Container startet beim Boot (onboot: 1)."
	else
		warn "onboot ist nicht gesetzt – der Container startet NICHT automatisch beim Boot."
	fi
	IP="$(ct_ip "$id")"
	if [ -n "$IP" ]; then
		code="$(http_code_host "http://${IP}:${WEB_PORT}/api/health/")"
		if [ "$code" = "200" ]; then
			ok "Aus dem LAN erreichbar: http://${IP}:${WEB_PORT} (vom Host geprüft → HTTP 200)"
		elif [ "$code" = "400" ]; then
			# 400 = der Container ANTWORTET, Django lehnt aber den Host-Header ab
			# (DisallowedHost) → ALLOWED_HOSTS kennt die LAN-IP nicht. Klassiker:
			# update-hosts.sh konnte die IP nicht ermitteln (leeres hosts.env).
			err "HTTP 400 vom Container – die App läuft, lehnt aber den Host-Header ab (Django DisallowedHost)."
			err "Betroffene Einstellung: ALLOWED_HOSTS in /run/openfarmplanner/hosts.env (Dienst-Neustart nötig)."
			err "--- hosts.env im Container ---"
			timeout 20 pct exec "$id" -- cat /run/openfarmplanner/hosts.env >&2 2>/dev/null || err "(nicht lesbar)"
			err "--- IP-Ermittlung im Container ---"
			err "hostname -I  → '$(timeout 20 pct exec "$id" -- hostname -I 2>/dev/null || true)'"
			err "ip -4 addr   → $(timeout 20 pct exec "$id" -- sh -c 'ip -4 -o addr show scope global 2>/dev/null | awk "{print \$4}"' 2>/dev/null || true)"
			err "--- Unit (Adressfamilien) ---"
			timeout 20 pct exec "$id" -- grep -h RestrictAddressFamilies /etc/systemd/system/openfarmplanner.service >&2 2>/dev/null || true
			err "Reparatur:  ${ONE_LINER} --update --id $id"
			err "Sofort:     pct exec $id -- systemctl restart openfarmplanner"
			return 1
		else
			err "Vom Host NICHT erreichbar: http://${IP}:${WEB_PORT}/api/health → HTTP '${code}'"
			err "Mögliche Ursachen: Firewall im Container (nft/iptables), PVE-Firewall auf der CT-NIC, falsche Bridge/IP."
			return 1
		fi
	else
		warn "Keine IPv4-Adresse ermittelbar – Erreichbarkeit vom Host nicht geprüft."
	fi
	return 0
}

summary_block() {
	local id="$1" creds
	creds="$(read_credentials "$id")"
	cat <<EOF
  ${C_BOLD}OpenFarmPlanner $APP_REF${C_RESET} läuft lokal auf deinem Proxmox-Host.

  ${C_BOLD}Container${C_RESET}     $id ($CT_HOSTNAME) · ${STORAGE_CHOSEN:-Storage laut pct config} · startet beim Boot (onboot)
  ${C_BOLD}IP-Adresse${C_RESET}    $IP
  ${C_BOLD}Web-UI${C_RESET}        http://$IP:$WEB_PORT
  ${C_BOLD}Django-Admin${C_RESET}  http://$IP:$WEB_PORT/admin
  ${C_BOLD}API-Doku${C_RESET}      http://$IP:$WEB_PORT/api/docs
  ${C_BOLD}Installer-Repo${C_RESET} $REPO_URL

  ${C_BOLD}Zugangsdaten${C_RESET}
EOF
	print_credentials "$creds"
	cat <<EOF

  ${C_BOLD}Im Container${C_RESET}
    systemctl status $SERVICE_NAME        # Django-Backend (Daphne, nur 127.0.0.1:$BACKEND_PORT)
    journalctl -u $SERVICE_NAME -f        # Logs live
    $CT_APP_DIR/source/backend/db.sqlite3 # SQLite-Datenbank (Sicherung: --backup)
    $CT_DATA_DIR                          # Mail-Ausgang + Notiz-Fotos

  ${C_BOLD}Erste Schritte${C_RESET}
    1) Web-UI öffnen, mit der E-Mail oben anmelden, Nutzungsbedingungen bestätigen
    2) Projekt anlegen → Standorte/Beete → Kulturen → Pflanzpläne
    3) Weitere Konten: in der App registrieren, dann Aktivierungslink über --mail öffnen

  ${C_BOLD}Update${C_RESET}        ${ONE_LINER} --update
  ${C_BOLD}Status${C_RESET}        ${ONE_LINER} --status
  ${C_BOLD}Logs${C_RESET}          ${ONE_LINER} --logs
  ${C_BOLD}Mails${C_RESET}         ${ONE_LINER} --mail
  ${C_BOLD}Sicherung${C_RESET}     ${ONE_LINER} --backup
  ${C_BOLD}Deinstallieren${C_RESET} ${ONE_LINER} --uninstall

  ${C_DIM}Log dieser Installation: $LOG_FILE${C_RESET}
EOF
}

# ----------------------------------------------------------------- Installation
do_install() {
	local arch template table choice net0 existing tmp
	header "OpenFarmPlanner – Installation"
	need_root
	for cmd in pct pveam pvesm wget curl timeout; do need_cmd "$cmd"; done
	info "Installer v$APP_VERSION_INSTALLER · Ziel: OpenFarmPlanner $APP_REF"

	# ID: --id gewinnt, sonst nächste freie ID (CT- und VM-Nummernkreis).
	if [ -n "$FORCE_ID" ]; then
		CTID="$FORCE_ID"
		if ct_exists "$CTID"; then
			local existing_name=""
			existing_name="$(pct config "$CTID" 2>/dev/null | awk '/^hostname:/ {print $2}' || true)"
			if [ "$FORCE" != "1" ]; then
				if [ "$existing_name" = "$CT_HOSTNAME" ]; then
					die "Container $CTID ist bereits OpenFarmPlanner.
  Aktualisieren:   ${ONE_LINER} --update --id $CTID
  Neu installieren (löscht alle Daten): ${ONE_LINER} --id $CTID --force"
				fi
				die "Die ID $CTID ist bereits belegt (Container '$existing_name') – andere --id wählen."
			fi
		elif command -v qm >/dev/null 2>&1 && qm status "$CTID" >/dev/null 2>&1; then
			die "Die ID $CTID gehört zu einer VM – andere --id wählen."
		fi
	else
		CTID="$(find_free_id)" || die "Keine freie Container-ID ab 100 gefunden."
		existing="$(find_ct_id || true)"
		if [ -n "$existing" ]; then
			if [ "$FORCE" = "1" ]; then
				# --force ohne --id: den VORHANDENEN Container ersetzen, keinen zweiten anlegen.
				CTID="$existing"
				info "--force: vorhandener OpenFarmPlanner-Container $CTID wird ersetzt."
			else
				die "Es gibt bereits einen OpenFarmPlanner-Container (ID $existing).
  Aktualisieren:   ${ONE_LINER} --update --id $existing
  Neu installieren (löscht alle Daten): ${ONE_LINER} --force
  Zweiter Container:                    ${ONE_LINER} --id <freie-ID>"
			fi
		else
			info "Nächste freie ID: $CTID"
		fi
	fi

	# Bestehenden Container nur auf ausdrücklichen Wunsch ersetzen.
	if ct_exists "$CTID"; then
		[ "$FORCE" = "1" ] || die "Container $CTID existiert bereits – mit --force ersetzen."
		warn "Container $CTID wird gemäß --force gelöscht und neu angelegt – alle Daten gehen verloren."
		confirm "Container $CTID löschen und OpenFarmPlanner neu installieren?" || { info "Abgebrochen – es wurde nichts verändert."; exit 0; }
		pct stop "$CTID" >/dev/null 2>&1 || true
		pct destroy "$CTID" --purge 2>/dev/null || pct destroy "$CTID" || die "Container $CTID konnte nicht gelöscht werden."
		ok "Alter Container $CTID entfernt."
	fi

	resolve_app_ref
	[ -z "$APP_VERSION_ARG" ] || info "OpenFarmPlanner-Version: $APP_REF (Commit ${APP_COMMIT:0:12})"

	ARCH="$(host_arch)"
	template="$(provide_template "$ARCH")"
	ok "Template: $template"

	# Storage: Thin-Pool bevorzugt, dir-Storages (Host-Root-Platte) nur als letzte Wahl.
	table="$(storage_table)"
	choice="$(choose_storage "$table" || true)"
	if [ -z "$choice" ] && [ -n "$STORAGE" ]; then
		die "Storage '$STORAGE' kann nicht verwendet werden (siehe Liste oben) – --storage weglassen für automatische Wahl."
	fi
	if [ -z "$choice" ]; then
		STORAGE_CHOSEN="local-lvm"
		STORAGE_TYPE=""
		warn "Kein aktiver Storage mit Container-Content ermittelbar – verwende $STORAGE_CHOSEN (bitte prüfen: pvesm status)."
	else
		STORAGE_CHOSEN="${choice%%|*}"
		STORAGE_TYPE="$(cut -d'|' -f2 <<<"$choice")"
	fi
	case "$STORAGE_TYPE" in
	lvmthin | zfspool) ok "Storage: $STORAGE_CHOSEN ($STORAGE_TYPE – Thin-Pool, $(cut -d'|' -f3 <<<"$choice") GB frei)" ;;
	dir) warn "Storage: $STORAGE_CHOSEN (dir, $(cut -d'|' -f3 <<<"$choice") GB frei) – KEIN Thin-Pool vorhanden, der Container landet auf einem Verzeichnis-Storage." ;;
	"") ;;
	*) ok "Storage: $STORAGE_CHOSEN ($STORAGE_TYPE, $(cut -d'|' -f3 <<<"$choice") GB frei)" ;;
	esac

	[ -n "$BRIDGE" ] || BRIDGE="$(detect_bridge)"
	net0="name=eth0,bridge=${BRIDGE},ip=dhcp"
	if [ -n "$CT_IP" ]; then
		[ -n "$CT_GW" ] || CT_GW="$(awk -F. '{ print $1"."$2"."$3".1" }' <<<"${CT_IP%%/*}")"
		net0="name=eth0,bridge=${BRIDGE},ip=${CT_IP},gw=${CT_GW}"
		info "Statische IP: ${CT_IP} (Gateway ${CT_GW})"
	fi

	info "Erstelle Container $CTID ($CT_HOSTNAME, ${CORES} vCPU, ${MEMORY} MB RAM, ${DISK} GB auf $STORAGE_CHOSEN, Bridge $BRIDGE) ..."
	# pct create kennt KEIN --disk: die Root-Disk heißt --rootfs <storage>:<GB>.
	pct create "$CTID" "local:vztmpl/$template" \
		--hostname "$CT_HOSTNAME" \
		--cores "$CORES" \
		--memory "$MEMORY" \
		--rootfs "${STORAGE_CHOSEN}:${DISK}" \
		--net0 "$net0" \
		--onboot 1 \
		--features nesting=1 \
		--unprivileged 1 \
		--description "$APP_TITLE (openfarmplanner.org, Django + React) · Web-UI: http://<CT-IP>:${WEB_PORT} · Update: ${ONE_LINER} --update --id $CTID" \
		--start 1

	# pct create --start liefert Exit 0, auch wenn der Spawn scheitert → Status prüfen.
	local i status
	for i in $(seq 1 15); do
		sleep 1
		ct_is_running "$CTID" && break
	done
	if ! ct_is_running "$CTID"; then
		# `pct status` liefert bei unbekannter ID Exit 1 → unter set -e würde der
		# ERR-Trap vor den eigentlichen Diagnosezeilen zuschlagen. Fehler schlucken.
		status="$(pct status "$CTID" 2>/dev/null | awk '{print $2}' || true)"
		err "Container $CTID läuft nicht nach dem Anlegen (Status: ${status:-unbekannt})."
		err "Häufige Ursache: Template-Architektur passt nicht zum Host (Template $template, Host $(uname -m), erwartet $ARCH)."
		err "Diagnose: pct start $CTID; pveam list local"
		die "Aufräumen: ${ONE_LINER} --uninstall --id $CTID --yes"
	fi
	ok "Container $CTID läuft."

	wait_ct_network "$CTID" || die "Container $CTID bekommt keine IPv4-Adresse (DHCP-Timeout 90 s) – Bridge/IP prüfen.
  Aufräumen: ${ONE_LINER} --uninstall --id $CTID --yes"
	IP="$(ct_ip "$CTID")"
	ok "Container-IP: $IP"
	verify_ct_dns "$CTID"

	tmp="$(mktemp -d)"
	if ! fetch_assets "$tmp"; then rm -rf "$tmp"; die "Installationsdateien nicht ladbar."; fi
	push_assets "$CTID" "$tmp"
	rm -rf "$tmp"
	run_inner "$CTID" "install" "$MEMORY"

	if ! verify_installation "$CTID"; then
		die "Die Verifikation ist fehlgeschlagen – Details siehe oben.
  Logs:   ${ONE_LINER} --logs --id $CTID
  Update/Reparatur: ${ONE_LINER} --update --id $CTID"
	fi

	header "Installation abgeschlossen"
	summary_block "$CTID"
	ok "Alle Verifikationen grün."
}

# ----------------------------------------------------------------- Hauptprogramm
case "$MODE" in
install) do_install ;;
update) need_root; for cmd in pct curl timeout; do need_cmd "$cmd"; done; do_update ;;
uninstall) need_root; need_cmd pct; do_uninstall ;;
status) need_root; for cmd in pct curl; do need_cmd "$cmd"; done; show_status ;;
logs) need_root; need_cmd pct; do_logs ;;
mail) need_root; need_cmd pct; do_mail ;;
backup) need_root; for cmd in pct curl timeout; do need_cmd "$cmd"; done; do_backup ;;
esac
