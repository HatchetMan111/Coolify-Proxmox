#!/usr/bin/env bash
#=============================================================================
# 🧪 Harness für Coolify-Proxmox
#-----------------------------------------------------------------------------
# Outer läuft gegen Mocks (pct/pveam/pvesh/pvesm/ip/curl), das Inner-Script
# läuft ECHT mit Pfad-Umschreibung (Gruben 14/15-Konvention). Läuft unter
# unshare -rm, damit die Root-Prüfung des Production-Scripts greift (Grube 15).
# Der offizielle Coolify-Installer wird im Inner durch ein Mock-Asset
# (assets/coolify-install.sh) ersetzt, das sich identisch verhält (.env mit
# APP_KEY, Compose-Dateien mit restart: always, Stack-Start via compose up).
#
# Gebrauchte Gruben-Regressionen:
#   - Grube 8:  bash -c "$0"-Fallback der Argumente
#   - Grube 10: --update/--status starten einen gestoppten CT selbst
#   - Grube 13: pct list Name = letzte Spalte
#   - Grube 23: KEINE attached-compose-Einheit (oneshot + lock-freies docker ps)
#   - Grube 24: Health-Curls IMMER mit -L (Mock liefert ohne -L einen 307)
#   - ZeitTracking: DNS-3er-Fenster + APT::Sandbox::User=root-Fallback
#   - NodeN8N:   apt-Retries + Inner-Versions-Marker (CDN-Lag-Guard)
#
# Aufruf: bash harness/run.sh            (alles)
#         HARNESS_KEEP=1 bash harness/run.sh [MUSTER]
#=============================================================================
set -uo pipefail
unset -f grep 2>/dev/null || true

REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
OUTER="$REPO/install/coolify.sh"
INNER_SRC="$REPO/install/coolify-inner.sh"

if [[ $EUID -ne 0 ]]; then
  exec unshare -rm bash "$0" "$@"
fi

PASS=0
FAIL=0
FAILED_MSGS=""
MKROOT="${MKROOT:-$(mktemp -d /tmp/coolify-harness.XXXXXX)}"
BIN_OUTER="$MKROOT/bin-outer"
BIN_INNER="$MKROOT/bin-inner"
SB="$MKROOT/sb"
STATE="$MKROOT/state"
ASSETS="$MKROOT/assets"
LOG="$MKROOT/last.log"
RC=0
ARGS=()
CASE=""
HARCH="$(dpkg --print-architecture 2>/dev/null || echo amd64)"

cleanup() {
  if [[ "${HARNESS_KEEP:-0}" == "1" ]]; then
    echo "HARNESS_KEEP=1 — Mock-Root behalten: $MKROOT"
  else
    rm -rf "$MKROOT"
  fi
}
trap cleanup EXIT

mkdir -p "$BIN_OUTER" "$BIN_INNER" "$STATE" "$ASSETS"

#--- Reale Tools verlinken (env -i umgeht Profil-Exporte wie grep→ugrep) ------
link_real() {
  local dir=$1 tool=$2 real
  real="$(env -i bash -c "PATH=/usr/bin:/bin command -v '$tool'" 2>/dev/null || true)"
  if [[ -n "$real" && "$real" != "$tool" && -f "$real" ]]; then
    ln -sf "$real" "$dir/$tool"
  fi
}
REAL_TOOLS=(bash cat grep sed awk cut head tail sort tr cp mv rm mkdir mktemp chmod install basename dirname env tee timeout dpkg readlink uname id stat touch sleep openssl fold shuf fallocate mkswap swapon free git dd)
for t in "${REAL_TOOLS[@]}"; do
  link_real "$BIN_OUTER" "$t"
  link_real "$BIN_INNER" "$t"
done
# sleep als No-op (schnelle Läufe) — VORHER rm -f, sonst wird das REAL-Binary trunciert!
for dir in "$BIN_OUTER" "$BIN_INNER"; do
  rm -f "$dir/sleep"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/sleep"
  chmod +x "$dir/sleep"
done

#--- Mocks ---------------------------------------------------------------------
write_mock() { # $1 = dir, $2 = name, stdin = Inhalt
  local dir=$1 name=$2
  rm -f "$dir/$name"
  cat > "$dir/$name"
  chmod +x "$dir/$name"
}

