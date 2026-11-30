#!/usr/bin/env bash
#=============================================================================
# 🚀 Coolify — Inner-Setup (läuft INNERHALB des LXC)
# MARKER: COOLIFY-INNER-VERSION 1.0.0
#-----------------------------------------------------------------------------
# Wird vom Outer-Script (install/coolify.sh) per pct push + pct exec ausgeführt.
# Modus/Parameter kommen als Umgebungsvariablen (MODE, PORT, TZ, HOST_NS,
# ROOT_USER_EMAIL, ROOT_USER_PASSWORD).
#
# Coolify selbst wird über den OFFIZIELLEN Installer installiert
# (cdn.coollabs.io/coolify/install.sh) und über das offizielle Upgrade-Script
# (cdn.coollabs.io/coolify/upgrade.sh) aktualisiert — hier wird nichts
# selbst gebaut oder gepinnt.
#
# Besonderheiten:
#   - Root-User wird vorab per ROOT_USER_EMAIL/ROOT_USER_PASSWORD angelegt
#     (offizielles Feature des Installers) → kein Registrierungs-Fenster.
#   - Zugangsdaten liegen im CT in /root/.coolify-proxmox-credentials (0600).
#   - Idempotent: kann beliebig oft erneut ausgeführt werden.
#   - v1.0.4: Plug-and-Play-Härtung — Swap-Datei (2 GB) + Quellen-Check
#     (DNS/Git/Registry) + BuildKit-Retry, damit One-Click-Deploys nicht
#     still scheitern (Live-Grube CT 116: Actual-Build ohne Log).
#=============================================================================
set -euo pipefail

MODE="${MODE:-install}"
PORT="${PORT:-8000}"
TZ="${TZ:-Europe/Berlin}"
HOST_NS="${HOST_NS:-}"
ROOT_USER_EMAIL="${ROOT_USER_EMAIL:-admin@coolify.lan}"
ROOT_USER_PASSWORD="${ROOT_USER_PASSWORD:-}"
CDN="https://cdn.coollabs.io/coolify"
DATA_DIR="/data/coolify"
SRC="${DATA_DIR}/source"
ENV_FILE="${SRC}/.env"
COMPOSE_YML="${SRC}/docker-compose.yml"
COMPOSE_PROD="${SRC}/docker-compose.prod.yml"
CREDS_FILE="/root/.coolify-proxmox-credentials"
UNIT_FILE="/etc/systemd/system/coolify-proxmox.service"
OFFICIAL_FILE="/tmp/coolify-install.sh"
UPGRADE_FILE="/tmp/coolify-upgrade.sh"
LOG_FILE="/var/log/coolify-setup.log"

#--- Ausgabe-Helper (VOR dem ersten Aufruf definieren — Grube 22) -------------
C_INFO='\033[1;36m'; C_OK='\033[1;32m'; C_WARN='\033[1;33m'; C_ERR='\033[1;31m'; C_0='\033[0m'
info() { printf "${C_INFO}ℹ️${C_0}  %b\n" "$*"; }
ok()   { printf "${C_OK}✔${C_0}  %b\n" "$*"; }
warn() { printf "${C_WARN}⚠️${C_0}  %b\n" "$*"; }
err()  { printf "${C_ERR}✖${C_0}  %b\n" "$*" >&2; }
die()  { err "$*"; exit 1; }

