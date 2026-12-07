#!/bin/bash
# =============================================================================
#  OpenFarmPlannerServer – Mock-Harness für install/openfarmplanner.sh
#
#  Führt den Host-Installer in einem User-Namespace (EUID 0, ohne echtes root)
#  mit gefälschten Proxmox-/Netzwerk-Befehlen aus. Kein echter Container, kein
#  Netzwerkzugriff – geprüft werden Ablauf, Argumente und Ausgaben.
#
#  Nutzung:  bash test/run-harness.sh        (KEEP=1 lässt das Arbeitsverzeichnis)
# =============================================================================
set -Eeuo pipefail

# Der Installer verlangt root (Proxmox-Host). Im User-Namespace wird der User
# auf root abgebildet – so läuft der Harness ohne echtes sudo.
if [ "$(id -u)" -ne 0 ]; then
	exec unshare -rm bash "$0" "$@"
fi

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
INSTALLER="$REPO/install/openfarmplanner.sh"
WORK="$(mktemp -d)"
MOCKBIN="$WORK/bin"
CALLS="$WORK/calls.log"
STATE="$WORK/state"
FIX="$WORK/fixtures"
OUT="$WORK/output.log"
: >"$CALLS"
mkdir -p "$MOCKBIN" "$STATE" "$FIX"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
cleanup() {
	if [ "${KEEP:-0}" = "1" ]; then echo "WORK=$WORK"; return; fi
	rm -rf "$WORK"
}
trap cleanup EXIT

# ----------------------------------------------------------------- Fixtures
for f in inner.sh requirements.txt nginx-openfarmplanner.conf openfarmplanner.service \
	mailfile.py show-mail.py update-hosts.sh start-daphne.sh ofp-manage.sh backup-in-ct.sh; do
	printf '#!/bin/bash\n# fixture %s\n' "$f" >"$FIX/$f"
done
printf 'pdm-lock-content-hash: "sha256:0000"\n' >"$FIX/requirements.txt"
cat >"$STATE/pctlist" <<'EOF'
VMID Status  Name
100  running other-container
101  stopped gardener
EOF

# ----------------------------------------------------------------- Mocks
cat >"$MOCKBIN/pct" <<'MOCK'
#!/bin/bash
echo "pct $*" >>"$MOCK_CALLS"
state="${MOCK_STATE:?}"
exists() { [ "$1" = "100" ] || [ "$1" = "101" ] || grep -qx "$1" "$state/created" 2>/dev/null; }
running() { grep -qx "$1" "$state/started" 2>/dev/null; }
case "$1" in
list) cat "$state/pctlist" ;;
status)
	id="$2"
	exists "$id" || { echo "CT $id does not exist" >&2; exit 1; }
	if running "$id"; then echo "status: running"; else echo "status: stopped"; fi
	;;
create)
	id="$2"
	echo "Creating CT $id ..."
	if [ "${FAIL_SPAWN:-0}" = "1" ]; then echo "sync_wait: Failed to spawn" >&2; exit 0; fi
	echo "$id" >>"$state/created"
	echo "$id" >>"$state/started"
	;;
start) echo "$2" >>"$state/started" ;;
stop | destroy)
	if [ -f "$state/started" ]; then
		grep -vx "$2" "$state/started" >"$state/s.tmp" 2>/dev/null || true
		mv "$state/s.tmp" "$state/started" 2>/dev/null || true
	fi
	;;
config)
	id="$2"
	# Name aus der pctlist-Fixture (letzte Spalte) – sonst würde die Suche
	# über pct config JEDEN Container als OpenFarmPlanner erkennen.
	name="$(awk -v i="$id" '$1 == i {print $NF}' "$state/pctlist")"
	echo "hostname: ${name:-${MOCK_CT_NAME:-openfarmplanner}}"
	echo "memory: ${MOCK_MEM:-2048}"
	echo "cores: 2"
	echo "onboot: 1"
	echo "rootfs: local-lvm:8"
	;;
