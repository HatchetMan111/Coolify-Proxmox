#!/usr/bin/env bash
#=============================================================================
# 🚀 Coolify — Proxmox-VE-Installer (Community-Scripts-Stil)
#-----------------------------------------------------------------------------
# Einzeiler:
#   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Coolify-Proxmox/main/install/coolify.sh)"
#
# Modi:
#   (ohne Argument)      LXC erstellen + Coolify installieren
#   --ctid <ID>          festgelegte CT-ID nutzen (existierender CT => Update)
#   --update             Coolify im bestehenden CT aktualisieren (offizielles
#                        Upgrade-Script)
#   --status             Status von CT, Stack und Web-UI anzeigen
#   --uninstall [--yes]  CT samt Daten löschen (ALLES, auch deployte Apps!)
#   --debug              Debug-Log (bash -x) nach /tmp/coolify-install.log
#
# Konfiguration via Umgebungsvariablen (siehe Block unten), z. B.:
#   CT_ID=150 PORT=8000 bash coolify.sh
#
# Coolify selbst wird über den OFFIZIELLEN Installer installiert
# (cdn.coollabs.io/coolify/install.sh) — die Zugangsdaten für den Root-User
# werden automatisch erzeugt und angelegt (ROOT_USER_EMAIL/PASSWORD), damit
# es kein Registrierungs-Fenster gibt.
#=============================================================================
# -E (errtrace): damit feuert der ERR-Trap AUCH innerhalb von Funktionen —
# ohne -E bliebe die Fehlerkette stumm, wenn der Fehler in do_install & Co. passiert
set -Eeuo pipefail

#--- Konfiguration (überschreibbar) ------------------------------------------
APP_DISPLAY="Coolify"
DATA_DIR="/data/coolify"                   # komplettes Coolify-Verzeichnis im CT
CREDS_FILE="/root/.coolify-proxmox-credentials"  # Zugangsdaten im CT (0600)
CT_HOSTNAME="coolify"                      # Gastname des Containers
CT_ID="${CT_ID:-}"                         # leer = nächste freie ID
CORES="${CORES:-2}"
RAM="${RAM:-6144}"                         # MB (offiziell min. 2048; 6 GB Puffer für One-Click-Builds)
SWAP="${SWAP:-2048}"                       # MB (CT-Config; zusätzlich Swap-Datei im Inner)
DISK="${DISK:-20}"                         # GB (Postgres + Redis + Coolify-Images + Apps)
STORAGE="${STORAGE:-}"                     # leer = automatisch (local-lvm o. ä.)
BRIDGE="${BRIDGE:-vmbr0}"
VLAN="${VLAN:-}"                           # leer = untagged
TEMPLATE="${TEMPLATE:-}"                   # leer = automatisch (Debian 13 bevorzugt)
UNPRIVILEGED="${UNPRIVILEGED:-1}"
PORT="${PORT:-8000}"                       # Web-UI (APP_PORT in Coolify-.env)
TZ="${TZ:-Europe/Berlin}"
ROOT_USER_EMAIL="${ROOT_USER_EMAIL:-admin@coolify.lan}"   # Login-E-Mail
ROOT_USER_PASSWORD="${ROOT_USER_PASSWORD:-}"              # leer = im CT generieren
HOST_NS=""                                 # wird unten aus /etc/resolv.conf gefüllt

RAW_BASE="https://raw.githubusercontent.com/HatchetMan111/Coolify-Proxmox/main"
INNER_URL="${RAW_BASE}/install/coolify-inner.sh"
ONE_LINER='bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/Coolify-Proxmox/main/install/coolify.sh)"'

MODE="install"
DEBUG="${DEBUG:-0}"
YES=0
LOG_FILE="/tmp/coolify-install.log"
CT_IP=""
LOGIN_EMAIL=""
LOGIN_PASSWORD=""
STAGING_DIR="$(mktemp -d /tmp/coolify-staging.XXXXXX)"
trap 'rm -rf "$STAGING_DIR"' EXIT