# pct-Mock (Outer)
write_mock "$BIN_OUTER" pct <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
SB="$MK/sb"
mkdir -p "$ST"
rw() {
  local a=$1
  a="${a//\/var\/log\/coolify-setup.log/$SB/var/log/coolify-setup.log}"
  a="${a//\/tmp\/coolify-install.sh/$SB/tmp/coolify-install.sh}"
  a="${a//\/tmp\/coolify-upgrade.sh/$SB/tmp/coolify-upgrade.sh}"
  a="${a//\/data\/coolify/$SB/data/coolify}"
  a="${a//\/etc\/systemd\/system/$SB/etc/systemd/system}"
  a="${a//\/root\/coolify-inner.sh/$SB/root/coolify-inner.sh}"
  a="${a//\/root\/.coolify-proxmox-credentials/$SB/root/.coolify-proxmox-credentials}"
  a="${a//\/swapfile/$SB/swapfile}"
  a="${a//\/etc\/fstab/$SB/etc/fstab}"
  if [[ "$a" == "/root" ]]; then a="$SB/root"; fi
  printf '%s' "$a"
}
cmd="${1:-}"; shift 2>/dev/null || true
printf '%s %s\n' "$cmd" "$*" >> "$ST/pct-calls.txt"
case "$cmd" in
  list)
    cat "$ST/pct-list.txt" 2>/dev/null || printf 'VMID Status Lock Name\n'
    ;;
  create)
    printf '%s\n' "$*" >> "$ST/pct-create-args.txt"
    id="${1:-}"
    if ! grep -q "^$id " "$ST/pct-list.txt" 2>/dev/null; then
      if [[ "${COOLIFY_FAIL_SPAWN:-0}" == "1" ]]; then
        # bekannte pct-Grube: create exit 0, CT startet aber nie
        printf '%s stopped  coolify\n' "$id" >> "$ST/pct-list.txt"
      else
        printf '%s running  coolify\n' "$id" >> "$ST/pct-list.txt"
      fi
    fi
    if [[ "${COOLIFY_FAIL_CREATE:-0}" == "1" ]]; then
      echo "mock: pct create fehlgeschlagen" >&2
      exit 1
    fi
    exit 0
    ;;
  push)
    src="${2:-}"; dest="${3:-}"
    d="$(rw "$dest")"
    mkdir -p "$(dirname "$d")"
    if [[ "$dest" == *coolify-inner.sh* ]]; then
      sed -e "s|/var/log/coolify-setup.log|$SB/var/log/coolify-setup.log|g" \
          -e "s|/tmp/coolify-install.sh|$SB/tmp/coolify-install.sh|g" \
          -e "s|/tmp/coolify-upgrade.sh|$SB/tmp/coolify-upgrade.sh|g" \
          -e "s|/data/coolify|$SB/data/coolify|g" \
          -e "s|/etc/systemd/system|$SB/etc/systemd/system|g" \
          -e "s|/etc/resolv.conf|$SB/etc/resolv.conf|g" \
          -e "s|/etc/nsswitch.conf|$SB/etc/nsswitch.conf|g" \
          -e "s|/etc/hosts|$SB/etc/hosts|g" \
          -e "s|/etc/os-release|$SB/etc/os-release|g" \
          -e "s|/etc/apt|$SB/etc/apt|g" \
          -e "s|/swapfile|$SB/swapfile|g" \
          -e "s|/etc/fstab|$SB/etc/fstab|g" \
          -e "s|/etc/docker|$SB/etc/docker|g" \
          -e "s|/root/.coolify-proxmox-credentials|$SB/root/.coolify-proxmox-credentials|g" \
          -e "s|/root/coolify-inner.sh|$SB/root/coolify-inner.sh|g" \
          "$src" > "$d"
    else
      cp "$src" "$d"
    fi
    if [[ "${COOLIFY_FAIL_PUSH:-0}" == "1" ]]; then
      echo "mock: pct push fehlgeschlagen" >&2
      exit 1
    fi
    exit 0
    ;;
  status)
    id="${1:-}"
    row="$(awk -v id="$id" '$1==id {print $2}' "$ST/pct-list.txt" 2>/dev/null || true)"
    printf 'status: %s\n' "${row:-unknown}"
    exit 0
    ;;
  start)
    id="${1:-}"
    if [[ -f "$ST/pct-list.txt" ]]; then
      sed -i "s/^$id .*/$id running  coolify/" "$ST/pct-list.txt"
    fi
    exit 0
    ;;
  stop)
    id="${1:-}"
    if [[ -f "$ST/pct-list.txt" ]]; then
      sed -i "s/^$id .*/$id stopped  coolify/" "$ST/pct-list.txt"
    fi
    exit 0
    ;;
  destroy)
    id="${1:-}"
    if [[ -f "$ST/pct-list.txt" ]]; then
      grep -v "^$id " "$ST/pct-list.txt" > "$ST/pct-list.txt.tmp" || true
      mv "$ST/pct-list.txt.tmp" "$ST/pct-list.txt"
    fi
    exit 0
    ;;
  exec)
    id="${1:-}"; shift
    if [[ "${1:-}" == "--" ]]; then shift; fi
    if [[ "${1:-}" == "env" ]]; then shift; fi
    envs=()
    while [[ $# -gt 0 && "$1" == *"="* && "$1" != -* ]]; do
      envs+=("$1"); shift
    done
    for e in "${envs[@]}"; do
      k="${e%%=*}"; v="${e#*=}"
      export "$k=$(rw "$v")"
    done
    cmdword="${1:-}"; shift 2>/dev/null || true
    case "$cmdword" in
      bash)
        script="${2:-}"
        if [[ "$script" == *coolify-inner.sh* ]]; then
          printf 'exec-inner\n' >> "$ST/pct-calls.txt"
          if [[ ! -f "$SB/root/coolify-inner.sh" ]]; then
            echo "HARNESS: Inner fehlt unter $SB/root/coolify-inner.sh (push fehlgeschlagen?)" >&2
            exit 1
          fi
          exec env PATH="$MK/bin-inner" bash "$SB/root/coolify-inner.sh"
        fi
        echo "HARNESS: unerwartetes bash -c: $script" >&2
        exit 2
        ;;
      hostname)
        printf '10.0.0.42 '
        exit 0
        ;;
      mkdir)
        dirs=()
        for a in "$@"; do dirs+=("$(rw "$a")"); done
        /usr/bin/mkdir -p "${dirs[@]}"
        exit 0
        ;;
      tail)
        targs=()
        for a in "$@"; do targs+=("$(rw "$a")"); done
        /usr/bin/tail "${targs[@]}" 2>/dev/null
        exit 0
        ;;
      cat)
        c="$(rw "${1:-}")"
        /bin/cat "$c" 2>/dev/null
        exit 0
        ;;
      getent|systemctl|docker|curl|timeout)
        exec env PATH="$MK/bin-inner" "$cmdword" "$@"
        ;;
      *)
        echo "HARNESS: unbekannter exec-Befehl: $cmdword $*" >&2
        exit 2
        ;;
    esac
    ;;
  *) exit 0 ;;
esac
MOCK

# pveam-Mock (Outer)
write_mock "$BIN_OUTER" pveam <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
ST="$(dirname "$HS")/state"
mkdir -p "$ST"
cmd="${1:-}"; shift 2>/dev/null || true
case "$cmd" in
  list)
    if [[ "${COOLIFY_PVEAM_EMPTY:-0}" == "1" ]]; then exit 0; fi
    printf 'local  vztmpl/debian-13-standard_13.6-1_amd64.tar.zst  220.00MB\n'
    printf 'local  vztmpl/debian-13-standard_13.6-1_arm64.tar.zst  215.00MB\n'
    printf 'local  vztmpl/debian-12-standard_12.7-1_amd64.tar.zst  290.00MB\n'
    printf 'local  vztmpl/debian-12-standard_12.7-1_arm64.tar.zst  285.00MB\n'
    ;;
  available)
    printf 'system  vztmpl/debian-13-standard_13.6-1_amd64.tar.zst  220.00MB\n'
    printf 'system  vztmpl/debian-13-standard_13.6-1_arm64.tar.zst  215.00MB\n'
    ;;
  update) exit 0 ;;
  download)
    printf 'download %s\n' "$*" >> "$ST/pveam-calls.txt"
    exit 0
    ;;
  *) exit 0 ;;
esac
MOCK

# pvesh-Mock (Outer)
write_mock "$BIN_OUTER" pvesh <<'MOCK'
#!/usr/bin/env bash
cmd="${1:-}"
path="${2:-}"
if [[ "$cmd" == "get" && "$path" == "/cluster/nextid" ]]; then
  if [[ "${COOLIFY_PVEH_FAIL:-0}" == "1" ]]; then exit 1; fi
  echo "150"
  exit 0
fi
exit 0
MOCK

# pvesm-Mock (Outer)
write_mock "$BIN_OUTER" pvesm <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-}" == "status" ]]; then
  printf 'Name Type Total Used Available Percent Active\n'
  printf 'local-lvm lvmthin 8589934592 1073741824 7516192768 12.5%% 1\n'
  printf 'local dir 8589934592 1073741824 7516192768 12.5%% 1\n'
fi
exit 0
MOCK