push) ;;
exec)
	shift 2
	while [ "${1:-}" = "--" ]; do shift; done
	if [[ " $* " == *"inner.sh"* ]]; then echo "INNER-RUN $*" >>"$MOCK_CALLS"; exit 0; fi
	if [[ " $* " == *"backup-in-ct.sh"* ]]; then echo "/tmp/openfarmplanner-backup-20260101-000000.tar.gz"; exit 0; fi
	case "$1" in
	hostname)
		if [ "${MOCK_IP+x}" = x ] && [ -z "$MOCK_IP" ]; then exit 0; fi
		echo "${MOCK_IP-10.0.0.55} 172.17.0.1" ;;
	systemctl)
		shift
		while [ "${1:-}" = "--" ]; do shift; done
		if [ "${1:-}" = "is-active" ]; then
			if [ "${2:-}" = "--quiet" ]; then exit "${MOCK_SVC_FAIL:-0}"; fi
			echo "${MOCK_SVC_STATE:-active}"
		fi
		[ "${1:-}" = "is-enabled" ] && echo "${MOCK_SVC_ENABLED:-enabled}"
		exit 0
		;;
	getent) exit "${MOCK_DNS_FAIL:-0}" ;;
	curl)
		shift
		# -o Ziel parsen: /dev/null → Code ausgeben, kein -o → Body, sonst Code in Datei.
		out=""
		prev=""
		for a in "$@"; do
			if [ "$prev" = "-o" ]; then out="$a"; prev=""; continue; fi
			case "$a" in
			-o) prev="-o" ;;
			esac
		done
		if [[ " $* " == *"/api/auth/csrf"* ]]; then
			# Cookie-Check: MOCK_CSRF_COOKIE steuert Secure-Flag/Fehlen.
			if [ -n "${MOCK_CSRF_COOKIE+x}" ] && [ -z "$MOCK_CSRF_COOKIE" ]; then
				printf 'HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n'
			else
				printf 'HTTP/1.1 200 OK\r\nSet-Cookie: %s\r\n\r\n' \
					"${MOCK_CSRF_COOKIE:-csrftoken=abc123; Path=/; SameSite=Lax}"
			fi
			exit 0
		fi
		if [[ " $* " == *"/api/health"* ]]; then
			if [ "$out" = "/dev/null" ]; then
				echo "${MOCK_HEALTH_CODE:-200}"
			elif [ -z "$out" ]; then
				echo "${MOCK_HEALTH_BODY:-{\"status\": \"ready\"}}"
			else
				printf '%s' "${MOCK_HEALTH_CODE:-200}" >"$out"
			fi
			exit 0
		fi
		echo "200"
		;;
	journalctl) echo "(mock journal)" ;;
	cat)
		# 400-Diagnose liest /run/openfarmplanner/hosts.env; sonst Version.
		case "$*" in
		*hosts.env*) printf '%s\n' "${MOCK_HOSTS_ENV:-ALLOWED_HOSTS=openfarmplanner,localhost,127.0.0.1}" ;;
		*) echo "version=v1.340.2"; echo "commit=76f85208e3847e3f6120b9dfbeb6b26ec740be3f" ;;
		esac
		;;
	grep)
		# 400-Diagnose: RestrictAddressFamilies aus der Unit zeigen.
		echo "RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX ${MOCK_AF_NETLINK:-AF_NETLINK}"
		;;
	sed) echo "${MOCK_URL:-http://10.0.0.55:8780}" ;;
	*) ;;
	esac
	exit 0
	;;