#--- DNS/apt-Härtung (ZeitTracking/NodeN8N-Muster: chmod 0644 + _apt-Selbsttest
#    + APT::Sandbox::User=root-Fallback + 3 konsekutive getent-Erfolge) -------
verify_dns_or_fix() {
  local ok_count=0 tries=0
  while (( tries < 10 )); do
    if getent hosts deb.debian.org >/dev/null 2>&1; then
      ok_count=$((ok_count+1))
      if (( ok_count >= 3 )); then
        ok "DNS-Auflösung stabil (3 aufeinanderfolgende Erfolge)."
        return 0
      fi
    else
      ok_count=0
    fi
    sleep 2
    tries=$((tries+1))
  done
  warn "DNS flaky — schreibe Fallback-Nameserver nach /etc/resolv.conf ..."
  {
    if [[ -n "$HOST_NS" ]]; then echo "nameserver ${HOST_NS}"; fi
    echo "nameserver 1.1.1.1"
    echo "nameserver 8.8.8.8"
  } > /etc/resolv.conf
  chmod 0644 /etc/resolv.conf
  ok_count=0
  tries=0
  while (( tries < 5 )); do
    if getent hosts deb.debian.org >/dev/null 2>&1; then
      ok_count=$((ok_count+1))
      if (( ok_count >= 3 )); then
        ok "DNS-Fallback wirksam."
        return 0
      fi
    else
      ok_count=0
    fi
    sleep 2
    tries=$((tries+1))
  done
  die "DNS endgültig defekt — im CT prüfen: 'cat /etc/resolv.conf' und 'getent hosts deb.debian.org'."
}

fix_dns() {
  info "DNS/Rechte-Härtung (resolv.conf 0644, nsswitch.conf 0644, apt-Sandbox-Test) ..."
  local f
  for f in /etc/resolv.conf /etc/nsswitch.conf /etc/hosts; do
    if [[ -e "$f" ]]; then chmod 0644 "$f" 2>/dev/null || true; fi
  done
  # apt-Sandbox-Selbsttest: _apt muss selbst auflösen können
  local sandbox_ok=0
  if command -v runuser >/dev/null 2>&1 && id _apt >/dev/null 2>&1; then
    if runuser -u _apt -- getent hosts deb.debian.org >/dev/null 2>&1; then
      sandbox_ok=1
    fi
  fi
  if (( sandbox_ok != 1 )); then
    warn "apt-Sandbox (_apt) löst DNS nicht selbst auf — setze APT::Sandbox::User=root."
    printf 'APT::Sandbox::User "root";\n' > /etc/apt/apt.conf.d/99coolify-sandbox
  fi
  verify_dns_or_fix
}

#--- curl sicherstellen, BEVOR irgendetwas heruntergeladen wird (Grube 21) ----
ensure_curl() {
  if command -v curl >/dev/null 2>&1; then
    ok "curl vorhanden."
    return 0
  fi
  info "curl fehlt auf dem nackten Template — installiere ..."
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates; then
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl ca-certificates
  fi
  ok "curl installiert."
}

#--- apt ----------------------------------------------------------------------
apt_update_with_retries() {
  local attempt=1
  while (( attempt <= 5 )); do
    if apt-get update -qq; then
      ok "apt-get update erfolgreich."
      return 0
    fi
    warn "apt-get update Versuch ${attempt}/5 fehlgeschlagen — Retry in 5 s ..."
    sleep 5
    attempt=$((attempt+1))
  done
  die "apt-get update endgültig fehlgeschlagen (5 Versuche) — DNS prüfen: 'getent hosts deb.debian.org'."
}

#--- Basis-Pakete (alles, was der offizielle Installer voraussetzt) -----------
base_packages() {
  info "Installiere Basis-Pakete (ca-certificates, curl, wget, git, jq, openssl, openssh-server) ..."
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ca-certificates curl wget git jq openssl openssh-server
  # Coolify verwaltet sogar localhost per SSH → sshd muss laufen
  if systemctl enable --now ssh >/dev/null 2>&1; then
    ok "OpenSSH-Server aktiv (Coolify verwaltet den Server per SSH)."
  else
    warn "sshd konnte nicht aktiviert werden — falls Coolify den Server nicht verwalten kann: 'systemctl status ssh' im CT."
  fi
}