# ip-Mock (Outer)
write_mock "$BIN_OUTER" ip <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-}" == "link" ]]; then
  printf '3: %s: <BROADCAST,MULTICAST,UP,LOWER_UP>\n' "${3:-vmbr0}"
fi
exit 0
MOCK

# curl-Mock (Outer+Inner; Grube 24: ohne -L kommt ein 307)
write_mock "$BIN_OUTER" curl <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
MK="$(dirname "$HS")"
ST="$MK/state"
mkdir -p "$ST"
printf '%s\n' "$*" >> "$ST/curl-calls.txt"
has_L=0; dest=""; url=""; prev_o=0
for a in "$@"; do
  if [[ "$prev_o" == "1" ]]; then dest="$a"; prev_o=0; continue; fi
  if [[ "$a" == -* && "$a" == *L* ]]; then has_L=1; continue; fi
  case "$a" in
    -o) prev_o=1 ;;
    http:*|https:*) url="$a" ;;
  esac
done
case "$url" in
  *raw.githubusercontent.com*)
    if [[ "${COOLIFY_CURL_LAG:-0}" == "1" ]]; then
      printf '502 Bad Gateway\n' > "$dest"
      exit 0
    fi
    src="$MK/assets/$(basename "$url")"
    if [[ -f "$src" ]]; then
      cp "$src" "$dest"
      exit 0
    fi
    exit 22
    ;;
  *cdn.coollabs.io/coolify/install.sh*)
    if [[ "${COOLIFY_CDN_LAG:-0}" == "1" ]]; then
      printf '502 Bad Gateway\n' > "$dest"
      exit 0
    fi
    src="$MK/assets/coolify-install.sh"
    if [[ -f "$src" ]]; then cp "$src" "$dest"; exit 0; fi
    exit 22
    ;;
  *cdn.coollabs.io/coolify/upgrade.sh*)
    if [[ "${COOLIFY_CDN_LAG:-0}" == "1" ]]; then
      printf '502 Bad Gateway\n' > "$dest"
      exit 0
    fi
    src="$MK/assets/coolify-upgrade.sh"
    if [[ -f "$src" ]]; then cp "$src" "$dest"; exit 0; fi
    exit 22
    ;;
  *download.docker.com*)
    printf 'MOCK-GPG-KEY\n' > "$dest"
    exit 0
    ;;
  *registry-1.docker.io*)
    # 401 = Registry erreichbar (erwartet); 000 = Netz-Problem (Test unten)
    printf '%s' "${COOLIFY_REGISTRY_CODE:-401}"
    exit 0
    ;;
  *localhost*|*10.0.0.42*)
    if [[ -f "$ST/healthy" ]]; then
      if [[ "$has_L" == "1" ]]; then printf '200'; else printf '307'; fi
      exit 0
    fi
    printf '000'
    exit 7
    ;;
  *) exit 0 ;;
esac
MOCK
cp "$BIN_OUTER/curl" "$BIN_INNER/curl"

# apt-get-Mock (Inner)
write_mock "$BIN_INNER" apt-get <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
ST="$(dirname "$HS")/state"
mkdir -p "$ST"
sub=""; pkgs=()
for a in "$@"; do
  case "$a" in
    -*) continue ;;
    *)
      if [[ -z "$sub" ]]; then sub="$a"; else pkgs+=("$a"); fi
      ;;
  esac
done
case "$sub" in
  update)
    cnt="$(cat "$ST/apt-update-count" 2>/dev/null || echo 0)"
    cnt=$((cnt+1))
    printf '%s\n' "$cnt" > "$ST/apt-update-count"
    if [[ "${COOLIFY_FAIL_APT_UPDATE:-0}" == "1" ]]; then exit 1; fi
    if [[ -n "${COOLIFY_FAIL_APT_UPDATE_N:-}" ]] && [[ "$cnt" -le "${COOLIFY_FAIL_APT_UPDATE_N}" ]]; then exit 1; fi
    exit 0
    ;;
  install)
    printf '%s\n' "$*" >> "$ST/apt-calls.txt"
    if [[ "${COOLIFY_FAIL_DOCKER_INSTALL:-0}" == "1" ]] && printf '%s\n' "$*" | grep -q docker-ce; then
      echo "mock: apt-get install docker-ce fehlgeschlagen" >&2
      exit 1
    fi
    exit 0
    ;;
  *) exit 0 ;;
esac
MOCK

# docker-Mock (Inner)
write_mock "$BIN_INNER" docker <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
ST="$(dirname "$HS")/state"
mkdir -p "$ST"
if [[ "${COOLIFY_HIDE_DOCKER:-0}" == "1" ]]; then
  # simuliert nacktes Template: nur die Existenz-Checks schlagen fehl,
  # NACH der Installation verhält sich der Mock normal
  case "$*" in
    --version|"compose version") exit 127 ;;
  esac
fi
printf '%s\n' "$*" >> "$ST/docker-calls.txt"
case "${1:-}" in
  --version) printf 'Docker version 27.3.1, mock\n'; exit 0 ;;
  ps)
    if [[ -f "$ST/healthy" ]]; then
      printf 'coolify  Up 1 minute\ncoolify-db  Up 1 minute\n'
      # docker ps --format {{.ID}} (PID-Stabilitätscheck in wait_health)
      if [[ " $* " == *"{{.ID}}"* ]]; then
        idf="$ST/container-id"
        if [[ ! -f "$idf" ]]; then
          printf 'a1b2c3d4e5f6\n' > "$idf"
        fi
        cat "$idf"
      fi
    fi
    exit 0
    ;;
  images) printf 'registry.coollabs.io/coollabsio/coolify:latest  1.2GB\n'; exit 0 ;;
  logs)
    if [[ "${COOLIFY_ROOT_USER_MISSING:-0}" == "1" ]]; then
      printf '  ERROR  Invalid Root User Environment Variables\n  → The password must contain at least one uppercase and one lowercase letter, one number and one symbol.\n'
    fi
    exit 0
    ;;
  exec)
    if [[ "${COOLIFY_ROOT_USER_MISSING:-0}" == "1" ]]; then
      echo "mock: psql root-user-verify" >&2
      exit 1
    fi
    printf 'admin@coolify.lan\n'
    exit 0
    ;;
  compose)
    shift
    while [[ $# -gt 0 ]]; do
      case "$1" in
        -f|--env-file|--project-directory) shift 2 ;;
        *) break ;;
      esac
    done
    sub="${1:-}"; shift 2>/dev/null || true
    case "$sub" in
      version) printf 'Docker Compose version v2.39.1 (mock)\n'; exit 0 ;;
      pull)
        if [[ "${COOLIFY_FAIL_PULL:-0}" == "1" ]]; then
          echo "mock: pull fehlgeschlagen" >&2
          exit 1
        fi
        exit 0
        ;;
      up)
        printf '%s\n' "compose up $*" >> "$ST/docker-compose-calls.txt"
        if [[ " $* " == *" -d "* ]]; then
          touch "$ST/healthy"
        fi
        exit 0
        ;;
      down)
        printf '%s\n' "compose down" >> "$ST/docker-compose-calls.txt"
        rm -f "$ST/healthy"
        exit 0
        ;;
      ps) printf 'coolify  Up\n'; exit 0 ;;
      *) exit 0 ;;
    esac
    ;;
  *) exit 0 ;;