pull)
		# pct pull <id> <ct-datei> <ziel> – Ziel ist $4 (nicht $3, Grube).
		# Kein /root-Ziel im Harness: als root-Namespace mapped würde das
		# Schreiben nach /root an der echten Root-Permission scheitern.
		tgt="$4"
		case "$tgt" in /root/*) tgt="$MOCK_STATE/$(basename "$tgt")" ;; esac
		: >"$tgt"
		;;
*) exit 0 ;;
esac
MOCK
chmod +x "$MOCKBIN/pct"

cat >"$MOCKBIN/qm" <<'MOCK'
#!/bin/bash
echo "qm $*" >>"$MOCK_CALLS"
case "${1:-}" in
list) printf 'VMID Status Name\n100 running other\n' ;;
status) exit 1 ;;   # keine VMs vorhanden
esac
exit 0
MOCK
chmod +x "$MOCKBIN/qm"

cat >"$MOCKBIN/pveam" <<'MOCK'
#!/bin/bash
echo "pveam $*" >>"$MOCK_CALLS"
case "${1:-}" in
list)
	# REALISTISCH wie PVE 9: ZWEI Spalten (NAME + SIZE) mit Leerzeichen.
	# Vorher hatte der Mock nur eine Spalte → der Live-Bug „pct create
	# local:vztmpl/123.93MB" blieb im Harness unsichtbar.
	# Absichtlich arm64 mit höherer Version zuerst: der Installer MUSS nach Host-Arch filtern.
	printf '%s\n' \
		"local:vztmpl/debian-13-standard_13.9-1_arm64.tar.zst    123.93MB" \
		"local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst    121.20MB"
	;;
available)
	echo "debian-13-standard_13.9-1_arm64.tar.zst 2026-01-01"
	echo "debian-13-standard_13.6-1_amd64.tar.zst 2025-06-01"
	;;
download) ;;
update) ;;
esac
exit 0
MOCK
chmod +x "$MOCKBIN/pveam"

cat >"$MOCKBIN/pvesm" <<'MOCK'
#!/bin/bash
echo "pvesm $*" >>"$MOCK_CALLS"
# Spalten: Name Type Status Total Used Available (Bytes) – klassisches PVE-Format.
cat <<'EOF'
Name              Type     Status     Total            Used       Available
local             dir      active     100.00 GiB       10.00 GiB   90.00 GiB
local-lvm         lvmthin  active     157.00 GiB        0.00 GiB  157.00 GiB
data-dir          dir      active     500.00 GiB      100.00 GiB  400.00 GiB
EOF
exit 0
MOCK
chmod +x "$MOCKBIN/pvesm"

cat >"$MOCKBIN/curl" <<'MOCK'
#!/bin/bash
echo "curl $*" >>"$MOCK_CALLS"
url=""
out=""
prev=""
for a in "$@"; do
	if [ "$prev" = "-o" ]; then out="$a"; prev=""; continue; fi
	case "$a" in
	-o) prev="-o" ;;
	http* | https*) url="$a" ;;
	esac
done
case "$url" in
*api.github.com/repos/HatchetMan111/OpenFarmPlannerServer/commits*)
	printf '{"sha": "0123456789abcdef0123456789abcdef01234567"}\n' ;;
*api.github.com/repos/OpenFarmPlanner/planner/releases/latest*)
	printf '{"tag_name": "v9.9.9"}\n' ;;
*raw.githubusercontent.com*deploy/*)
	name="${url##*/}"
	name="${name%%\?*}"
	if [ -n "$out" ]; then cp "$MOCK_FIX/$name" "$out"; else cat "$MOCK_FIX/$name"; fi ;;
*10.0.0.55:8780* | *127.0.0.1:8780*)
	# Vom HOST geprüfter Zugriff (echter curl-Mock). MOCK_HOST_CODE trennt das
	# vom In-Container-Check (pct-Mock) – so lässt sich der Live-Fall
	# „innen 200, außen 400 DisallowedHost" nachstellen.
	if [ "$out" = "/dev/null" ] || [ -z "$out" ]; then
		printf '%s\n' "${MOCK_HOST_CODE:-200}"
	else
		printf '%s' "${MOCK_HEALTH_CODE:-200}" >"$out"
	fi ;;
*) printf '000\n' ;;
esac
exit "${MOCK_CURL_FAIL:-0}"
MOCK
chmod +x "$MOCKBIN/curl"

cat >"$MOCKBIN/wget" <<'MOCK'
#!/bin/bash
echo "wget $*" >>"$MOCK_CALLS"
exit 0
MOCK
chmod +x "$MOCKBIN/wget"

# timeout: führt den Rest direkt aus (ohne echtes timeout)
cat >"$MOCKBIN/timeout" <<'MOCK'
#!/bin/bash
shift
exec "$@"
MOCK
chmod +x "$MOCKBIN/timeout"