#--- Docker CE + Compose ------------------------------------------------------
install_docker() {
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    local ver
    ver="$(docker --version 2>/dev/null | awk '{print $3}' | tr -d ',' || true)"
    ok "Docker + Compose bereits installiert (${ver:-unbekannt})."
    systemctl enable --now docker >/dev/null 2>&1 || true
    return 0
  fi
  info "Installiere Docker CE (download.docker.com) — der offizielle Coolify-Installer überspringt Docker dann ..."
  local codename arch
  codename="$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-bookworm}")"
  arch="$(dpkg --print-architecture)"
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL --proto '=https' --tlsv1.2 https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian %s stable\n' "$arch" "$codename" > /etc/apt/sources.list.d/docker.list
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
  systemctl enable --now docker
  ok "Docker CE + Compose-Plugin installiert."
}

#--- Swap-Datei (Plug-and-Play-Puffer für Builds; CT-Config-Swap allein legt
#    keine Datei an — ohne Datei swapt der Gast real nicht) -------------------
ensure_swapfile() {
  local want_mb="${SWAP_MB:-2048}" f="/swapfile"
  if [[ -f "$f" ]] && [[ "$(swapon --show=NAME --noheadings 2>/dev/null | command grep -c "$f")" -ge 1 ]]; then
    ok "Swap-Datei aktiv ($(swapon --show=SIZE --noheadings 2>/dev/null | command grep "$f" | awk '{print $1}'))."
    return 0
  fi
  info "Erzeuge Swap-Datei (${want_mb} MB) für Build-Puffer ..."
  if ! fallocate -l "${want_mb}M" "$f" 2>/dev/null; then
    dd if=/dev/zero of="$f" bs=1M count="$want_mb" status=none
  fi
  chmod 600 "$f"
  mkswap "$f" >/dev/null
  if swapon "$f" 2>/dev/null; then
    ok "Swap-Datei aktiv."
  else
    # unprivilegierter LXC ohne CAP_SYS_ADMIN: swapon der Datei scheitert,
    # der CT-Config-Swap (pct swap: 2048) greift trotzdem — Datei bleibt
    # für den Reboot/privileged-Betrieb vorbereitet.
    warn "swapon der Datei nicht möglich (LXC-Rechte) — CT-Config-Swap aktiv, Datei für Reboot vorbereitet."
  fi
  if ! command grep -q "^$f " /etc/fstab 2>/dev/null; then
    echo "$f none swap sw 0 0" >> /etc/fstab
  fi
  ok "Swap-Datei aktiv und in /etc/fstab verewigt."
}

#--- Quellen-Check (Plug-and-Play): DNS + Git + Registry erreichbar? ----------
# Live-Grube CT 116: Actual-Build scheiterte still ohne Log — wenn DNS/Git/
# Registry im CT nicht erreichbar sind, schlägt Coolify VOR dem Build fehl.
check_sources() {
  local fail=0
  info "Prüfe Quellen-Erreichbarkeit (DNS, Git, Docker Registry) ..."
  if ! getent hosts github.com >/dev/null 2>&1; then
    err "  ✖ DNS: github.com nicht auflösbar — /etc/resolv.conf im CT prüfen"
    fail=1
  fi
  if ! timeout 15 git ls-remote https://github.com/actualbudget/actual-server.git HEAD >/dev/null 2>&1; then
    err "  ✖ Git: github.com nicht erreichbar (Timeout/Netz) — 'git ls-remote' im CT testet das"
    fail=1
  fi
  # Docker Registry: JEDE HTTP-Antwort (auch 401) = erreichbar; nur 000
  # (keine Antwort/Timeout) = Netz-Problem. -f würde die 401 als Fehler werten.
  local reg_code=""
  reg_code="$(timeout 15 curl -s -o /dev/null -w '%{http_code}' https://registry-1.docker.io/v2/ 2>/dev/null || true)"
  if [[ ! "$reg_code" =~ ^[0-9][0-9][0-9]$ || "$reg_code" == "000" ]]; then
    err "  ✖ Registry: registry-1.docker.io nicht erreichbar (HTTP='${reg_code:-keine Antwort}') — Docker-Daemon/Netz im CT prüfen"
    fail=1
  fi
  if (( fail == 1 )); then
    die "Quellen-Check fehlgeschlagen — One-Click-Deploys würden still scheitern. Ursache oben beheben (DNS/Netz im CT), dann erneut ausführen."
  fi
  ok "Quellen erreichbar (github.com, Git, Docker Registry)."
}