esac
MOCK

# systemctl-Mock (Inner)
write_mock "$BIN_INNER" systemctl <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
ST="$(dirname "$HS")/state"
mkdir -p "$ST"
printf '%s\n' "$*" >> "$ST/systemctl-calls.txt"
case "$*" in
  *"is-active docker"*)
    if [[ "${COOLIFY_FAIL_DOCKER_ACTIVE:-0}" == "1" ]]; then echo "activating"; exit 3; fi
    echo "active"; exit 0
    ;;
  *"daemon-reload"*) exit 0 ;;
  *"enable --now ssh"*) exit 0 ;;
  *"enable --now docker"*) exit 0 ;;
  *"enable coolify-proxmox.service"*) touch "$ST/unit-enabled"; exit 0 ;;
  *) exit 0 ;;
esac
MOCK

# getent-Mock (Inner; DNS-3er-Fenster-Regression)
write_mock "$BIN_INNER" getent <<'MOCK'
#!/usr/bin/env bash
HS="$(dirname "$(readlink -f "$0")")"
ST="$(dirname "$HS")/state"
mkdir -p "$ST"
cnt="$(cat "$ST/getent-count" 2>/dev/null || echo 0)"
cnt=$((cnt+1))
printf '%s\n' "$cnt" > "$ST/getent-count"
if [[ -n "${COOLIFY_DNS_FAIL_FIRST_N:-}" ]] && [[ "$cnt" -le "${COOLIFY_DNS_FAIL_FIRST_N}" ]]; then
  exit 1
fi
exit 0
MOCK

# runuser-Mock (Inner; apt-Sandbox-Fallback)
write_mock "$BIN_INNER" runuser <<'MOCK'
#!/usr/bin/env bash
if [[ "${COOLIFY_FAIL_RUNUSER:-0}" == "1" ]]; then
  echo "mock: runuser _apt schlägt fehl" >&2
  exit 1
fi
exit 0
MOCK

# id-Mock (Inner: _apt existiert)
write_mock "$BIN_INNER" id <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK

# fallocate/mkswap/swapon-Mock (Inner; Swap-Datei v1.0.4)
write_mock "$BIN_INNER" fallocate <<'MOCK'
#!/usr/bin/env bash
# Größer-als-Check: Datei muss mind. die gewünschte Größe haben
want="${2:-0}"; want="${want%M}"
f="${1:-}"
if [[ -f "$f" ]]; then
  have=$(stat -c %s "$f" 2>/dev/null || echo 0)
  have=$((have / 1024 / 1024))
  if (( have >= want )); then exit 0; fi
fi
exit 1
MOCK
write_mock "$BIN_INNER" mkswap <<'MOCK'
#!/usr/bin/env bash
exit 0
MOCK
write_mock "$BIN_INNER" swapon <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-}" == "--show=NAME" ]]; then
  if [[ -f "${COOLIFY_SWAP_ACTIVE:-/nonexistent}" ]]; then cat "${COOLIFY_SWAP_ACTIVE}"; fi
  exit 0
fi
if [[ "${1:-}" == "--show=SIZE" ]]; then
  printf '2097152\t\n'
  exit 0
fi
printf '%s\n' "$1" > "${COOLIFY_SWAP_ACTIVE:-/dev/null}"
exit 0
MOCK

# free-Mock (Inner; RAM-Anzeige)
write_mock "$BIN_INNER" free <<'MOCK'
#!/usr/bin/env bash
printf '               total        used        free      shared  buff/cache   available\n'
printf 'Mem:           6144         591        4000         284         768        5504\n'
printf 'Swap:          2048           0        2048\n'
MOCK

# git-Mock (Inner; Quellen-Check)
write_mock "$BIN_INNER" git <<'MOCK'
#!/usr/bin/env bash
if [[ "${1:-}" == "ls-remote" ]]; then
  if [[ "${COOLIFY_SOURCES_FAIL:-0}" == "1" ]]; then
    echo "mock: git ls-remote fehlgeschlagen" >&2
    exit 1
  fi
  exit 0
fi
exit 0
MOCK

#--- Mock-Assets: OFFIZIELLE Coolify-Scripts (CDN) ----------------------------
# Verhalten wie die Originale: .env mit APP_KEY + ROOT_USER-Seed, Compose-Dateien
# (restart: always), Stack-Start. Marker-Zeile = regressionsgesicherter Guard.
write_mock_asset() { # $1 = name
  rm -f "$ASSETS/$1"
  cat > "$ASSETS/$1"
}

make_official_assets() {
  write_mock_asset coolify-install.sh <<'ASSET'
#!/usr/bin/env bash
# MOCK des offiziellen Coolify-Install-Scripts
# Original: https://github.com/coollabsio/coolify/blob/v4.x/scripts/install.sh
set -e
if [[ "${COOLIFY_FAIL_OFFICIAL:-0}" == "1" ]]; then
  echo "mock: official installer failed (simulierter Fehler)" >&2
  exit 1
fi
SRC="@SB@/data/coolify/source"
mkdir -p "$SRC" "@SB@/data/coolify/applications" "@SB@/data/coolify/databases" \
         "@SB@/data/coolify/backups" "@SB@/data/coolify/logs" "@SB@/data/coolify/ssh/keys"
cat > "$SRC/.env" <<EOF
APP_ID=mock-app-id
APP_KEY=base64:MOCKAPPKEY==
APP_PORT=8000
ROOT_USER_EMAIL=${ROOT_USER_EMAIL:-}
ROOT_USER_PASSWORD=${ROOT_USER_PASSWORD:-}
EOF
cat > "$SRC/docker-compose.yml" <<'YML'
services:
  coolify:
    image: "registry.coollabs.io/coollabsio/coolify:latest"
    container_name: coolify
    restart: always
    ports:
      - "${APP_PORT:-8000}:8080"
  postgres:
    image: "postgres:15-alpine"
    container_name: coolify-db
    restart: always
  redis:
    image: "redis:7-alpine"
    container_name: coolify-redis
    restart: always
YML
cp "$SRC/docker-compose.yml" "$SRC/docker-compose.prod.yml"
docker compose --env-file "$SRC/.env" --project-directory "$SRC" \
  -f "$SRC/docker-compose.yml" -f "$SRC/docker-compose.prod.yml" \
  up -d --remove-orphans
echo " - Coolify is ready! (mock)"
ASSET
  sed -i "s|@SB@|$SB|g" "$ASSETS/coolify-install.sh"

  write_mock_asset coolify-upgrade.sh <<'ASSET'
#!/usr/bin/env bash
# MOCK des offiziellen Coolify-Upgrade-Scripts (Quelle: cdn.coollabs.io/coolify)
set -e
if [[ "${COOLIFY_FAIL_UPGRADE:-0}" == "1" ]]; then
  echo "mock: upgrade failed (simulierter Fehler)" >&2
  exit 1
fi
SRC="@SB@/data/coolify/source"
docker compose --env-file "$SRC/.env" --project-directory "$SRC" \
  -f "$SRC/docker-compose.yml" -f "$SRC/docker-compose.prod.yml" \
  up -d --remove-orphans
echo "Upgrade complete (mock)"
ASSET
  sed -i "s|@SB@|$SB|g" "$ASSETS/coolify-upgrade.sh"
}