# ----------------------------------------------------------------- Runner
RC=0
CASE_OK=0
run_installer() {
	# run_installer <erwarteter Exit> <argumente...>  → setzt RC
	local expect="$1"
	shift
	: >"$OUT"
	set +e
	(
		export MOCK_STATE="$STATE" MOCK_CALLS="$CALLS" MOCK_FIX="$FIX"
		export MOCK_CT_NAME="${MOCK_CT_NAME:-openfarmplanner}"
		export PATH="$MOCKBIN:/usr/bin:/bin"
		export HOME="$WORK"
		# Optionale Lever aus der Aufrufer-Umgebung exportieren (Prefix-Zuweisungen
		# wie MOCK_IP="" run_installer ... sind hier bereits sichtbar).
		for v in MOCK_IP MOCK_MEM MOCK_SVC_FAIL MOCK_SVC_STATE MOCK_DNS_FAIL \
			MOCK_HEALTH_CODE MOCK_HEALTH_BODY MOCK_HOST_CODE MOCK_CSRF_COOKIE MOCK_URL FAIL_SPAWN MOCK_CURL_FAIL; do
			if [ -n "${!v+x}" ]; then export "$v"; fi
		done
		# Grube: im User-Namespace existiert /dev/tty, ist aber nicht bedienbar –
		# `read </dev/tty` kann dort zufällig vom TTY der aufrufenden Shell
		# abhängen. setsid trennt den Installer vom Control-Terminal, damit
		# „kein Terminal vorhanden" deterministisch eintritt (sonst wartet der
		# Harness still auf eine Eingabe).
		if command -v setsid >/dev/null 2>&1; then
			exec setsid -w bash "$INSTALLER" "$@"
		fi
		exec bash "$INSTALLER" "$@"
	) >"$OUT" 2>&1
	RC=$?
	set -e
	{ echo "===== $* (Exit $RC, erwartet $expect) ====="; cat "$OUT"; } >>"$WORK/all-outputs.log" 2>/dev/null || true
	# Immer 0 zurückgeben: der Aufrufer prüft CASE_OK (sonst killt set -e den Harness).
	if [ "$RC" = "$expect" ]; then CASE_OK=1; else CASE_OK=0; fi
	return 0
}

reset_state() {
	rm -f "$STATE/created" "$STATE/started"
	: >"$CALLS"
	: >"$OUT"
}

set_ct_name() {
	# pctlist-Fixture umschreiben: 101 heißt danach $1 (Modi suchen per Hostname).
	awk -v n="$1" 'NR==1 {print; next} $1=="101" {sub(/[^ ]+$/, n); print; next} {print}' \
		"$STATE/pctlist" >"$STATE/pctlist.new"
	mv "$STATE/pctlist.new" "$STATE/pctlist"
}

has_out() { if grep -qF -- "$1" "$OUT"; then CASE_OK=1; else CASE_OK=0; fi; }
no_out() { if ! grep -qF -- "$1" "$OUT"; then CASE_OK=1; else CASE_OK=0; fi; }
has_calls() { if grep -qF -- "$1" "$CALLS"; then CASE_OK=1; else CASE_OK=0; fi; }
no_calls() { if ! grep -qF -- "$1" "$CALLS"; then CASE_OK=1; else CASE_OK=0; fi; }
t() { if [ "$CASE_OK" = 1 ]; then ok "$1"; else bad "$1"; fi; }

printf '\n== OpenFarmPlanner-Installer Mock-Harness ==\n'