#--- Farben + Ausgabe-Helper --------------------------------------------------
C_INFO='\033[1;36m'; C_OK='\033[1;32m'; C_WARN='\033[1;33m'; C_ERR='\033[1;31m'; C_HDR='\033[1;35m'; C_0='\033[0m'
info() { printf "${C_INFO}ℹ️${C_0}  %b\n" "$*"; }
ok()   { printf "${C_OK}✔${C_0}  %b\n" "$*"; }
warn() { printf "${C_WARN}⚠️${C_0}  %b\n" "$*"; }
err()  { printf "${C_ERR}✖${C_0}  %b\n" "$*" >&2; }
die()  { err "$*"; exit 1; }
header() { printf "\n${C_HDR}═══ %b ═══${C_0}\n\n" "$*"; }

#--- Fehlerkette: bei jedem unhandled Fehler vollständige Diagnose ------------
on_error() {
  local rc=$1 line=$2 f=1
  err "Fehlerkette — Exit-Code ${rc} in Zeile ${line}: ${BASH_COMMAND}"
  while (( f < ${#FUNCNAME[@]} )); do
    err "  ↳ ${FUNCNAME[$f]}() @ ${BASH_SOURCE[$((f-1))]:-?}:${BASH_LINENO[$((f-1))]:-?}"
    f=$((f+1))
  done
  if [[ -n "${CT_ID:-}" ]] && ct_exists "$CT_ID" && ct_running "$CT_ID"; then
    err "--- Letzte 20 Zeilen des Inner-Logs (CT ${CT_ID}: /var/log/coolify-setup.log) ---"
    pct exec "$CT_ID" -- tail -n 20 /var/log/coolify-setup.log 2>/dev/null || true
  fi
  err "Für ein vollständiges bash -x-Log erneut ausführen:"
  err "  ${ONE_LINER} --debug    (Log landet in ${LOG_FILE})"
  exit "$rc"
}
trap 'on_error $? $LINENO' ERR

#--- Argumente ----------------------------------------------------------------
usage() {
  cat <<EOF
🚀 ${APP_DISPLAY} — Proxmox-VE-Installer

Verwendung:
  bash coolify.sh [OPTIONEN]

Optionen:
  --ctid <ID>   CT-ID festlegen (existierender CT => Update-Modus)
  --update      Coolify im bestehenden CT aktualisieren (offizielles Upgrade)
  --status      Status anzeigen
  --uninstall   CT samt Daten löschen (nur mit --yes)
  --yes         Bestätigung für --uninstall überspringen
  --debug       Debug-Log (bash -x) nach ${LOG_FILE}
  -h, --help    Diese Hilfe

Umgebungsvariablen (Defaults):
  CT_ID=nächste freie   CORES=2     RAM=6144   DISK=20
  PORT=8000             TZ=Europe/Berlin
  ROOT_USER_EMAIL=admin@coolify.lan   ROOT_USER_PASSWORD=zufällig generiert
  STORAGE=auto          BRIDGE=vmbr0   VLAN=   TEMPLATE=auto   UNPRIVILEGED=1
EOF
}

parse_args() {
  local args=("$@")
  # bash -c "$(wget ...)" belegt $0 mit dem ersten Argument (Grube 8)
  if [[ "${0}" == -* ]]; then
    args=("${0}" "${@}")
  fi
  local i=0
  while (( i < ${#args[@]} )); do
    case "${args[$i]}" in
      --ctid|--id)
        i=$((i+1))
        if (( i >= ${#args[@]} )); then die "--ctid erwartet eine CT-ID."; fi
        CT_ID="${args[$i]}"
        ;;
      --ctid=*) CT_ID="${args[$i]#*=}" ;;
      --update) MODE="update" ;;
      --status) MODE="status" ;;
      --uninstall) MODE="uninstall" ;;
      --yes|--force) YES=1 ;;
      --debug) DEBUG=1 ;;
      -h|--help) usage; exit 0 ;;
      *) die "Unbekanntes Argument: '${args[$i]}' — Hilfe: ${ONE_LINER} --help" ;;
    esac
    i=$((i+1))
  done
}

apply_debug() {
  if [[ "$DEBUG" == "1" ]]; then
    info "Debug-Modus aktiv — komplettes Log nach ${LOG_FILE}"
    exec > >(tee "$LOG_FILE") 2>&1
    set -x
  fi
}