#--- Harness-Infrastruktur -----------------------------------------------------
reset_case() {
  rm -rf "$SB" "$STATE"
  mkdir -p "$SB/root" "$SB/tmp" "$SB/data/coolify/source" \
    "$SB/etc/systemd/system" "$SB/etc/apt/apt.conf.d" "$SB/etc/apt/keyrings" \
    "$SB/etc/apt/sources.list.d" "$SB/var/log" "$SB/etc" "$STATE"
  printf 'NAME="Debian GNU/Linux"\nVERSION_ID="13"\nVERSION_CODENAME="trixie"\nID=debian\n' > "$SB/etc/os-release"
  printf 'nameserver 192.168.178.111\n' > "$SB/etc/resolv.conf"
  printf 'VMID Status Lock Name\n' > "$STATE/pct-list.txt"
  cp "$INNER_SRC" "$ASSETS/coolify-inner.sh"
  make_official_assets
  ARGS=()
  RC=0
}

set_list() { # $@ = CT-Zeilen im Format "VMID Status Lock Name"
  printf 'VMID Status Lock Name\n' > "$STATE/pct-list.txt"
  local row
  for row in "$@"; do
    printf '%s\n' "$row" >> "$STATE/pct-list.txt"
  done
}

seed_coolify_install() { # simuliert: Coolify ist im CT bereits installiert
  mkdir -p "$SB/data/coolify/source" "$SB/root"
  printf 'APP_ID=mock-app-id\nAPP_KEY=base64:MOCKAPPKEY==\nAPP_PORT=8000\n' > "$SB/data/coolify/source/.env"
  cat > "$SB/data/coolify/source/docker-compose.yml" <<'YML'
services:
  coolify:
    image: "registry.coollabs.io/coollabsio/coolify:latest"
    container_name: coolify
    restart: always
    ports:
      - "${APP_PORT:-8000}:8080"
YML
  cp "$SB/data/coolify/source/docker-compose.yml" "$SB/data/coolify/source/docker-compose.prod.yml"
  # Default = Policy-konform (Groß/Klein/Ziffer/Symbol); Tests mit Altlast
  # überschreiben die Credentials-Datei gezielt (siehe C26)
  printf 'COOLIFY_ROOT_EMAIL=admin@coolify.lan\nCOOLIFY_ROOT_PASSWORD=SeededPass1!\n' > "$SB/root/.coolify-proxmox-credentials"
  chmod 0600 "$SB/root/.coolify-proxmox-credentials"
}

run_outer() { # $@ = zusätzliche Umgebungsvariablen
  env -i PATH="$BIN_OUTER" HOME="$MKROOT/home" COOLIFY_ASSET_DIR="$ASSETS" "$@" \
    bash "$OUTER" "${ARGS[@]}" > "$LOG" 2>&1
  RC=$?
  cp "$LOG" "$MKROOT/log-$CASE.log" 2>/dev/null || true
}

run_outer_download() { # ohne COOLIFY_ASSET_DIR → fetch_asset läuft über curl-Mock; $@ = Env
  env -i PATH="$BIN_OUTER" HOME="$MKROOT/home" "$@" \
    bash "$OUTER" "${ARGS[@]}" > "$LOG" 2>&1
  RC=$?
  cp "$LOG" "$MKROOT/log-$CASE.log" 2>/dev/null || true
}

ok_a() { PASS=$((PASS+1)); }
fail_a() {
  FAIL=$((FAIL+1))
  FAILED_MSGS+="  ✖ [$CASE] $1
"
  echo "  ✖ [$CASE] $1"
}
a() { # Muster (grep -F) in Datei/Log erwarten
  local p=$1 f="${2:-$LOG}"
  if [[ ! -f "$f" ]]; then fail_a "Datei fehlt (grep unmöglich): $f"; return 0; fi
  if grep -Fq -- "$p" "$f"; then ok_a; else fail_a "erwartet in $f: '$p'"; fi
}
a_no() {
  local p=$1 f="${2:-$LOG}"
  if [[ ! -f "$f" ]]; then ok_a; return 0; fi
  if grep -Fq -- "$p" "$f"; then fail_a "unerwartet gefunden in $f: '$p'"; else ok_a; fi
}
a_file() { if [[ -f "$1" ]]; then ok_a; else fail_a "Datei fehlt: $1"; fi; }
a_no_file() { if [[ -f "$1" ]]; then fail_a "Datei sollte fehlen: $1"; else ok_a; fi; }
a_exit0() {
  if [[ "$RC" == "0" ]]; then ok_a; else fail_a "Exit=$RC (erwartet 0) — Log-Auszug:"; tail -n 25 "$LOG" | sed 's/^/      /'; fi
}
a_fail() {
  if [[ "$RC" != "0" ]]; then ok_a; else fail_a "erwartete Fehler-Exit, aber Exit=0"; fi
}
section() { echo "▶ $*"; }