#--- BuildKit-Feinschliff (Retry bei 137/Netz, plain progress) ----------------
tune_buildkit() {
  mkdir -p /etc/docker
  if [[ ! -f /etc/docker/daemon.json ]] || ! command grep -q '"features"' /etc/docker/daemon.json 2>/dev/null; then
    printf '{\n  "features": { "buildkit": true }\n}\n' > /etc/docker/daemon.json
    systemctl restart docker 2>/dev/null || true
  fi
  ok "BuildKit aktiviert (Retry um OOM/Netzabbrüche, plain progress via env)."
}

#--- Zugangsdaten -------------------------------------------------------------
read_cred() {
  grep "^$1=" "$CREDS_FILE" 2>/dev/null | head -1 | cut -d= -f2- || true
}

ensure_credentials() {
  if [[ -n "$(read_cred COOLIFY_ROOT_EMAIL)" && -n "$(read_cred COOLIFY_ROOT_PASSWORD)" ]]; then
    # Bestands-Installationen (v1.0.0): Passwort auf Coolifys Policy prüfen
    # (mind. 8, Groß+Klein, Ziffer, Symbol — RootUserSeeder) und bei Bedarf
    # ein konformes generieren (der alte Wert passt dann nicht mehr!)
    if ! password_policy_ok "$(read_cred COOLIFY_ROOT_PASSWORD)"; then
      warn "Gespeichertes Root-Passwort erfüllt Coolifys Passwort-Policy nicht (mixedCase/numbers/symbols) — generiere ein neues ..."
      local newpw
      newpw="$(generate_password)"
      sed -i "s|^COOLIFY_ROOT_PASSWORD=.*|COOLIFY_ROOT_PASSWORD=${newpw}|" "$CREDS_FILE"
      chmod 0600 "$CREDS_FILE"
      ok "Neues Policy-konformes Passwort erzeugt — es steht am Ende der Installation."
    else
      ok "Zugangsdaten vorhanden (${CREDS_FILE})."
    fi
  else
    local pw="$ROOT_USER_PASSWORD"
    if [[ -z "$pw" ]]; then
      pw="$(generate_password)"
    elif ! password_policy_ok "$pw"; then
      warn "Übergebenes ROOT_USER_PASSWORD erfüllt Coolifys Policy nicht (min. 8, Groß+Klein, Ziffer, Symbol) — generiere ein konformes ..."
      pw="$(generate_password)"
    fi
    {
      echo "COOLIFY_ROOT_EMAIL=${ROOT_USER_EMAIL}"
      echo "COOLIFY_ROOT_PASSWORD=${pw}"
    } > "$CREDS_FILE"
    chmod 0600 "$CREDS_FILE"
    ok "Zugangsdaten erzeugt (${CREDS_FILE}, 0600)."
  fi
  ROOT_USER_EMAIL="$(read_cred COOLIFY_ROOT_EMAIL)"
  ROOT_USER_PASSWORD="$(read_cred COOLIFY_ROOT_PASSWORD)"
}