#--- Host-Prüfungen -----------------------------------------------------------
require_host_prereqs() {
  if [[ $EUID -ne 0 ]]; then
    die "Bitte als root ausführen (SSH auf den Proxmox-Host, sudo -i)."
  fi
  local tool
  for tool in pct pveam pvesm curl; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      die "'$tool' nicht gefunden — dieses Script muss AUF dem Proxmox-Host laufen."
    fi
  done
  if ! ip link show "$BRIDGE" >/dev/null 2>&1; then
    warn "Bridge '${BRIDGE}' nicht gefunden — falls pct create am Netzwerk scheitert: BRIDGE=<bridge> setzen."
  fi
}

#--- Downloads ----------------------------------------------------------------
fetch_asset() {
  local url=$1 dest=$2 label=$3
  # Lokale Assets (Harness/Offline-Entwicklung) haben Vorrang
  if [[ -n "${COOLIFY_ASSET_DIR:-}" && -f "${COOLIFY_ASSET_DIR}/$(basename "$url")" ]]; then
    cp "${COOLIFY_ASSET_DIR}/$(basename "$url")" "$dest"
    return 0
  fi
  if ! curl -fsSL --proto '=https' --tlsv1.2 -o "$dest" "$url"; then
    rm -f "$dest"
    die "Download fehlgeschlagen (${label}): ${url} — Host-DNS/Netz prüfen, dann erneut ausführen: ${ONE_LINER}"
  fi
}

#--- Storage/Template/ID ------------------------------------------------------
pick_storage() {
  if [[ -n "$STORAGE" ]]; then echo "$STORAGE"; return 0; fi
  local s
  s="$(pvesm status -content rootdir 2>/dev/null | awk 'NR>1 && $1=="local-lvm" {print $1; exit}' || true)"
  if [[ -z "$s" ]]; then
    s="$(pvesm status -content rootdir 2>/dev/null | awk 'NR>1 {print $1; exit}' || true)"
  fi
  if [[ -z "$s" ]]; then
    die "Kein Storage für CT-Rootfs gefunden (pvesm status leer) — bitte STORAGE=<name> setzen."
  fi
  echo "$s"
}

pick_template() {
  # WICHTIG: nach HOST-Architektur filtern! sort -rV wählt bei gleicher Version
  # _arm64 VOR _amd64 (reverse: r > m) — auf amd64-Hosts mit beiden Templates
  # (z. B. ProxSmartHome) entsteht sonst ein unbootbarer arm64-CT.
  local arch t
  arch="$(dpkg --print-architecture 2>/dev/null || true)"
  if [[ "$arch" != "amd64" && "$arch" != "arm64" ]]; then
    case "$(uname -m)" in
      x86_64) arch="amd64" ;;
      aarch64) arch="arm64" ;;
      *) arch="amd64" ;;
    esac
  fi
  t="$(pveam list local 2>/dev/null | grep -oE "vztmpl/debian-1[23]-standard[^ ]*_${arch}\.tar\.zst" | sort -rV | head -1 || true)"
  if [[ -z "$t" ]]; then
    info "Kein Debian-12/13-Template für Architektur '${arch}' lokal — lade es herunter (pveam) ..."
    pveam update >/dev/null 2>&1 || true
    t="$(pveam available 2>/dev/null | grep -oE "vztmpl/debian-1[3]-standard[^ ]*_${arch}\.tar\.zst" | sort -rV | head -1 || true)"
    if [[ -z "$t" ]]; then
      die "Kein Debian-13-Template für '${arch}' verfügbar (pveam available leer) — bitte 'pveam update' auf dem Host prüfen."
    fi
    if ! pveam download local "${t#vztmpl/}"; then
      die "Template-Download fehlgeschlagen: ${t} — Speicher/Netz auf dem Host prüfen."
    fi
    t="vztmpl/${t##*/}"
  fi
  info "Template (${arch}): ${t}" >&2
  echo "$t"
}

find_free_id() {
  local id
  id="$(pvesh get /cluster/nextid 2>/dev/null || true)"
  if [[ "$id" =~ ^[0-9]+$ ]]; then echo "$id"; return 0; fi
  id="$(pct list 2>/dev/null | awk 'NR>1 {print $1}' | sort -n | tail -1 || true)"
  if [[ "$id" =~ ^[0-9]+$ ]]; then echo "$((id+1))"; else echo "100"; fi
}