#==============================================================================
# C1: Frisch-Installation (Einzeiler ohne Argumente)
#==============================================================================
section "C1: Frisch-Installation"
CASE="C1-frisch"; reset_case
run_outer
cp "$LOG" "$MKROOT/c1-debug.log"
a_exit0
A="$STATE/pct-create-args.txt"
a "--hostname coolify" "$A"
a "nesting=1,keyctl=1" "$A"
a "--onboot 1" "$A"
a "--unprivileged 1" "$A"
a "--memory 6144" "$A"
a "--cores 2" "$A"
a "local-lvm:20" "$A"
a "ip=dhcp" "$A"
a "firewall=0" "$A"
a "150 local:vztmpl/debian-13-standard" "$A"
a "_${HARCH}.tar.zst" "$A"
a_no "_arm64" "$A"
a "push" "$STATE/pct-calls.txt"
a "exec-inner" "$STATE/pct-calls.txt"
a "docker ps" "$STATE/pct-calls.txt"
a_file "$SB/root/coolify-inner.sh"
a_file "$SB/data/coolify/source/.env"
a_file "$SB/data/coolify/source/docker-compose.yml"
a_file "$SB/data/coolify/source/docker-compose.prod.yml"
a "APP_KEY=base64:MOCKAPPKEY==" "$SB/data/coolify/source/.env"
a "APP_PORT=8000" "$SB/data/coolify/source/.env"
a "ROOT_USER_EMAIL=admin@coolify.lan" "$SB/data/coolify/source/.env"
a "ROOT_USER_PASSWORD=" "$SB/data/coolify/source/.env"
a_no "ROOT_USER_PASSWORD='" "$SB/data/coolify/source/.env"
a "restart: always" "$SB/data/coolify/source/docker-compose.yml"
a_file "$SB/root/.coolify-proxmox-credentials"
p="$(stat -c %a "$SB/root/.coolify-proxmox-credentials" 2>/dev/null || echo 0)"
if [[ "$p" == "600" ]]; then ok_a; else fail_a "Credentials-Perms=$p (erwartet 600)"; fi
PW="$(grep '^COOLIFY_ROOT_PASSWORD=' "$SB/root/.coolify-proxmox-credentials" | cut -d= -f2-)"
if [[ -n "$PW" ]] && (( ${#PW} >= 12 )); then ok_a; else fail_a "generiertes Passwort zu kurz/leer: '$PW'"; fi
a "Login:" "$LOG"
a "$PW" "$LOG"
a "admin@coolify.lan" "$LOG"
a "Type=oneshot" "$SB/etc/systemd/system/coolify-proxmox.service"
a "RemainAfterExit=yes" "$SB/etc/systemd/system/coolify-proxmox.service"
a "up -d --remove-orphans" "$SB/etc/systemd/system/coolify-proxmox.service"
a "docker-compose.prod.yml" "$SB/etc/systemd/system/coolify-proxmox.service"
a "/usr/bin/docker compose" "$SB/etc/systemd/system/coolify-proxmox.service"
a "enable coolify-proxmox.service" "$STATE/systemctl-calls.txt"
a "daemon-reload" "$STATE/systemctl-calls.txt"
a "enable --now ssh" "$STATE/systemctl-calls.txt"
a "enable --now docker" "$STATE/systemctl-calls.txt"
a "openssh-server" "$STATE/apt-calls.txt"
a "jq" "$STATE/apt-calls.txt"
a "compose up" "$STATE/docker-compose-calls.txt"
a "-sL" "$STATE/curl-calls.txt"
a_no_file "$SB/etc/apt/apt.conf.d/99coolify-sandbox"
a "Nächste freie CT-ID: 150"
a "curl vorhanden"
a "DNS-Auflösung stabil"
a "APP_PORT=8000 bereits gesetzt"
a "Verifikation bestanden"
a "Installation abgeschlossen"
a "http://10.0.0.42:8000"

#==============================================================================
# C2: CT_ID/PORT/ROOT-User-Override
# (Achtung: nicht-policy-konforme WERTE werden absichtlich ersetzt — der
# Installer garantiert Coolifys Passwort-Policy, siehe C26)
#==============================================================================
section "C2: CT_ID/PORT/ROOT-User-Override"
CASE="C2-override"; reset_case
run_outer CT_ID=200 PORT=9000 ROOT_USER_EMAIL=phil@example.de ROOT_USER_PASSWORD='Secret123!'
a_exit0
a "200 local:vztmpl" "$STATE/pct-create-args.txt"
a "APP_PORT=9000" "$SB/data/coolify/source/.env"
a "force-recreate" "$INNER_SRC"
a "COOLIFY_ROOT_EMAIL=phil@example.de" "$SB/root/.coolify-proxmox-credentials"
a "COOLIFY_ROOT_PASSWORD=Secret123!" "$SB/root/.coolify-proxmox-credentials"
a "phil@example.de" "$LOG"
a "Secret123!" "$LOG"
a "http://10.0.0.42:9000"

#==============================================================================
# C3: Re-Run, CT mit Hostname existiert → Update-Modus (idempotent, Grube 10/13)
#==============================================================================
section "C3: Re-Run → Update-Modus"
CASE="C3-rerun"; reset_case
set_list "105 running  coolify"
seed_coolify_install
PW_BEFORE="$(grep '^COOLIFY_ROOT_PASSWORD=' "$SB/root/.coolify-proxmox-credentials" | cut -d= -f2-)"
run_outer
a_exit0
a_no "create" "$STATE/pct-calls.txt"
a "wechsle in den Update-Modus"
a "upgrade.sh" "$STATE/curl-calls.txt"
a "Upgrade abgeschlossen"
a "Verifikation bestanden"
a "Update abgeschlossen"
a "APP_KEY=base64:MOCKAPPKEY==" "$SB/data/coolify/source/.env"
PW_AFTER="$(grep '^COOLIFY_ROOT_PASSWORD=' "$SB/root/.coolify-proxmox-credentials" | cut -d= -f2-)"
if [[ "$PW_BEFORE" == "$PW_AFTER" && -n "$PW_AFTER" ]]; then ok_a; else fail_a "Credentials wurden beim Update verändert ($PW_BEFORE → $PW_AFTER)"; fi
a "SeededPass1!" "$LOG"
a "ROOT_USER_PASSWORD=SeededPass1!" "$SB/data/coolify/source/.env"
# Reihenfolge-Regression (v1.0.3): Seed-Stack-Start VOR dem Upgrade,
# kein force-recreate (Race mit asynchronem Upgrade-Helper)
if head -1 "$STATE/docker-compose-calls.txt" | command grep -q "^compose up"; then ok_a; else fail_a "erster compose-Aufruf ist nicht 'compose up': $(head -1 "$STATE/docker-compose-calls.txt" 2>/dev/null)"; fi
a_no "force-recreate" "$STATE/docker-compose-calls.txt"

#==============================================================================
# C4: --update auf GESTOPPTEM CT → startet ihn selbst (Grube 10)
#==============================================================================
section "C4: --update auf gestopptem CT"
CASE="C4-update-stopped"; reset_case
set_list "105 stopped  coolify"
seed_coolify_install
ARGS=(--update)
run_outer
a_exit0
a "ist gestoppt — starte ihn"
a "start 105" "$STATE/pct-calls.txt"
a "Upgrade abgeschlossen"
a "Verifikation bestanden"

#==============================================================================
# C5: --status
#==============================================================================
section "C5: --status"
CASE="C5-status"; reset_case
set_list "105 running  coolify"
seed_coolify_install
touch "$STATE/healthy"
ARGS=(--status)
run_outer
a_exit0
a "Web-UI antwortet (HTTP 200)"
a "Up 1 minute"

#==============================================================================
# C6: --uninstall ohne --yes → verweigert, nichts gelöscht
#==============================================================================
section "C6: --uninstall ohne --yes"
CASE="C6-uninstall-guard"; reset_case
set_list "105 running  coolify"
seed_coolify_install
ARGS=(--uninstall)
run_outer
a_fail
a "Zur Bestätigung exakt ausführen"
a "ALLEN Coolify-Daten"
a_no "destroy" "$STATE/pct-calls.txt"

#==============================================================================
# C7: --uninstall --yes → down → stop → destroy
#==============================================================================
section "C7: --uninstall --yes"
CASE="C7-uninstall"; reset_case
set_list "105 running  coolify"
seed_coolify_install
ARGS=(--uninstall --yes)
run_outer
a_exit0
a "compose down" "$STATE/docker-compose-calls.txt"
a "stop 105" "$STATE/pct-calls.txt"
a "destroy 105" "$STATE/pct-calls.txt"
a "gelöscht"

#==============================================================================
# C8: CDN-Lag — Inner ohne Versions-Marker → Abbruch mit Retry-Hinweis
#==============================================================================
section "C8: Raw-CDN-Lag-Guard (Outer)"
CASE="C8-cdn-lag"; reset_case
run_outer_download COOLIFY_CURL_LAG=1
a_fail
a "Versions-Marker"
a_no "exec-inner" "$STATE/pct-calls.txt"

#==============================================================================
# C9: Download-Pfad ohne lokales Asset-Verzeichnis (curl-Mock liefert Assets)
#==============================================================================
section "C9: Download-Pfad"
CASE="C9-download"; reset_case
run_outer_download
a_exit0
a "Verifikation bestanden"
a_file "$SB/data/coolify/source/docker-compose.yml"

#==============================================================================
# C10: Flaky DNS → Fallback-Nameserver (3er-Fenster, ZeitTracking-Muster)
#==============================================================================
section "C10: DNS-Fallback"
CASE="C10-dns"; reset_case
run_outer COOLIFY_DNS_FAIL_FIRST_N=12
a_exit0
a "nameserver 1.1.1.1" "$SB/etc/resolv.conf"
a "DNS-Fallback wirksam"

#==============================================================================
# C11: apt-Sandbox (_apt) kann DNS nicht → APT::Sandbox::User=root
#==============================================================================
section "C11: apt-Sandbox-Fallback"
CASE="C11-apt-sandbox"; reset_case
run_outer COOLIFY_FAIL_RUNUSER=1
a_exit0
a 'APT::Sandbox::User "root"' "$SB/etc/apt/apt.conf.d/99coolify-sandbox"
a "APT::Sandbox::User=root"

#==============================================================================
# C12: apt-get update 2× kaputt → Retry-Meldungen, dann Erfolg
#==============================================================================
section "C12: apt-Retries"
CASE="C12-apt-retry"; reset_case
run_outer COOLIFY_FAIL_APT_UPDATE_N=2
a_exit0
a "Versuch 1/5"
a "apt-get update erfolgreich"

#==============================================================================
# C13: Offizieller Installer schlägt fehl → Log-Tail + klare Meldung
#==============================================================================
section "C13: Offizieller-Installer-Fehler"
CASE="C13-official-fail"; reset_case
run_outer COOLIFY_FAIL_OFFICIAL=1
a_fail
a "Offizieller Coolify-Installer fehlgeschlagen"
a "Inner-Setup fehlgeschlagen"
a "simulierter Fehler"

#==============================================================================
# C14: Docker-Installation schlägt fehl → Outer meldet Inner-Fehler
#==============================================================================
section "C14: Docker-Install-Fehler"
CASE="C14-docker-fail"; reset_case
run_outer COOLIFY_HIDE_DOCKER=1 COOLIFY_FAIL_DOCKER_INSTALL=1
a_fail
a "Inner-Setup fehlgeschlagen"

#==============================================================================
# C15: pct push schlägt fehl → unhandled Error → vollständige Fehlerkette
#==============================================================================
section "C15: Fehlerkette (ERR-Trap)"
CASE="C15-error-chain"; reset_case
run_outer COOLIFY_FAIL_PUSH=1
a_fail
a "Fehlerkette"
a "bash -x-Log"
a "prepare_and_run_inner"

#==============================================================================
# C16: --help
#==============================================================================
section "C16: --help"
CASE="C16-help"; reset_case
ARGS=(--help)
run_outer
a_exit0
a "Verwendung"
a_no "create" "$STATE/pct-calls.txt"

#==============================================================================
# C17: pvesh kaputt → freie ID aus pct list (Fallback)
#==============================================================================
section "C17: ID-Fallback"
CASE="C17-id-fallback"; reset_case
set_list "101 running  foo" "104 running  bar"
run_outer COOLIFY_PVEH_FAIL=1
a_exit0
a "Nächste freie CT-ID: 105"
a "105 local:" "$STATE/pct-create-args.txt"

#==============================================================================
# C18: kein Template lokal → pveam download (Debian 13 bevorzugt, Grube 19)
#==============================================================================
section "C18: Template-Download"
CASE="C18-pveam"; reset_case
run_outer COOLIFY_PVEAM_EMPTY=1
a_exit0
a "download" "$STATE/pveam-calls.txt"
a "_${HARCH}.tar.zst" "$STATE/pveam-calls.txt"
a "debian-13-standard" "$STATE/pct-create-args.txt"

#==============================================================================
# C19: Docker nicht installiert → Repo-Setup (trixie) + Paket-Installation
#==============================================================================
section "C19: Docker-Neuinstallation"
CASE="C19-docker-install"; reset_case
run_outer COOLIFY_HIDE_DOCKER=1
a_exit0
a "trixie stable" "$SB/etc/apt/sources.list.d/docker.list"
a "docker-compose-plugin" "$STATE/apt-calls.txt"
a "Docker CE + Compose-Plugin installiert"
a "enable --now docker" "$STATE/systemctl-calls.txt"

#==============================================================================
# C20: Offizielle Quellen — nichts selbst gepinnt/gebaut
#==============================================================================
section "C20: Offizielle-Quellen-Regeln"
CASE="C20-official"; reset_case
a "cdn.coollabs.io/coolify/install.sh" "$INNER_SRC"
a "cdn.coollabs.io/coolify/upgrade.sh" "$INNER_SRC"
a "ROOT_USER_PASSWORD" "$INNER_SRC"
a "github.com/coollabsio/coolify" "$INNER_SRC"
a_no_file "$REPO/install/coolify-compose.yml"
a_no "coollabsio/coolify:" "$INNER_SRC"

#==============================================================================
# C21: Quelltext-Regeln (lock-freie Verifikation, pipefail, Marker, Unit)
#==============================================================================
section "C21: Quelltext-Regeln"
CASE="C21-source"; reset_case
a_no "compose ps" "$OUTER"
a "curl -sL -o /dev/null" "$INNER_SRC"
a "set -Eeuo pipefail" "$OUTER"
a "set -euo pipefail" "$INNER_SRC"
a "COOLIFY-INNER-VERSION" "$INNER_SRC"
a "oneshot" "$INNER_SRC"
a "RemainAfterExit" "$INNER_SRC"
a "--purge" "$OUTER"
a "chmod 0600" "$INNER_SRC"

#==============================================================================
# C22: Reboot-Simulation — gestoppter CT + --status zeigt klaren Hinweis
# (Start übernimmt --update/--ctid via ensure_ct_running → siehe C4)
#==============================================================================
section "C22: Reboot-Simulation"
CASE="C22-reboot"; reset_case
set_list "105 stopped  coolify"
seed_coolify_install
ARGS=(--status)
run_outer
a_exit0
a "läuft nicht — Start:"
a "pct start 105"
a_no "Web-UI antwortet" "$LOG"

#==============================================================================
# C23: --debug schreibt bash -x-Log
#==============================================================================
section "C23: --debug"
CASE="C23-debug"; reset_case
set_list "105 running  coolify"
seed_coolify_install
touch "$STATE/healthy"
ARGS=(--status --debug)
run_outer
a_exit0
a "Debug-Modus aktiv" "$LOG"
a_file /tmp/coolify-install.log
grep -Fq "require_host_prereqs" /tmp/coolify-install.log && { ok_a; } || { fail_a "bash -x-Trace fehlt in /tmp/coolify-install.log"; }
rm -f /tmp/coolify-install.log

#==============================================================================
# C24: Spawn-Fail-Erkennung — pct create meldet Exit 0, CT startet aber nie
# (Live-Grube ProxSmartHome: arm64-Template auf amd64-Host)
#==============================================================================
section "C24: Spawn-Fail-Erkennung"
CASE="C24-spawn"; reset_case
run_outer COOLIFY_FAIL_SPAWN=1
a_fail
a "Spawn-Fail"
a "uninstall --yes"
a "danach"
a_no "exec-inner" "$STATE/pct-calls.txt"

#==============================================================================
# C25: Offizielles Upgrade schlägt fehl → Log-Tail + Hinweis auf Upgrade-Logs
#==============================================================================
section "C25: Upgrade-Fehler"
CASE="C25-upgrade-fail"; reset_case
set_list "105 running  coolify"
seed_coolify_install
ARGS=(--update)
run_outer COOLIFY_FAIL_UPGRADE=1
a_fail
a "Coolify-Upgrade fehlgeschlagen"
a "Inner-Setup fehlgeschlagen"
a "upgrade-*.log"

#==============================================================================
# C26: Live-Grube CT 116 — Altlast-Passwort (hex) erfüllt Policy nicht →
#      wird beim Update automatisch ersetzt; Ergebnis ist Policy-konform
#==============================================================================
section "C26: Policy-Fix (Altlast-Passwort)"
CASE="C26-policy-fix"; reset_case
set_list "105 running  coolify"
seed_coolify_install
printf 'COOLIFY_ROOT_EMAIL=admin@coolify.lan\nCOOLIFY_ROOT_PASSWORD=0eded6515670b0e70f53ce44\n' > "$SB/root/.coolify-proxmox-credentials"
ARGS=(--update)
run_outer
a_exit0
a "Passwort-Policy nicht"
a "Neues Policy-konformes Passwort erzeugt"
NEWPW="$(grep '^COOLIFY_ROOT_PASSWORD=' "$SB/root/.coolify-proxmox-credentials" | cut -d= -f2-)"
ok_len=0; ok_case=0; ok_digit=0; ok_sym=0
[[ ${#NEWPW} -ge 8 ]] && ok_len=1
[[ "$NEWPW" == *[[:lower:]]* && "$NEWPW" == *[[:upper:]]* ]] && ok_case=1
[[ "$NEWPW" == *[[:digit:]]* ]] && ok_digit=1
[[ "$NEWPW" == *[^[:alnum:]]* ]] && ok_sym=1
if [[ "$ok_len$ok_case$ok_digit$ok_sym" == "1111" ]]; then ok_a; else fail_a "neues Passwort nicht policy-konform: '$NEWPW'"; fi
a_no "0eded6515670b0e70f53ce44" "$SB/root/.coolify-proxmox-credentials"
a_no "ROOT_USER_PASSWORD='0eded6515670b0e70f53ce44'" "$SB/data/coolify/source/.env"
a "Root-User vorhanden"
a "Verifikation bestanden"

#==============================================================================
# C27: Root-User-Verify schlägt fehl → harte Diagnose (Seeder-Fehler)
#==============================================================================
section "C27: Root-User fehlt → Diagnose"
CASE="C27-rootuser-fail"; reset_case
run_outer COOLIFY_ROOT_USER_MISSING=1
a_fail
a "Root-User (id 0) existiert NICHT"
a "Seeder-Diagnose"
a "Passwort-Policy"
a "Inner-Setup fehlgeschlagen"

#==============================================================================
# C28: Plug-and-Play — Swap-Datei wird erzeugt + Quellen-Check läuft grün
#==============================================================================
section "C28: Swap + Quellen-Check"
CASE="C28-swap-sources"; reset_case
run_outer
a_exit0
a "Erzeuge Swap-Datei" "$LOG"
a "Swap-Datei aktiv" "$LOG"
a "Quellen erreichbar" "$LOG"
a "BuildKit aktiviert" "$LOG"
a "swapon" "$INNER_SRC"
a "/swapfile" "$INNER_SRC"

#==============================================================================
# C29: Quellen-Check schlägt fehl (Git nicht erreichbar) → harter Abbruch
# mit Diagnose, VOR dem Deployment
#==============================================================================
section "C29: Quellen unerreichbar"
CASE="C29-sources-fail"; reset_case
run_outer COOLIFY_SOURCES_FAIL=1
a_fail
a "Quellen-Check fehlgeschlagen"
a "github.com nicht erreichbar"
a "One-Click-Deploys würden still scheitern"
# Gegenprobe: Das Inner-Script lief (exec-inner steht in pct-calls) und brach
# VOR dem offiziellen Installer ab (kein "Offizielle Installation" im Log)
a "exec-inner" "$STATE/pct-calls.txt"
a_no "Offizielle Installation abgeschlossen" "$LOG"

#==============================================================================
# Summary
#==============================================================================
echo ""
echo "════════════════════════════════════════════════"
echo "  Harness-Ergebnis: $PASS bestanden, $FAIL fehlgeschlagen"
echo "════════════════════════════════════════════════"
if [[ "$FAIL" -gt 0 ]]; then
  echo "Fehlgeschlagene Assertions:"
  printf '%b' "$FAILED_MSGS"
  exit 1
fi
echo "ALLE GRÜN ✔"
exit 0
