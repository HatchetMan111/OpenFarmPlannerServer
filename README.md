# OpenFarmPlanner – Proxmox-Installer

Lokaler [OpenFarmPlanner](https://github.com/OpenFarmPlanner/planner) (AGPL-3.0, openfarmplanner.org) als
Proxmox-LXC im Community-Scripts-Stil: **ein Einzeiler**, danach läuft die
Anbauplanung für Gemüsebaubetriebe und SoLaWi vollständig lokal im LAN.

- **Frontend:** React 19 + Vite (PWA, wird im Container gebaut)
- **Backend:** Django 5.2 + DRF + Channels (SQLite), Daphne nur auf Loopback
- **Web-UI:** `http://<CT-IP>:8780` (nginx: PWA + Reverse-Proxy)
- **Ziel:** Debian 13 LXC, 2 vCPU / 2 GB RAM / 8 GB Disk (Thin-Pool bevorzugt)

## Installation (Einzeiler auf dem Proxmox-Host als root)

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenFarmPlanner-Proxmox/main/install/openfarmplanner.sh)"
```

Das Script erstellt selbstständig den Container (nächste freie ID, Storage
automatisch: `lvmthin` → `zfspool` → `lvm` → `zfs` → `dir`, nie die
Host-Root-Platte, solange ein Thin-Pool existiert), installiert alle
Abhängigkeiten, baut das Frontend, startet alles per systemd und prüft
danach selbst: Service aktiv, Web-UI antwortet (HTTP 200 auf `/` und
`/api/health/`), Update- und Deinstall-Hinweis stehen am Ende.

### Optionen

```
--id <CTID>          Container-ID (Standard: nächste freie ID)
--hostname <NAME>    Container-Hostname (Standard: openfarmplanner)
--cores <N>          vCPU-Kerne (Standard: 2)
--memory <MB>        RAM in MB (Standard: 2048)
--disk <GB>          Disk in GB (Standard: 8)
--storage <NAME>     Storage für rootfs (Standard: automatisch – Thin-Pool bevorzugt)
--bridge <NAME>      Netzwerk-Bridge (Standard: erste vmbrX)
--ip <CIDR>          statische IP statt DHCP, z. B. 192.168.178.50/24
--gateway <IP>       Gateway zur statischen IP (Standard: x.x.x.1)
--app-version <REF>  OpenFarmPlanner-Version (Standard: v1.340.2, "latest" = neuestes Release)
--admin-email <ADDR> E-Mail des Admin-Kontos (Standard: admin@openfarmplanner.local)
--force              vorhandenen Container ersetzen (löscht alle Daten)
--yes                Rückfragen bejahen
--update             vorhandene Installation aktualisieren (Code + Abhängigkeiten)
--uninstall          Container löschen (fragt nach, es sei denn --yes)
--status             Status, URL, Version, Zugangsdaten anzeigen
--logs [N]           letzte N Log-Zeilen des Dienstes (Standard: 80)
--mail [N]           Aktivierungs-/Einladungs-Mails aus dem lokalen Ausgang anzeigen
--backup [DATEI]     Sicherung (DB, Medien, Mails, .env) auf den Host ziehen
--help               Hilfe anzeigen
```

## Update

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenFarmPlanner-Proxmox/main/install/openfarmplanner.sh)" -- --update
```

`--update` ist idempotent: es aktualisiert den Code auf den gepinnten
Upstream-Commit (oder `--app-version latest`), installiert Abhängigkeiten
neu, baut das Frontend neu und startet den Dienst durch. Daten (SQLite,
Medien, Mails) bleiben erhalten.

## Deinstallieren

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenFarmPlanner-Proxmox/main/install/openfarmplanner.sh)" -- --uninstall
```

Löscht den Container inklusive aller Daten (fragt vorher nach; `--yes` für
ohne Rückfrage). Vorher sichern mit `--backup`.

## Backup & Restore

```bash
# Sicherung auf den Host (SQLite konsistent, Medien, Mails, .env, Zugangsdaten)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenFarmPlanner-Proxmox/main/install/openfarmplanner.sh)" -- --backup

# Rücksicherung: Tarball in den Container schieben, entpacken, DB zurückspielen
pct push <CTID> /root/openfarmplanner-backup-<stamp>.tar.gz /tmp/backup.tar.gz
pct exec <CTID> -- bash -c 'mkdir -p /tmp/r && tar -xzf /tmp/backup.tar.gz -C /tmp/r'
pct exec <CTID> -- bash -c 'cp /tmp/r/openfarmplanner/db.sqlite3 /opt/openfarmplanner/source/backend/db.sqlite3'
pct exec <CTID> -- bash -c 'cp -a /tmp/r/openfarmplanner/data/. /var/lib/openfarmplanner/'
pct exec <CTID> -- bash -c 'cp -a /tmp/r/openfarmplanner/dotenv /opt/openfarmplanner/source/backend/.env'
pct exec <CTID> -- systemctl restart openfarmplanner
```

## Debugging

Bei Fehlern wird immer die **komplette Kette** ausgegeben: Befehl, Exit-Code,
Aufrufer-Stack, Setup-Log im Container, journalctl, Tool-Logs (apt/npm/build),
Installer-Log – plus konkrete nächste Schritte. Volles Trace:

```bash
OPENFARMPLANNER_TRACE=1 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/OpenFarmPlanner-Proxmox/main/install/openfarmplanner.sh)"
# → Trace: /tmp/openfarmplanner-trace.log (Host), /root/openfarmplanner-trace.log (Container)
```

## Tests

```bash
bash test/run-harness.sh    # 63 Mock-Harness-Cases (kein echter Container nötig)
```

Der Harness fährt den Host-Installer in einem User-Namespace mit gefälschten
Proxmox-/Netzwerk-Befehlen: geprüft werden Ablauf, Argumente, Fehlerketten und
Ausgaben (inkl. Storage-Wahl, arm64-Falle, DNS-/DHCP-/Spawn-Fehler, Modi).

## Lizenz

Installer-Code: MIT. OpenFarmPlanner selbst: AGPL-3.0 (upstream).