#--- CT-Helfer ----------------------------------------------------------------
ct_exists() {
  local id=$1
  pct list 2>/dev/null | awk -v id="$id" 'NR>1 && $1==id {found=1} END {exit found?0:1}'
}

find_ct_by_hostname() {
  pct list 2>/dev/null | awk -v h="$CT_HOSTNAME" 'NR>1 && $NF==h {print $1; exit}' || true
}

ct_running() {
  local id=$1 st
  st="$(pct status "$id" 2>/dev/null | awk '{print $NF}' || true)"
  [[ "$st" == "running" ]]
}

get_ct_ip() {
  local id=$1
  pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true
}

wait_ct_network() {
  local id=$1 tries=0 ip=""
  # Fortschritt nach stderr — die Funktion wird per $( ) aufgerufen, stdout
  # muss NUR die IP enthalten
  info "Warte auf Netzwerk im CT ${id} (DHCP) ..." >&2
  while (( tries < 45 )); do
    ip="$(pct exec "$id" -- hostname -I 2>/dev/null | awk '{print $1}' || true)"
    if [[ -n "$ip" ]]; then
      ok "CT-IP: ${ip}" >&2
      echo "$ip"
      return 0
    fi
    sleep 2
    tries=$((tries+1))
  done
  die "CT ${id} hat nach 90 s keine IP — DHCP/Bridge prüfen ('pct exec ${id} -- ip a')."
}

verify_ct_started() {
  # pct create --start 1 / pct start können Exit 0 liefern, obwohl der Spawn
  # scheiterte (bekannte Grube, z. B. Arch-Mismatch) — aktiv den Status prüfen.
  local id=$1 tries=0 st=""
  info "Prüfe, ob CT ${id} wirklich läuft ..."
  while (( tries < 15 )); do
    st="$(pct status "$id" 2>/dev/null | awk '{print $NF}' || true)"
    if [[ "$st" == "running" ]]; then
      ok "CT ${id} läuft."
      return 0
    fi
    sleep 2
    tries=$((tries+1))
  done
  die "CT ${id} läuft NICHT, obwohl Start exit 0 meldete (Spawn-Fail — meist Arch-Mismatch des Templates, siehe pct-Ausgabe oben). Defekten CT entfernen und neu installieren: ${ONE_LINER} --uninstall --yes && danach ${ONE_LINER}"
}

ensure_ct_running() {
  local id=$1
  if ! ct_running "$id"; then
    warn "CT ${id} ist gestoppt — starte ihn ..."
    if ! pct start "$id"; then
      die "CT ${id} lässt sich nicht starten — meist Arch-/Config-Problem. Neu installieren: ${ONE_LINER} --uninstall --yes && danach ${ONE_LINER}"
    fi
    verify_ct_started "$id"
    wait_ct_network "$id" >/dev/null
  fi
}

#--- Inner-Bereitstellung -----------------------------------------------------
prepare_and_run_inner() {
  local run_mode=$1
  info "Lade Installer-Bestandteile (Inner-Script) ..."
  fetch_asset "$INNER_URL" "$STAGING_DIR/coolify-inner.sh" "Inner-Script"
  if ! grep -q 'COOLIFY-INNER-VERSION' "$STAGING_DIR/coolify-inner.sh"; then
    rm -f "$STAGING_DIR/coolify-inner.sh"
    die "Inner-Script ohne Versions-Marker geladen (Raw-CDN-Lag?) — 1–2 Minuten warten, dann erneut ausführen: ${ONE_LINER}"
  fi

  info "Schiebe Bestandteile in CT ${CT_ID} ..."
  pct exec "$CT_ID" -- mkdir -p "$DATA_DIR" /root
  pct push "$CT_ID" "$STAGING_DIR/coolify-inner.sh" /root/coolify-inner.sh --perms 0700

  info "Führe Inner-Setup im CT aus (Modus: ${run_mode}) — kann einige Minuten dauern ..."
  if ! pct exec "$CT_ID" -- env \
       MODE="$run_mode" PORT="$PORT" TZ="$TZ" HOST_NS="$HOST_NS" \
       ROOT_USER_EMAIL="$ROOT_USER_EMAIL" ROOT_USER_PASSWORD="$ROOT_USER_PASSWORD" \
       bash -c 'set -o pipefail; bash /root/coolify-inner.sh 2>&1 | tee /var/log/coolify-setup.log'; then
    die "Inner-Setup fehlgeschlagen — Log im CT: 'pct exec ${CT_ID} -- tail -n 100 /var/log/coolify-setup.log'"
  fi
  ok "Inner-Setup abgeschlossen."
}