# --- Argumente ---------------------------------------------------------------
printf '\n-- Argumente --\n'
run_installer 0 --help; t "--help zeigt Einzeiler und Optionen (Exit 0)"
has_out "raw.githubusercontent.com/HatchetMan111/OpenFarmPlannerServer/main/install/openfarmplanner.sh"; t "Einzeiler im Hilfetext"
run_installer 1 --quatsch; t "unbekannte Option → Exit 1"
has_out "Unbekannte Option"; t "unbekannte Option wird benannt"
run_installer 1 --cores; t "--cores ohne Wert → Exit 1"
run_installer 1 --cores 0; t "--cores 0 → Exit 1"
run_installer 1 --memory 512; t "--memory 512 → Exit 1 (min. 1024 für Build)"
run_installer 1 --disk 4; t "--disk 4 → Exit 1 (min. 6 GB)"
run_installer 1 --id 50; t "--id 50 → Exit 1 (IDs ab 100)"
run_installer 1 --ip 192.168.178.5; t "--ip ohne CIDR → Exit 1"
run_installer 1 --admin-email kein-mail; t "kaputte --admin-email → Exit 1"
run_installer 1 --hostname OpenFarm; t "--hostname mit Großbuchstaben → Exit 1"
run_installer 0 -- --help; t "Trenner '--' vor --help funktioniert"
has_out "OpenFarmPlanner – Proxmox-Installer"; t "--help-Ausgabe nach Trenner"

# --- Installation ------------------------------------------------------------
printf '\n-- Installation --\n'
reset_state
run_installer 0; t "Installation läuft durch (Exit 0)"
cp "$OUT" "$WORK/install-debug.out" 2>/dev/null || true
has_calls "pct create 102 "; t "nächste freie ID 102 (100/101 belegt)"
has_calls "--rootfs local-lvm:8"; t "rootfs auf dem Thin-Pool local-lvm"
has_calls "local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"; t "Template nach Host-Arch gefiltert (amd64)"
has_out "157"; t "Thin-Pool-Größe korrekt geparst (157 GB statt 0.0 – pvesm 2-Token-Grube)"
no_out "Thin-Pool, 0"; t "Thin-Pool meldet NICHT 0 GB frei"
no_out "123.93MB"; t "Template-Name enthält KEINE Größenangabe (pveam 2-Spalten-Grube)"
has_out "Storage: local-lvm"; t "Storage-Wahl nennt local-lvm"
no_calls "arm64"; t "arm64-Template wird NICHT verwendet"
has_calls "--onboot 1"; t "onboot=1 gesetzt"
has_calls "--features nesting=1"; t "nesting=1 gesetzt"
has_calls "--unprivileged 1"; t "unprivileged=1 gesetzt"
has_calls "APP_COMMIT=76f85208e3847e3f6120b9dfbeb6b26ec740be3f"; t "inner.sh mit gepinntem Commit"
has_out "Alle Verifikationen grün."; t "Verifikation grün"
has_out "http://10.0.0.55:8780"; t "Summary mit Web-UI-URL"
has_out "Anmeldung"; t "Summary mit Zugangsdaten"
has_out "--uninstall"; t "Summary mit Deinstall-Hinweis"

reset_state
run_installer 0 --storage data-dir; t "--storage data-dir (dir) möglich"
has_calls "--rootfs data-dir:8"; t "dir-Storage wird verwendet"
reset_state
run_installer 1 --storage gibtsnicht; t "unbekanntes --storage → Exit 1"
has_out "local-lvm"; t "verfügbare Storages werden gelistet"
reset_state
run_installer 0 --force --yes --id 101; t "--force ersetzt vorhandenen Container"
has_calls "pct destroy 101"; t "alter Container wird gelöscht"
has_calls "pct create 101 "; t "Container neu angelegt"
reset_state
run_installer 1 --id 101; t "fremder Container ohne --force → Exit 1"
has_out "bereits belegt"; t "Belegungs-Hinweis im Fehlerfall"
reset_state
run_installer 0 --id 205; t "neuer Container ohne --force (idempotent)"
no_calls "pct destroy 205"; t "neuer Container wird nicht gelöscht"
reset_state
MOCK_IP="" run_installer 1 --id 206; t "DHCP-Timeout → Exit 1"
has_out "--uninstall"; t "Aufräum-Befehl bei DHCP-Timeout"
reset_state
FAIL_SPAWN=1 run_installer 1 --id 207; t "Spawn-Fehler → Exit 1"
has_out "Architektur"; t "Architektur-Diagnose bei Spawn-Fehler"
reset_state
MOCK_DNS_FAIL=1 run_installer 1 --id 208; t "DNS bleibt tot → Exit 1 mit Diagnose"
has_calls "pct set 208 --nameserver"; t "Fallback-Nameserver gesetzt"
reset_state
MOCK_SVC_FAIL=1 run_installer 1 --id 209; t "Service nicht aktiv → Exit 1"
reset_state
MOCK_HEALTH_BODY='{"status": "unavailable"}' run_installer 1 --id 210; t "API unready → Exit 1"
reset_state
# Live 2026-12-07: innen 200, vom Host 400 → Django DisallowedHost,
# ALLOWED_HOSTS ohne LAN-IP (AF_NETLINK fehlte in RestrictAddressFamilies).
MOCK_HOST_CODE=400 run_installer 1 --id 211; t "LAN-Zugriff 400 (DisallowedHost) → Exit 1"
has_out "DisallowedHost"; t "400 wird als DisallowedHost benannt (nicht Firewall)"
has_out "ALLOWED_HOSTS in /run/openfarmplanner/hosts.env"; t "400-Diagnose nennt ALLOWED_HOSTS/hosts.env"
has_out "AF_NETLINK"; t "400-Diagnose zeigt die Unit-Adressfamilien"

