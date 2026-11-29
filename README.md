# 🚀 Coolify — Proxmox-VE-Installer

[![Coolify](https://img.shields.io/badge/Coolify-v4.7.x-purple)](https://github.com/coollabsio/coolify)
[![Lizenz Installer](https://img.shields.io/badge/Installer-MIT-green)](LICENSE)
[![Upstream](https://img.shields.io/badge/Upstream-Apache--2.0-lightgrey)](https://github.com/coollabsio/coolify/blob/main/LICENSE)

Ein-Klick-Installer für **[Coolify](https://coolify.io)** — die Open-Source-PaaS
(selbst gehostete Alternative zu Vercel/Heroku/Netlify: Apps, Datenbanken und
360+ One-Click-Services per Web-UI deployen) — als **LXC-Container** auf Proxmox VE,
im Stil der Proxmox VE Community Scripts.

## Einzeiler

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Coolify-Proxmox/main/install/coolify.sh)"
```

Das Script muss **auf dem Proxmox-Host** (als root) ausgeführt werden.

## Was passiert

| Schritt | Details |
|---|---|
| CT-ID | automatisch die nächste freie (überschreibbar via `CT_ID=`) |
| Template | Debian 13 (falls nicht vorhanden: `pveam download`) |
| Ressourcen | 2 vCPU · 6144 MB RAM · 2048 MB Swap (CT) + 2 GB Swap-Datei im CT · 20 GB Disk — Puffer für One-Click-Builds (offiziell min. 2 vCPU/2 GB/10 GB) |
| Features | unprivileged, `nesting=1,keyctl=1` (Docker-in-LXC), `onboot=1` |
| Hostname | `coolify` |
| Installation | **offizieller Coolify-Installer** (`cdn.coollabs.io/coolify/install.sh`), Updates das offizielle `upgrade.sh` — kein eigenes Nachbauen, nichts gepinnt; Seed-Werte werden vor dem Upgrade in die `.env` geschrieben und der Stack **einmalig** sauber gestartet (kein Race mit dem asynchronen Upgrade-Helper) |
| Login | Root-User wird automatisch angelegt (`ROOT_USER_EMAIL`/`ROOT_USER_PASSWORD` — offizielles Installer-Feature) → **kein Registrierungs-Fenster**; Passwort wird **Coolify-Policy-konform** generiert (min. 8, Groß+Klein, Ziffer, Symbol — reine Hex-Passwörter lehnt der `RootUserSeeder` ab, v1.0.1 fixt das) |
| Stack | Docker CE + Compose, dann Coolify-Container + Postgres 15 + Redis 7 + Proxy (Traefik) |
| Web-UI | `http://<CT-IP>:8000` (Port änderbar via `PORT=`) |
| Daten | `/data/coolify` im CT (inkl. `source/.env` mit dem kritischen `APP_KEY`) |
| Reboot-sicher | `onboot=1` + systemd-Unit `coolify-proxmox.service` + `restart: always` |
| Verifikation | Docker-Check + HTTP-Check auf die Web-UI am Ende der Installation |

## Erste Schritte

1. Nach der Installation die ausgegebene URL öffnen (z. B. `http://192.168.1.50:8000`)
2. **Login mit den Zugangsdaten aus der Summary** — der Installer legt den
   Root-User automatisch an (E-Mail `admin@coolify.lan`, zufälliges Passwort,
   beides steht am Ende der Installation und zusätzlich im CT in
   `/root/.coolify-proxmox-credentials`, 0600)
3. **Passwort im UI ändern** und danach die Credentials-Datei im CT löschen
   oder aktualisieren (sie liegt im Klartext)
4. DHCP-Reservierung für die CT-IP im Router setzen
5. Erste App deployen: **Projekt → New Resource** → Docker Image / Docker Compose /
   Git-Repo / One-Click-Datenbank

## Ports im CT

| Port | Zweck |
|---|---|
| 8000 | Coolify-Web-UI (`APP_PORT`) |
| 6001 | Realtime (WebSockets) |
| 6002 | Terminal |
| 22 | SSH (Coolify verwaltet sogar localhost per SSH — wird installiert+aktiviert) |
| 80/443 | Proxy (Traefik) für deployte Apps mit Domain + automatischem Let's-Encrypt |

## Verwaltung (alle Modi)

```bash
# Update (offizielles Coolify-Upgrade-Script: neue Images + Stack-Neustart)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Coolify-Proxmox/main/install/coolify.sh)" --update

# Status (CT, Container, Web-UI-Check)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Coolify-Proxmox/main/install/coolify.sh)" --status

# Deinstallation (CT samt Daten löschen — braucht --yes)
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Coolify-Proxmox/main/install/coolify.sh)" --uninstall --yes
```

Erneuter Aufruf mit `CT_ID=<existierende-ID>` wechselt automatisch in den
Update-Modus (idempotent). Updates gehen auch direkt in der Coolify-UI
(Settings → Update available → Update).

Bei Fehlern: `--debug` anhängen → komplettes `bash -x`-Log in
`/tmp/coolify-install.log`; zusätzlich wird bei jedem Crash die vollständige
Fehlerkette (Zeile, Call-Stack, Inner-Log-Tail) ausgegeben.

## Konfiguration per Umgebungsvariable

| Variable | Default | Bedeutung |
|---|---|---|
| `CT_ID` | nächste freie | Container-ID (existierender CT → Update-Modus) |
| `CORES` | `2` | vCPUs |
| `RAM` | `4096` | MB RAM |
| `DISK` | `20` | GB Root-Volume |
| `STORAGE` | auto | z. B. `local-lvm` |
| `BRIDGE` | `vmbr0` | Proxmox-Bridge |
| `VLAN` | leer | VLAN-Tag für net0 |
| `PORT` | `8000` | Web-UI-Port (`APP_PORT` in `/data/coolify/source/.env`) |
| `TZ` | `Europe/Berlin` | Zeitzone |
| `ROOT_USER_EMAIL` | `admin@coolify.lan` | Login-E-Mail für den automatisch angelegten Root-User |
| `ROOT_USER_PASSWORD` | zufällig, policy-konform | eigenes Anfangs-Passwort setzen — muss Coolifys Policy erfüllen (min. 8, Groß+Klein, Ziffer, Symbol), sonst wird automatisch ein konformes generiert |
| `UNPRIVILEGED` | `1` | `0` = privilegiertes LXC (nicht nötig) |

Beispiel:

```bash
CT_ID=150 PORT=8000 ROOT_USER_EMAIL=phil@meine.de bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Coolify-Proxmox/main/install/coolify.sh)"
```

## Was Coolify bringt

- **360+ One-Click-Services** und Datenbanken (Postgres, MongoDB, Redis, …) per Klick
- **Deploy aus Git** (GitHub/Gitea/Bitbucket) oder Docker-Image — Push → Auto-Deploy,
  Rollbacks, PR-Previews
- **Reverse Proxy mit automatischem HTTPS** (Traefik + Let's Encrypt) für eigene Domains
- **Scheduled Backups** für Datenbanken, Health Checks, Logs, Web-Terminal, Monitoring
- Mehrere Server per SSH als Deploy-Ziele, Teams, REST-API

Die Deployments laufen als Docker-Container **innerhalb dieses CTs** — alles lokal,
keine Cloud-Pflicht.

### Plug and Play (One-Click-Apps)

Der Installer härtet den CT so, dass One-Click-Deploys ohne Nacharbeit laufen:

- **Swap-Datei (2 GB)** im CT + 6 GB RAM — Puffer für Image-Builds (BuildKit)
- **Quellen-Check** bei jeder Installation: DNS (github.com), Git (`git ls-remote`) und
  Docker Registry müssen erreichbar sein — sonst Abbruch **vor** dem Deploy mit Klartext
  (statt still scheitern wie bei nackten Installationen)
- **BuildKit** aktiviert (Retry um OOM/Netzabbrüche)

Hinweis: Apps mit `latest`-Image (z. B. Actual Budget) werden **gebaut** (BuildKit),
Apps mit festem Tag werden gepullt. Eigene Domains brauchen einen A-Record auf die
CT-IP → Traefik holt das Let's-Encrypt-Zert automatisch.

## Backup — wichtig!

Kritisch im CT:

- **`/data/coolify/source/.env`** — enthält `APP_KEY` (und `DB_PASSWORD`). **Ohne den
  `APP_KEY` sind Coolify-Backups beim Restore wertlos** — Datei zusätzlich außerhalb
  sichern!
- `/data/coolify/` — Datenbank, Apps, Konfiguration (das komplette Verzeichnis)

PVE-eigen: **CT-Backup (vzdump)** nimmt alles mit. Deployte Apps und deren Daten
leben ebenfalls im CT → regelmäßige vzdump-Backups einplanen.
Updates von Coolify selbst: `--update` oder Update-Button in der UI.

## Warum LXC und keine VM?

Coolify läuft als Docker-Stack (5–6 Container: Laravel-App, Postgres, Redis,
Soketi/Realtime, Traefik-Proxy) — im unprivilegierten LXC mit `nesting=1,keyctl=1`
problemlos und sparsamer als eine VM. Eine VM lohnt nur, wenn du im selben System
zusätzlich Kernel-nahe Sachen brauchst (eigenes nftables/VPN-Stack, weitere
Docker-Hosts per `DOCKER_HOST` geht auch remote). Für den Einstieg: LXC reicht.

## Fehlerbehebung

- **CT startet nicht nach der Erstellung** (`sync_wait`/`Failed to spawn` in der
  pct-Ausgabe, Installer meldet es selbst): meist Arch-Mismatch — der Installer
  wählt das Template nach **Host-Architektur** (`dpkg --print-architecture`);
  bei Defekt: `--uninstall --yes` und erneut installieren
- **Debug-Log:** `--debug` → `/tmp/coolify-install.log` (bash -x)
- **Inner-Log (im CT):** `pct exec <CT-ID> -- tail -n 100 /var/log/coolify-setup.log`
- **Offizielle Install-/Upgrade-Logs:** liegen zusätzlich in
  `/data/coolify/source/installation-*.log` bzw. `upgrade-*.log`
- **Coolify-Logs:** `pct exec <CT-ID> -- docker logs coolify`
- **DNS-Probleme im CT:** der Installer testet DNS selbst (3 aufeinanderfolgende
  Erfolge) und schreibt bei Bedarf Fallback-Nameserver; apt-Sandbox wird automatisch
  auf `root` gefallen, wenn `_apt` nicht auflösen kann
- **Web-UI antwortet nicht:** `pct exec <CT-ID> -- docker ps` (Container da?) →
  `docker logs coolify` → Port mit `PORT=` vergeben? → Firewall im Router?
- **Login klappt nicht:** Credentials im CT nachsehen:
  `pct exec <CT-ID> -- cat /root/.coolify-proxmox-credentials`

## Deinstallation

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Coolify-Proxmox/main/install/coolify.sh)" --uninstall --yes
```

Löscht den CT **inklusive aller Coolify-Daten und aller darüber deployten Apps**
(vorher Backup ziehen bzw. Apps migrieren!).

## Lizenz

- Installer & Harness: MIT ([LICENSE](LICENSE))
- Coolify selbst: Apache-2.0 — © coollabs.io
- Diese Repo packt die **offizielle** Coolify-Installation (CDN-Installer) für
  Proxmox VE ein; die Coolify-Entwicklung passiert upstream:
  [coollabsio/coolify](https://github.com/coollabsio/coolify)