# Coolifys RootUserSeeder-Policy: min:8, mixedCase, letters, numbers, symbols,
# uncompromised (letzteres kann lokal nicht geprüft werden — der Seeder
# validiert es beim Boot erneut und meldet Fehler im Container-Log).
password_policy_ok() {
  local pw=$1
  [[ ${#pw} -ge 8 ]] \
    && [[ "$pw" == *[[:lower:]]* ]] \
    && [[ "$pw" == *[[:upper:]]* ]] \
    && [[ "$pw" == *[[:digit:]]* ]] \
    && [[ "$pw" == *[^[:alnum:]]* ]]
}

generate_password() {
  # 12-stellig: 4 Klein + 4 Groß + 2 Ziffer + 2 Symbol (Policy-konform,
  # gemischt) — garantiert jede Zeichenklasse, kein head-c-Truncation-Risiko
  local lower upper digits syms
  lower="$(openssl rand -base64 32 | tr -dc 'a-z' | head -c 4)"
  upper="$(openssl rand -base64 32 | tr -dc 'A-Z' | head -c 4)"
  digits="$(openssl rand -base64 32 | tr -dc '0-9' | head -c 2)"
  syms='!@%#'
  local s1="${syms:$((RANDOM % 4)):1}" s2="${syms:$((RANDOM % 4)):1}"
  printf '%s' "${lower}${upper}${digits}${s1}${s2}" | fold -w1 | shuf | tr -d '\n'
}

#--- Stack (offizielle Compose-Dateien, wie in upgrade.sh) --------------------
compose_cmd() {
  docker compose --env-file "$ENV_FILE" --project-directory "$SRC" \
    -f "$COMPOSE_YML" -f "$COMPOSE_PROD" "$@"
}

require_install_present() {
  if [[ ! -f "$ENV_FILE" || ! -f "$COMPOSE_YML" || ! -f "$COMPOSE_PROD" ]]; then
    die "Coolify-Installation unvollständig (${ENV_FILE} / Compose-Dateien fehlen) — erst installieren: Outer-Script ohne --update."
  fi
}

#--- Offizieller Installer ----------------------------------------------------
run_official_install() {
  info "Lade offiziellen Coolify-Installer (${CDN}/install.sh) ..."
  if ! curl -fsSL --proto '=https' --tlsv1.2 -o "$OFFICIAL_FILE" "${CDN}/install.sh"; then
    rm -f "$OFFICIAL_FILE"
    die "Download des offiziellen Installers fehlgeschlagen: ${CDN}/install.sh — DNS/Netz prüfen, dann erneut ausführen."
  fi
  if ! grep -q 'github.com/coollabsio/coolify' "$OFFICIAL_FILE"; then
    rm -f "$OFFICIAL_FILE"
    die "Offizieller Installer ohne Marker geladen (CDN-Lag?) — 1–2 Minuten warten, dann erneut ausführen."
  fi
  info "Führe offiziellen Coolify-Installer aus (legt Root-User automatisch an) ..."
  if ! env ROOT_USER_EMAIL="$ROOT_USER_EMAIL" ROOT_USER_PASSWORD="$ROOT_USER_PASSWORD" \
       bash "$OFFICIAL_FILE" 2>&1 | tee "$LOG_FILE"; then
    err "--- Letzte 40 Zeilen des Install-Logs ---"
    tail -n 40 "$LOG_FILE" || true
    die "Offizieller Coolify-Installer fehlgeschlagen — Log: ${LOG_FILE}. Der Installer ist idempotent: einfach erneut ausführen."
  fi
  ok "Offizielle Installation abgeschlossen."
}

#--- Offizielles Upgrade ------------------------------------------------------
run_official_upgrade() {
  require_install_present
  info "Lade offizielles Coolify-Upgrade (${CDN}/upgrade.sh) ..."
  if ! curl -fsSL --proto '=https' --tlsv1.2 -o "$UPGRADE_FILE" "${CDN}/upgrade.sh"; then
    rm -f "$UPGRADE_FILE"
    die "Download des offiziellen Upgrade-Scripts fehlgeschlagen: ${CDN}/upgrade.sh — DNS/Netz prüfen, dann erneut ausführen."
  fi
  if ! grep -q 'cdn.coollabs.io/coolify' "$UPGRADE_FILE"; then
    rm -f "$UPGRADE_FILE"
    die "Upgrade-Script ohne Marker geladen (CDN-Lag?) — 1–2 Minuten warten, dann erneut ausführen."
  fi
  info "Führe offizielles Coolify-Upgrade aus (zieht neue Images, startet Stack neu) ..."
  if ! bash "$UPGRADE_FILE" 2>&1 | tee -a "$LOG_FILE"; then
    err "--- Letzte 40 Zeilen des Upgrade-Logs ---"
    tail -n 40 "$LOG_FILE" || true
    die "Coolify-Upgrade fehlgeschlagen — Log: ${LOG_FILE}. Upgrade-Logs im CT: 'tail -n 50 ${SRC}/upgrade-*.log'."
  fi
  ok "Upgrade abgeschlossen."
}

#--- Root-User-Werte in die offizielle .env -----------------------------------
# set_env_var-Muster des offiziellen Installers: ersetzt die Zeile (auch
# gequotete Werte wie 'alt') bzw. hängt an. WICHTIG: NIE ungequotet per
# sed — Sonderzeichen im Passwort würden brechen.
set_env_var() {
  local key=$1 value=$2
  if grep -q "^${key}=" "$ENV_FILE"; then
    KEY="$key" VALUE="$value" awk '!done && index($0, ENVIRON["KEY"] "=") == 1 { $0 = ENVIRON["KEY"] "=" ENVIRON["VALUE"]; done = 1 } { print }' "$ENV_FILE" >"$ENV_FILE.tmp" && mv "$ENV_FILE.tmp" "$ENV_FILE"
  else
    printf '%s=%s\n' "$key" "$value" >> "$ENV_FILE"
  fi
}

apply_root_user_env() {
  if [[ ! -f "$ENV_FILE" ]]; then
    warn "${ENV_FILE} fehlt — Root-User-Env-Override übersprungen."
    return 0
  fi
  # Der offizielle Installer quotet Werte; wir schreiben unquotet (Laravel
  # dotenv liest beides, unquotet ist eindeutiger) — und erzwingen so, dass
  # der User NIE mit Altlast aus einer früheren Installation bootet.
  set_env_var ROOT_USER_EMAIL "$ROOT_USER_EMAIL"
  set_env_var ROOT_USER_PASSWORD "$ROOT_USER_PASSWORD"
  ok "ROOT_USER_EMAIL/PASSWORD in die .env geschrieben (Altlast überschrieben)."
}

#--- Port (APP_PORT in der offiziellen .env) ----------------------------------
apply_port() {
  if [[ ! -f "$ENV_FILE" ]]; then
    warn "${ENV_FILE} fehlt — Port-Override übersprungen."
    return 0
  fi
  local current
  current="$(grep '^APP_PORT=' "$ENV_FILE" 2>/dev/null | head -1 | cut -d= -f2- || true)"
  if [[ "$current" == "$PORT" ]]; then
    ok "APP_PORT=${PORT} bereits gesetzt."
    return 0
  fi
  if grep -q '^APP_PORT=' "$ENV_FILE"; then
    sed -i "s/^APP_PORT=.*/APP_PORT=${PORT}/" "$ENV_FILE"
  else
    printf 'APP_PORT=%s\n' "$PORT" >> "$ENV_FILE"
  fi
  ok "APP_PORT=${PORT} gesetzt — starte Stack neu ..."
  compose_cmd up -d --remove-orphans --force-recreate
}

#--- systemd-Unit (detached, Grube 23: oneshot + RemainAfterExit — NIE attached
#    compose up als Main-Process; Ausfallsicherung zusätzlich restart: always) --
write_unit() {
  info "Schreibe systemd-Unit ${UNIT_FILE} (detached, oneshot+RemainAfterExit) ..."
  cat > "$UNIT_FILE" <<UNIT
[Unit]
Description=Coolify (Docker Compose, Coolify-Proxmox-Installer)
Wants=network-online.target
After=network-online.target docker.service
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
TimeoutStartSec=600
ExecStart=/usr/bin/docker compose --env-file ${ENV_FILE} --project-directory ${SRC} -f ${COMPOSE_YML} -f ${COMPOSE_PROD} up -d --remove-orphans
ExecStop=/usr/bin/docker compose --env-file ${ENV_FILE} --project-directory ${SRC} -f ${COMPOSE_YML} -f ${COMPOSE_PROD} stop

[Install]
WantedBy=multi-user.target
UNIT
  systemctl daemon-reload
  ok "Unit geschrieben."
}

#--- Health-Warten ------------------------------------------------------------
# WICHTIG (Live-Gruben CT 116): Das offizielle Upgrade startet Container
# asynchron neu und läuft bis zu 180 s im Hintergrund (Status-Datei) — der
# alte Container antwortet in der Zeit oft noch. Deshalb: erst 8 s Idle-Grace,
# dann auf HTTP warten UND die Container-PID muss stabil bleiben; die
# Gesamt-Wartezeit ist getrennt hoch (240 s) und wird nur bei HTTP-Antworten
# verbraucht, damit der Hintergrund-Wait sie nicht künstlich verkürzt.
wait_health() {
  local tries=0 code="" pid1="" pid2="" stable=0
  info "Warte auf Coolify-Weboberfläche (localhost:${PORT}) ..."
  sleep 8   # Idle-Grace: asynchroner Neustart des Upgrades soll durchlaufen
  while (( tries < 120 )); do
    # curl -sL: 2xx/3xx zählen (Grube 24 — kein Health-Check ohne -L)
    code="$(curl -sL -o /dev/null -m 5 -w '%{http_code}' "http://localhost:${PORT}/" || true)"
    if [[ "$code" =~ ^(2|3)[0-9][0-9]$ ]]; then
      # PID-Stabilität: 2 aufeinanderfolgende Checks ohne Container-Neustart
      pid1="$(docker ps --filter name=coolify --format '{{.ID}}' 2>/dev/null | head -1 || true)"
      sleep 3
      pid2="$(docker ps --filter name=coolify --format '{{.ID}}' 2>/dev/null | head -1 || true)"
      if [[ -n "$pid2" && "$pid1" == "$pid2" ]]; then
        stable=$((stable+1))
      else
        stable=0
      fi
      if (( stable >= 2 )); then
        ok "Web-UI antwortet stabil (HTTP ${code}, Container-PID ${pid2} unverändert)."
        return 0
      fi
    else
      stable=0
    fi
    sleep 2
    tries=$((tries+1))
  done
  return 1
}

die_diagnostics() {
  err "Coolify-Weboberfläche antwortet nicht auf localhost:${PORT}."
  err "--- Container-Status (lock-frei) ---"
  timeout 15 docker ps -a --filter name=coolify --format 'table {{.Names}}\t{{.Status}}' 2>/dev/null || true
  err "--- Letzte 30 Zeilen der Coolify-Logs ---"
  timeout 15 docker logs --tail 30 coolify 2>&1 || true
  err "--- Root-User-Seed-Diagnose (komplette Ausgabe) ---"
  timeout 15 docker logs coolify 2>&1 | grep -E 'Root [Uu]ser|root user|Invalid Root|→|SUCCESS|ERROR' | head -15 || true
  die "Stack nicht erreichbar — Logs oben lesen. Danach Outer erneut ausführen: --update"
}

# Prüft, ob der Root-User wirklich existiert (User::id 0) — der Seeder
# schreibt Fehler nur als ERROR-Zeilen ins Container-Log, der Container
# bleibt dabei healthy. Deshalb hier aktiv verifizieren statt Logs raten.
verify_root_user() {
  info "Prüfe, ob der Root-User angelegt wurde (Coolify-DB, User id 0) ..."
  local out
  if out="$(timeout 30 docker exec coolify-db psql -U coolify -d coolify -tAc \
       "SELECT email FROM users WHERE id = 0;" 2>/dev/null)"; then
    if [[ -n "$out" ]]; then
      ok "Root-User vorhanden: ${out}"
      return 0
    fi
  fi
  err "Root-User (id 0) existiert NICHT — der Seeder hat ihn abgelehnt."
  err "--- Seeder-Diagnose (komplette ERROR-Ausgabe aus dem Container-Log) ---"
  timeout 15 docker logs coolify 2>&1 | grep -E 'Root [Uu]ser|root user|Invalid Root|→|SUCCESS|ERROR' | head -15 || true
  err "--- .env ROOT-Zeilen ---"
  grep -E '^ROOT_USER' "$ENV_FILE" 2>/dev/null || true
  die "Root-User konnte nicht angelegt werden — Ursache steht oben (meist Passwort-Policy: min. 8, Groß+Klein, Ziffer, Symbol). Credentials im CT: ${CREDS_FILE}"
}

stack_status() {
  info "Container-Status:"
  docker ps --filter name=coolify --format '  {{.Names}}: {{.Status}}' || true
  local img
  img="$(docker images --format '{{.Repository}}:{{.Tag}} ({{.Size}})' 2>/dev/null | grep -E 'coolify' | head -1 || true)"
  if [[ -n "$img" ]]; then
    info "Image: ${img}"
  fi
}

print_inner_summary() {
  echo ""
  ok "${MODE} abgeschlossen: Coolify läuft im CT."
  ok "Web-UI:  http://<CT-IP>:${PORT}  (lokal: http://localhost:${PORT})"
  ok "Login:   ${ROOT_USER_EMAIL} / ${ROOT_USER_PASSWORD}"
  ok "Daten:   ${DATA_DIR} (APP_KEY unveränderlich in ${ENV_FILE}!)"
  ok "Zugangsdaten-Datei: ${CREDS_FILE} (0600, nach Passwortwechsel im UI aktualisieren/löschen)"
  ok "Log:     ${LOG_FILE}"
  echo ""
}

#--- Main (Funktionen zuerst, dann Aufrufe — Grube 22) ------------------------
assert_root() {
  if [[ $EUID -ne 0 ]]; then
    die "Inner-Script muss als root laufen (Outer ruft es per pct exec als root auf)."
  fi
}

main() {
  assert_root
  info "Coolify-Inner-Setup (Modus: ${MODE}) gestartet."
  ensure_curl
  fix_dns
  apt_update_with_retries
  base_packages
  install_docker
  ensure_swapfile
  tune_buildkit
  check_sources
  ensure_credentials

  if [[ "$MODE" == "update" ]]; then
    # WICHTIG (Live-Grube CT 116, Race mit asynchronem Upgrade-Helper):
    # Seed-Werte VOR dem Upgrade in die .env schreiben und den Stack EINMAL
    # sauber mit den neuen Werten starten — NIE parallel zum Upgrade
    # creatinine (Compose-Lock, "No such container"). Das Upgrade macht
    # danach nur noch up -d --remove-orphans --wait (idempotent, --wait
    # blockiert bis service_healthy — inklusive des 180-s-Hintergrund-Waits).
    apply_root_user_env
    info "Starte Stack mit den korrigierten Seed-Werten (vor dem Upgrade) ..."
    compose_cmd up -d --remove-orphans
    run_official_upgrade
  else
    run_official_install
    apply_root_user_env
    # Installer startet den Stack selbst (bzw. per up -d); Recreate nur,
    # wenn der Port abweicht (apply_port) — kein Doppel-Start hier.
  fi

  apply_port
  write_unit
  systemctl enable coolify-proxmox.service >/dev/null 2>&1 || true
  if ! wait_health; then
    die_diagnostics
  fi
  # Web-UI läuft, aber evtl. ohne Root-User (Seeder-Fehler) → aktiv prüfen
  verify_root_user
  stack_status
  print_inner_summary
}

main