#--- Zugangsdaten aus dem CT holen (für die Summary) ---------------------------
fetch_login_credentials() {
  local raw="" email="" pw=""
  raw="$(pct exec "$CT_ID" -- cat "$CREDS_FILE" 2>/dev/null || true)"
  email="$(printf '%s\n' "$raw" | grep '^COOLIFY_ROOT_EMAIL=' | head -1 | cut -d= -f2- || true)"
  pw="$(printf '%s\n' "$raw" | grep '^COOLIFY_ROOT_PASSWORD=' | head -1 | cut -d= -f2- || true)"
  LOGIN_EMAIL="${email:-$ROOT_USER_EMAIL}"
  LOGIN_PASSWORD="$pw"
  if [[ -z "$LOGIN_PASSWORD" ]]; then
    warn "Keine Zugangsdaten im CT gefunden (${CREDS_FILE}) — Login-Daten stehen im Inner-Log:"
    warn "  pct exec ${CT_ID} -- tail -n 30 /var/log/coolify-setup.log"
  fi
}

#--- Verifikation -------------------------------------------------------------
check_http_code() {
  local code=$1 ctx=$2
  if [[ ! "$code" =~ ^(2|3)[0-9][0-9]$ ]]; then
    die "Web-UI antwortet nicht korrekt (${ctx}): HTTP='${code:-keine Antwort}' — erwartet 2xx/3xx. Stack-Logs: 'pct exec ${CT_ID} -- docker logs coolify'"
  fi
}

verify_installation() {
  local id=$1 ip=$2 code="" running=""
  ensure_ct_running "$id"
  if [[ "$(pct exec "$id" -- systemctl is-active docker 2>/dev/null || true)" != "active" ]]; then
    die "Docker-Daemon im CT ${id} nicht aktiv ('systemctl is-active docker' ≠ active)."
  fi
  # Lock-frei (Grube 23): docker ps mit Namensfilter — NIE das lockende compose-ps
  running="$(pct exec "$id" -- docker ps --filter name=coolify --filter status=running --format '{{.Names}}' 2>/dev/null || true)"
  if ! printf '%s' "$running" | grep -q 'coolify'; then
    die "Coolify-Container läuft nicht (docker ps: leer) — Logs: 'pct exec ${id} -- docker logs coolify'"
  fi
  code="$(pct exec "$id" -- curl -sL -o /dev/null -m 5 -w '%{http_code}' "http://localhost:${PORT}/" || true)"
  check_http_code "$code" "im CT (localhost:${PORT})"
  code="$(curl -sL -o /dev/null -m 5 -w '%{http_code}' "http://${ip}:${PORT}/" || true)"
  check_http_code "$code" "vom Host (${ip}:${PORT})"
  ok "Verifikation bestanden — Docker aktiv, Container läuft, Web-UI antwortet."
}

#--- Zusammenfassung ----------------------------------------------------------
print_summary() {
  local ip=$1 action=$2
  echo ""
  echo "╔══════════════════════════════════════════════════════════════════╗"
  echo "║  🚀 ${APP_DISPLAY} — ${action} abgeschlossen"
  echo "╠══════════════════════════════════════════════════════════════════╣"
  echo "║  Web-UI:      http://${ip}:${PORT}"
  echo "║  Login:       ${LOGIN_EMAIL}  /  ${LOGIN_PASSWORD:-(siehe CT: ${CREDS_FILE})}"
  echo "║  CT:          ${CT_ID} (Hostname: ${CT_HOSTNAME}, onboot=1)"
  echo "║  Daten:       ${DATA_DIR} im CT (ALLES: Coolify + deployte Apps!)"
  echo "║  Reboot:      onboot=1 + systemd coolify-proxmox.service + restart:always"
  echo "║  Ports:       ${PORT} UI · 6001/6002 intern · 80/443 Proxy (Apps) · 22 SSH"
  echo "╠══════════════════════════════════════════════════════════════════╣"
  echo "║  Nächste Schritte:"
  echo "║   1. http://${ip}:${PORT} öffnen → Login mit den Zugangsdaten oben"
  echo "║   2. Passwort im UI ändern (und ${CREDS_FILE}"
  echo "║      im CT aktualisieren/löschen — dort liegt es im Klartext)"
  echo "║   3. DHCP-Reservierung für ${ip} im Router setzen"
  echo "║   4. Apps deployen: Projekt → New Resource → Docker/Compose/Git"
  echo "╠══════════════════════════════════════════════════════════════════╣"
  echo "║  Verwaltung (kopierfertig):"
  echo "║   Update:        ${ONE_LINER} --update"
  echo "║   Status:        ${ONE_LINER} --status"
  echo "║   Deinstall:     ${ONE_LINER} --uninstall --yes"
  echo "╚══════════════════════════════════════════════════════════════════╝"
}