# --- CSRF-Cookie (Login/Consent ueber http://) -------------------------------
printf '\n-- CSRF-Cookie --\n'
reset_state
# Live 2026-12-07: DEBUG=False setzt hart CSRF_COOKIE_SECURE=True; ueber http://
# verwirft der Browser den Cookie → jeder POST scheitert ("Anfrage fehlgeschlagen").
MOCK_CSRF_COOKIE='csrftoken=abc; Path=/; SameSite=Lax; Secure' run_installer 1 --id 212
t "CSRF-Cookie MIT Secure über http → Exit 1"
has_out "Secure-Flag"; t "Secure-Cookie wird als Login-Blocker benannt"
has_out "proxy_cookie_flags"; t "Diagnose nennt proxy_cookie_flags"
reset_state
MOCK_CSRF_COOKIE='' run_installer 1 --id 213; t "fehlender CSRF-Cookie → Exit 1"
has_out "CSRF-Cookie fehlt"; t "fehlender Cookie wird benannt"
reset_state
MOCK_CSRF_COOKIE='csrftoken=abc; Path=/; SameSite=Lax' run_installer 0 --id 214
t "CSRF-Cookie ohne Secure → Installation grün"
has_out "CSRF-Cookie ohne Secure-Flag"; t "grüner Cookie-Check wird gemeldet"

# --- Modi -------------------------------------------------------------------
printf '\n-- Modi --\n'
reset_state
set_ct_name openfarmplanner
echo 101 >>"$STATE/started"
run_installer 0 -- --status; t "Trenner '--' vor --status erreicht den Status-Modus"
run_installer 0 --update; t "--update läuft durch"
has_calls "INNER-RUN"; t "--update führt inner.sh aus"
reset_state
run_installer 0 --update --app-version latest; t "--update --app-version latest"
has_calls "APP_VERSION=v9.9.9"; t "neueste Release-Version wird übernommen"
reset_state
echo 101 >>"$STATE/started"
run_installer 0 --status; t "--status läuft durch"
has_out "openfarmplanner.service"; t "--status nennt den Dienst"
has_out "Version:"; t "--status nennt die Version"
reset_state
echo 101 >>"$STATE/started"
run_installer 0 --logs; t "--logs läuft durch"
has_calls "journalctl -u openfarmplanner -n 80"; t "--logs ruft journalctl ab"
reset_state
run_installer 0 --uninstall --yes; t "--uninstall --yes löscht"
has_calls "pct destroy 101"; t "Container wird zerstört"
reset_state
run_installer 0 --uninstall; t "--uninstall ohne --yes bricht sauber ab"
no_calls "pct destroy"; t "ohne --yes wird nichts gelöscht"
has_out "Kein Terminal"; t "fehlendes Terminal wird gemeldet"
reset_state
run_installer 0 --backup; t "--backup läuft durch"
has_calls "pct pull 101 "; t "Sicherung wird auf den Host gezogen"

printf '\n== Ergebnis: %d bestanden, %d fehlgeschlagen ==\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]