#--- Modi ---------------------------------------------------------------------
do_install() {
  require_host_prereqs
  header "🚀 ${APP_DISPLAY} — Installation auf Proxmox VE"
  HOST_NS="$(awk '$1=="nameserver" && $2 !~ /^127\./ {print $2; exit}' /etc/resolv.conf 2>/dev/null || true)"

  if [[ -z "$CT_ID" ]]; then
    local existing
    existing="$(find_ct_by_hostname)"
    if [[ -n "$existing" ]]; then
      warn "CT mit Hostname '${CT_HOSTNAME}' existiert bereits (ID ${existing}) — wechsle in den Update-Modus."
      CT_ID="$existing"
      MODE="update"
    else
      CT_ID="$(find_free_id)"
      info "Nächste freie CT-ID: ${CT_ID}"
    fi
  elif ct_exists "$CT_ID"; then
    info "CT ${CT_ID} existiert bereits — wechsle in den Update-Modus."
    MODE="update"
  fi

  if [[ "$MODE" == "update" ]]; then
    do_update
    return 0
  fi

  local storage template_ref net0
  storage="$(pick_storage)"
  if [[ -n "$TEMPLATE" ]]; then
    template_ref="$TEMPLATE"
    if [[ "$template_ref" != *:* ]]; then template_ref="local:${template_ref}"; fi
  else
    template_ref="local:$(pick_template)"
  fi
  net0="name=net0,bridge=${BRIDGE},ip=dhcp,firewall=0"
  if [[ -n "$VLAN" ]]; then net0="${net0},tag=${VLAN}"; fi

  info "Erstelle LXC ${CT_ID}: Hostname '${CT_HOSTNAME}', ${CORES} vCPU / ${RAM} MB RAM / ${DISK} GB @ ${storage}, unprivileged + nesting + keyctl, onboot=1 ..."
  if ! pct create "$CT_ID" "$template_ref" \
       --hostname "$CT_HOSTNAME" \
       --cores "$CORES" --memory "$RAM" --swap "$SWAP" \
       --rootfs "${storage}:${DISK}" \
       --net0 "$net0" \
       --features nesting=1,keyctl=1 \
       --unprivileged "$UNPRIVILEGED" \
       --onboot 1 \
       --start 1 \
       --description "${APP_DISPLAY} (Coolify-Proxmox-Installer)"; then
    die "pct create fehlgeschlagen — Fehler oben lesen (Storage/Template/ID/Netz prüfen)."
  fi
  ok "CT ${CT_ID} erstellt."
  verify_ct_started "$CT_ID"

  CT_IP="$(wait_ct_network "$CT_ID")"
  prepare_and_run_inner "install"
  verify_installation "$CT_ID" "$CT_IP"
  fetch_login_credentials
  print_summary "$CT_IP" "Installation"
}

do_update() {
  require_host_prereqs
  header "🔄 ${APP_DISPLAY} — Update"
  HOST_NS="$(awk '$1=="nameserver" && $2 !~ /^127\./ {print $2; exit}' /etc/resolv.conf 2>/dev/null || true)"
  if [[ -z "$CT_ID" ]]; then
    CT_ID="$(find_ct_by_hostname)"
    if [[ -z "$CT_ID" ]]; then
      die "Kein CT mit Hostname '${CT_HOSTNAME}' gefunden — erst installieren: ${ONE_LINER}"
    fi
  fi
  if ! ct_exists "$CT_ID"; then
    die "CT ${CT_ID} existiert nicht — Installation: ${ONE_LINER}"
  fi
  info "Aktualisiere CT ${CT_ID} (offizielles Coolify-Upgrade) ..."
  ensure_ct_running "$CT_ID"
  CT_IP="$(get_ct_ip "$CT_ID")"
  if [[ -z "$CT_IP" ]]; then
    die "CT ${CT_ID} hat keine IP — Netzwerk des CT prüfen ('pct exec ${CT_ID} -- ip a')."
  fi
  prepare_and_run_inner "update"
  verify_installation "$CT_ID" "$CT_IP"
  fetch_login_credentials
  print_summary "$CT_IP" "Update"
}

do_status() {
  require_host_prereqs
  header "ℹ️  ${APP_DISPLAY} — Status"
  if [[ -z "$CT_ID" ]]; then
    CT_ID="$(find_ct_by_hostname)"
    if [[ -z "$CT_ID" ]]; then
      die "Kein CT mit Hostname '${CT_HOSTNAME}' gefunden — Installation: ${ONE_LINER}"
    fi
  fi
  info "CT ${CT_ID}: $(pct status "$CT_ID" 2>/dev/null || true)"
  if ct_running "$CT_ID"; then
    CT_IP="$(get_ct_ip "$CT_ID")"
    info "IP: ${CT_IP:-unbekannt} | Web-UI: http://${CT_IP}:${PORT}"
    info "Container:"
    pct exec "$CT_ID" -- docker ps --filter name=coolify --format '  {{.Names}}: {{.Status}}' 2>/dev/null || true
    local code
    code="$(curl -sL -o /dev/null -m 5 -w '%{http_code}' "http://${CT_IP}:${PORT}/" 2>/dev/null || true)"
    if [[ "$code" =~ ^(2|3)[0-9][0-9]$ ]]; then
      ok "Web-UI antwortet (HTTP ${code})."
    else
      warn "Web-UI antwortet nicht (HTTP='${code:-keine Antwort}') — Logs: 'pct exec ${CT_ID} -- docker logs coolify'"
    fi
  else
    warn "CT ${CT_ID} läuft nicht — Start: 'pct start ${CT_ID}'"
  fi
}

do_uninstall() {
  require_host_prereqs
  header "🗑️  ${APP_DISPLAY} — Deinstallation"
  if [[ -z "$CT_ID" ]]; then
    CT_ID="$(find_ct_by_hostname)"
    if [[ -z "$CT_ID" ]]; then
      die "Kein CT mit Hostname '${CT_HOSTNAME}' gefunden — nichts zu deinstallieren."
    fi
  fi
  if ! ct_exists "$CT_ID"; then
    die "CT ${CT_ID} existiert nicht — nichts zu deinstallieren."
  fi
  if [[ "$YES" != "1" ]]; then
    err "Achtung: CT ${CT_ID} samt ALLEN Coolify-Daten (${DATA_DIR}: Coolify selbst, Datenbanken,"
    err "und alle darüber deployten Apps/Services) wird gelöscht — davon gibt es KEIN automatisches Backup!"
    die "Zur Bestätigung exakt ausführen: ${ONE_LINER} --uninstall --yes"
  fi
  warn "Stoppe Coolify-Stack in CT ${CT_ID} ..."
  if ct_running "$CT_ID"; then
    pct exec "$CT_ID" -- timeout 120 docker compose \
      --env-file "${DATA_DIR}/source/.env" --project-directory "${DATA_DIR}/source" \
      -f "${DATA_DIR}/source/docker-compose.yml" -f "${DATA_DIR}/source/docker-compose.prod.yml" \
      down --remove-orphans 2>/dev/null || true
  fi
  pct stop "$CT_ID" 2>/dev/null || true
  pct destroy "$CT_ID" --purge 2>/dev/null || pct destroy "$CT_ID"
  ok "CT ${CT_ID} gelöscht."
}

#--- Main ---------------------------------------------------------------------
main() {
  parse_args "$@"
  apply_debug
  case "$MODE" in
    install)   do_install ;;
    update)    do_update ;;
    status)    do_status ;;
    uninstall) do_uninstall ;;
  esac
}

main "$@"
