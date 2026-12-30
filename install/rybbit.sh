#!/usr/bin/env bash
# =============================================================================
#  📊 Rybbit – Proxmox VE One-Click-Installer (LXC, Docker Compose, LAN)
#  Repo:     https://github.com/HatchetMan111/Rybbit-Proxmox
#  Upstream: https://github.com/rybbit-io/rybbit (AGPL-3.0)
#
#  Erstellt einen unprivilegierten Debian-13-LXC und installiert darin Rybbit:
#  datenschutzfreundliche Web- und Produktanalyse mit Organisationen, Rollen
#  (Owner/Admin/Editor/Member/Viewer), unbegrenzten Websites, Funnels,
#  Retention, Journeys, Session-Replays, Web Vitals und Fehler-Tracking.
#  Stack: Docker CE + offizielles Upstream-Compose (Caddy, ClickHouse,
#  PostgreSQL, Redis, Node-Backend, Next.js-Client), Web-UI auf Port 8779.
#  LAN-Modus: HTTP auf Port 8779, BASE_URL = http://<CT-IP>:8779.
#
#  Aufruf (auf dem Proxmox-Host als root):
#    bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/Rybbit-Proxmox/main/install/rybbit.sh)"
#
#  Optionen (hinter dem schließenden Anführungszeichen bzw. mit --):
#    --id 150 --cores 2 --memory 4096 --disk 20 --ip 192.168.1.50/24 --gateway 192.168.1.1
#    --admin-email admin@example.de --admin-password 'mindestens-12-zeichen'
#    --update | --status | --uninstall [--yes] | --force | --debug | --non-interactive
# =============================================================================

# shellcheck disable=SC1111  # deutsche Anführungszeichen in Kommentaren/Ausgaben sind Absicht
set -Eeuo pipefail

# ── Konstanten ──────────────────────────────────────────────────────────────
INSTALLER_VERSION="1.0.1"
APP_NAME="Rybbit"
APP_SLUG="rybbit"
UPSTREAM_URL="https://github.com/rybbit-io/rybbit"
REPO_URL="https://github.com/HatchetMan111/Rybbit-Proxmox"
RAW_URL="https://raw.githubusercontent.com/HatchetMan111/Rybbit-Proxmox/main/install/rybbit.sh"
RELEASES_URL="https://api.github.com/repos/rybbit-io/rybbit/releases/latest"
COMPOSE_RAW_BASE="https://raw.githubusercontent.com/rybbit-io/rybbit"
FALLBACK_TAG="v2.10.0"
APP_DIR="/opt/rybbit"
SERVICE_NAME="rybbit"
APP_PORT=8779
HEALTH_PATH="/api/health"
DEFAULT_OS="debian"
DEFAULT_OS_MAJOR="13"          # Fallback 12, falls 13 nicht verfügbar
DEFAULT_TEMPLATE_STORAGE="local"
ONE_LINER='bash -c "$(wget --no-cache --no-cookies -qLO - https://raw.githubusercontent.com/HatchetMan111/Rybbit-Proxmox/main/install/rybbit.sh)"'

# ── Optionen (per Umgebungsvariable vorbelegbar, per Flag überschreibbar) ───
OPT_ID="${CTID:-}"
OPT_CORES="${CPU:-}"
OPT_MEMORY="${RAM:-${MEMORY:-}}"
OPT_DISK="${DISK:-}"
OPT_SWAP="${SWAP:-}"
OPT_BRIDGE="${BRIDGE:-}"
OPT_UNPRIV="${UNPRIV:-}"
OPT_STORAGE="${STORAGE:-}"
OPT_TEMPLATE_STORAGE="${TEMPLATE_STORAGE:-}"
OPT_IP="${STATIC_IP:-}"
OPT_GATEWAY="${GATEWAY:-}"
OPT_CT_PASSWORD="${CT_PASSWORD:-}"
OPT_ADMIN_EMAIL="${ADMIN_EMAIL:-}"
OPT_ADMIN_PASSWORD="${ADMIN_PASSWORD:-${APP_PASSWORD:-}}"
OPT_VERSION="${APP_VERSION:-}"

# ── Zustand ─────────────────────────────────────────────────────────────────
ACTION="install"
FORCE=0
ASSUME_YES=0
NON_INTERACTIVE=0
DEBUG=0
CURRENT_STAGE="Initialisierung"
LOG_FILE="${RYBBIT_LOG_FILE:-/tmp/rybbit-install-$(date +%Y%m%d-%H%M%S).log}"
TMP_DIR=""
TEMPLATE_VOLID=""
CT_IP=""
CTID=""
CPU=2
RAM=4096
DISK=20
SWAP=2048
BRIDGE="vmbr0"
UNPRIV=1
STATIC_IP=""
GATEWAY=""
CT_PASSWORD=""
STORAGE=""
TEMPLATE_STORAGE="local"
ADMIN_EMAIL="admin@rybbit.local"
ADMIN_PASSWORD=""
TARGET_TAG=""
BETTER_AUTH_SECRET=""
CLICKHOUSE_PASSWORD=""
POSTGRES_PASSWORD=""
REDIS_PASSWORD=""
ENV_CONTENT=""

# ── Ausgabe ─────────────────────────────────────────────────────────────────
if [[ -t 1 ]]; then
  GN=$'\033[1;32m'; YW=$'\033[1;33m'; RD=$'\033[1;31m'
  BL=$'\033[1;34m'; CL=$'\033[0m'
else
  GN=""; YW=""; RD=""; BL=""; CL=""
fi
msg_info() { printf '%s[INFO]%s %s\n' "$BL" "$CL" "$*"; }
msg_ok()   { printf '%s[ OK ]%s %s\n' "$GN" "$CL" "$*"; }
msg_warn() { printf '%s[WARN]%s %s\n' "$YW" "$CL" "$*"; }
msg_err()  { printf '%s[FAIL]%s %s\n' "$RD" "$CL" "$*" >&2; }
die()      { msg_err "$*"; exit 1; }

cleanup() {
  if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
}

show_diagnostics() {
  [[ -n "${CTID:-}" ]] || return 0
  pct status "$CTID" &>/dev/null || return 0
  {
    printf 'Diagnose aus Container %s:\n' "$CTID"
    pct exec "$CTID" -- systemctl status "$SERVICE_NAME" --no-pager -l 2>/dev/null | tail -n 20 || true
    pct exec "$CTID" -- bash -c '
      cd /opt/rybbit 2>/dev/null || exit 0
      echo "--- docker compose ps -a ---"
      docker compose --profile with-webserver ps -a 2>/dev/null || true
      echo "--- docker compose logs (letzte 60) ---"
      docker compose --profile with-webserver logs --tail 60 2>/dev/null || true
    ' 2>&1 | tail -n 100 || true
  } >&2
}

on_error() {
  local ec=$1 line=$2 cmd=$3
  {
    printf '\n==================== FEHLER ====================\n'
    printf 'Exit-Code : %s\n' "$ec"
    printf 'Zeile     : %s\n' "$line"
    printf 'Befehl    : %s\n' "$cmd"
    printf 'Phase     : %s\n' "$CURRENT_STAGE"
    printf 'CTID      : %s\n' "${CTID:-<noch nicht gesetzt>}"
    printf '================================================\n'
  } >&2
  if [[ -f "$LOG_FILE" ]]; then
    printf 'Letzte Logzeilen (%s):\n' "$LOG_FILE" >&2
    tail -n 25 "$LOG_FILE" 2>/dev/null | sed 's/^/    /' >&2 || true
  fi
  show_diagnostics || true
  if [[ -n "${CTID:-}" ]] && pct status "$CTID" &>/dev/null; then
    printf 'Container %s wurde NICHT gelöscht. Inspektion: pct enter %s\n' "$CTID" "$CTID" >&2
  fi
  printf 'Vollständiges Log: %s\n' "$LOG_FILE" >&2
  printf 'Für vollen bash-Trace erneut mit --debug starten.\n' >&2
}

usage() {
  cat <<EOF
${APP_NAME}-Installer für Proxmox VE (LXC + Docker Compose, LAN-Modus)

Aufruf:
  bash -c "\$(wget --no-cache --no-cookies -qLO - ${RAW_URL})"
  ... gefolgt von Optionen (mit -- davor), z. B.:
  ... " -- --non-interactive --id 150 --admin-email admin@example.de

Aktionen:
  --update             Rybbit auf letztes stabiles Release aktualisieren, Konfiguration/Daten erhalten
  --status             CT, Dienst, HTTP-Health, Version und Zugangsmodus anzeigen
  --uninstall          Container inkl. Daten entfernen (mit --yes ohne Rückfrage)
  --force              bestehenden eigenen CT löschen und neu installieren (braucht --yes bzw. Rückfrage)
  --yes, -y            Rückfragen automatisch mit ja beantworten
  --debug, -x          Bash-Trace (set -x)
  --non-interactive    keine Rückfragen, Defaults + Umgebungsvariablen verwenden
  -h, --help           diese Hilfe

Ressourcen / Container:
  --id ID              Container-ID (Default: nächste freie ID)
  --cores N            vCPUs (Default: 2)
  --memory MB          RAM in MB (Default: 4096)
  --disk GB            Root-Disk in GB (Default: 20; mind. 8 für Tests)
  --swap MB            Swap in MB (Default: 2048)
  --storage NAME       Storage für rootfs (Default: automatisch, Thin-Pool mit Reserve zuerst)
  --template-storage S Template-Storage (Default: local)
  --bridge BR          Netzwerk-Bridge (Default: vmbr0)
  --ip CIDR            statische IP statt DHCP (z. B. 192.168.1.50/24)
  --gateway IP         Gateway (bei statischer IP)
  --ct-password PW     Root-Passwort des Containers (leer = generieren)
  --privileged         privilegierten Container statt unprivileged (nicht empfohlen)

Rybbit-Konfiguration (LAN-Modus, HTTP auf Port ${APP_PORT}):
  --admin-email EMAIL  E-Mail des ersten Admin-Kontos (Default: ${ADMIN_EMAIL})
  --admin-password PW  Admin-Passwort, mind. 12 Zeichen (leer = generieren; interaktiv verdeckt gefragt)
  --version TAG        Rybbit-Release-Tag (Default: letztes stabiles Release, Fallback ${FALLBACK_TAG})

Umgebungsvariablen: CTID CPU RAM MEMORY DISK SWAP STORAGE TEMPLATE_STORAGE BRIDGE UNPRIV
  STATIC_IP GATEWAY CT_PASSWORD ADMIN_EMAIL ADMIN_PASSWORD APP_PASSWORD APP_VERSION

Ablauf nach dem Paste: Storage-/Template-Wahl → unprivilegierter Debian-13-LXC
(nesting=1,keyctl=1,onboot=1) → Docker CE aus dem offiziellen Debian-Repo →
offizielles Upstream-Compose (Release-Tag gepinnt) + LAN-Override + Caddyfile
+ .env in /opt/rybbit → docker compose pull → systemd-Unit rybbit →
Verifikation (/api/health, UI, /api/script.js) → Admin-Konto anlegen, Signup
deaktivieren, Login mit dem gewählten Passwort prüfen.

Beispiele:
  ${ONE_LINER} -- --non-interactive --id 150 --admin-email admin@example.de
  ${ONE_LINER} -- --update --id 150
  ${ONE_LINER} -- --status --id 150
  ${ONE_LINER} -- --uninstall --id 150 --yes
EOF
}

# ── Argumente ───────────────────────────────────────────────────────────────
parse_args() {
  if [[ "$0" == -* && "$0" != "--" ]]; then
    set -- "$0" "$@"
  fi
  local arg val
  while (( $# > 0 )); do
    arg="$1"; shift
    case "$arg" in
      ""|"--"|"\""|"'") continue ;;
      --update) ACTION="update" ;;
      --status) ACTION="status" ;;
      --uninstall) ACTION="uninstall" ;;
      --force) FORCE=1 ;;
      --yes|-y) ASSUME_YES=1 ;;
      --debug|-x) DEBUG=1 ;;
      --non-interactive) NON_INTERACTIVE=1 ;;
      --privileged) OPT_UNPRIV="0" ;;
      -h|--help) usage; exit 0 ;;
      --id|--cores|--cpu|--memory|--disk|--swap|--storage|--template-storage|--bridge|--ip|--gateway|--ct-password|--password|--admin-email|--admin-password|--version)
        if (( $# < 1 )); then
          msg_err "Option $arg braucht einen Wert."; usage; exit 1
        fi
        val="$1"; shift
        case "$arg" in
          --id) OPT_ID="$val" ;;
          --cores|--cpu) OPT_CORES="$val" ;;
          --memory) OPT_MEMORY="$val" ;;
          --disk) OPT_DISK="$val" ;;
          --swap) OPT_SWAP="$val" ;;
          --storage) OPT_STORAGE="$val" ;;
          --template-storage) OPT_TEMPLATE_STORAGE="$val" ;;
          --bridge) OPT_BRIDGE="$val" ;;
          --ip) OPT_IP="$val" ;;
          --gateway) OPT_GATEWAY="$val" ;;
          --ct-password) OPT_CT_PASSWORD="$val" ;;
          --password) OPT_CT_PASSWORD="$val" ;;
          --admin-email) OPT_ADMIN_EMAIL="$val" ;;
          --admin-password) OPT_ADMIN_PASSWORD="$val" ;;
          --version) OPT_VERSION="$val" ;;
        esac
        ;;
      *)
        msg_err "Unbekannte Option: $arg"
        usage
        exit 1
        ;;
    esac
  done
}

# ── Prüfungen ───────────────────────────────────────────────────────────────
require_root() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "Bitte als root ausführen (Proxmox-Shell oder sudo -i)."
}
require_pve() {
  local c
  for c in pct qm pvesh pvesm pveam; do
    command -v "$c" >/dev/null 2>&1 || die "$c nicht gefunden – läuft das auf einem Proxmox-VE-Host?"
  done
}

validate_id_format() {
  local id=$1
  [[ "$id" =~ ^[1-9][0-9]*$ ]] || { msg_err "Ungültige Container-ID: '$id' (numerisch erwartet)."; return 1; }
  (( id >= 100 && id <= 999999999 )) || { msg_err "Ungültige Container-ID: $id (100–999999999)."; return 1; }
  return 0
}

validate_ipv4_cidr() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || return 1
  local ip=${1%/*} o
  local IFS=.
  # shellcheck disable=SC2086
  for o in $ip; do
    (( 10#$o <= 255 )) || return 1
  done
  return 0
}
validate_ipv4() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local o
  local IFS=.
  # shellcheck disable=SC2086
  for o in $1; do
    (( 10#$o <= 255 )) || return 1
  done
  return 0
}
validate_email() {
  [[ "$1" =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]
}
validate_admin_password() {
  local pw=$1
  (( ${#pw} >= 12 )) || { msg_err "Admin-Passwort muss mindestens 12 Zeichen lang sein."; return 1; }
  case "$pw" in
    *[[:space:]]*|*\"*|*\'*|*\\*) msg_err "Admin-Passwort darf keine Leerzeichen, Anführungszeichen oder Backslashes enthalten."; return 1 ;;
  esac
  return 0
}

validate_options() {
  local mode=$1   # install|update
  if [[ -n "$OPT_ID" ]]; then
    validate_id_format "$OPT_ID" || return 1
  fi

  if [[ "$mode" == "install" ]]; then
    [[ -z "$OPT_CORES" || "$OPT_CORES" =~ ^[0-9]+$ ]] || { msg_err "Ungültige CPU-Anzahl: $OPT_CORES"; return 1; }
    [[ -z "$OPT_CORES" ]] || { (( OPT_CORES >= 1 && OPT_CORES <= 64 )); } || { msg_err "Ungültige CPU-Anzahl: $OPT_CORES (1–64)"; return 1; }
    [[ -z "$OPT_MEMORY" || "$OPT_MEMORY" =~ ^[0-9]+$ ]] || { msg_err "Ungültige RAM-Größe: $OPT_MEMORY"; return 1; }
    [[ -z "$OPT_MEMORY" ]] || { (( OPT_MEMORY >= 512 && OPT_MEMORY <= 131072 )); } || { msg_err "Ungültige RAM-Größe: $OPT_MEMORY (512–131072 MB)"; return 1; }
    [[ -z "$OPT_DISK" || "$OPT_DISK" =~ ^[0-9]+$ ]] || { msg_err "Ungültige Disk-Größe: $OPT_DISK"; return 1; }
    [[ -z "$OPT_DISK" ]] || { (( OPT_DISK >= 4 && OPT_DISK <= 1024 )); } || { msg_err "Ungültige Disk-Größe: $OPT_DISK (4–1024 GB)"; return 1; }
    [[ -z "$OPT_SWAP" || "$OPT_SWAP" =~ ^[0-9]+$ ]] || { msg_err "Ungültige Swap-Größe: $OPT_SWAP"; return 1; }
    [[ -z "$OPT_SWAP" ]] || { (( OPT_SWAP >= 0 && OPT_SWAP <= 65536 )); } || { msg_err "Ungültige Swap-Größe: $OPT_SWAP (0–65536 MB)"; return 1; }
    if [[ -n "$OPT_BRIDGE" ]]; then
      [[ "$OPT_BRIDGE" =~ ^[A-Za-z0-9_.-]{1,32}$ ]] || { msg_err "Ungültige Bridge: $OPT_BRIDGE"; return 1; }
    fi
    if [[ -n "$OPT_UNPRIV" ]]; then
      [[ "$OPT_UNPRIV" == "0" || "$OPT_UNPRIV" == "1" ]] || { msg_err "UNPRIV muss 0 oder 1 sein."; return 1; }
    fi
    if [[ -n "$OPT_IP" ]]; then
      validate_ipv4_cidr "$OPT_IP" || { msg_err "Ungültige statische IP (CIDR erwartet, z. B. 192.168.1.50/24): $OPT_IP"; return 1; }
      if [[ -n "$OPT_GATEWAY" ]]; then
        validate_ipv4 "$OPT_GATEWAY" || { msg_err "Ungültiges Gateway: $OPT_GATEWAY"; return 1; }
      fi
    elif [[ -n "$OPT_GATEWAY" ]]; then
      msg_err "--gateway braucht --ip."; return 1
    fi
    if [[ -n "$OPT_STORAGE" ]]; then
      [[ "$OPT_STORAGE" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || { msg_err "Ungültiger Storage-Name: $OPT_STORAGE"; return 1; }
    fi
    if [[ -n "$OPT_TEMPLATE_STORAGE" ]]; then
      [[ "$OPT_TEMPLATE_STORAGE" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] || { msg_err "Ungültiger Template-Storage: $OPT_TEMPLATE_STORAGE"; return 1; }
    fi
  fi

  if [[ -n "$OPT_ADMIN_EMAIL" ]]; then
    validate_email "$OPT_ADMIN_EMAIL" || { msg_err "Ungültige Admin-E-Mail: $OPT_ADMIN_EMAIL"; return 1; }
  fi
  if [[ -n "$OPT_ADMIN_PASSWORD" ]]; then
    validate_admin_password "$OPT_ADMIN_PASSWORD" || return 1
  fi
  if [[ -n "$OPT_VERSION" ]]; then
    [[ "$OPT_VERSION" =~ ^v?[0-9]+\.[0-9]+(\.[0-9]+)?([-.][A-Za-z0-9]+)?$ ]] || { msg_err "Ungültige App-Version: $OPT_VERSION (z. B. v2.10.0)"; return 1; }
  fi
  return 0
}

apply_runtime_defaults() {
  CTID="${OPT_ID:-}"
  CPU="${OPT_CORES:-2}"
  RAM="${OPT_MEMORY:-4096}"
  DISK="${OPT_DISK:-20}"
  SWAP="${OPT_SWAP:-2048}"
  BRIDGE="${OPT_BRIDGE:-vmbr0}"
  UNPRIV="${OPT_UNPRIV:-1}"
  STORAGE="${OPT_STORAGE:-}"
  TEMPLATE_STORAGE="${OPT_TEMPLATE_STORAGE:-$DEFAULT_TEMPLATE_STORAGE}"
  STATIC_IP="${OPT_IP:-}"
  GATEWAY="${OPT_GATEWAY:-}"
  CT_PASSWORD="${OPT_CT_PASSWORD:-}"
  ADMIN_EMAIL="${OPT_ADMIN_EMAIL:-admin@rybbit.local}"
  ADMIN_PASSWORD="${OPT_ADMIN_PASSWORD:-}"
  TARGET_TAG="${OPT_VERSION:-}"
}

gen_secret() { # $1 = Länge (alnum)
  openssl rand -base64 96 | tr -dc 'A-Za-z0-9' | cut -c1-"$1"
}

# ── Proxmox-Helfer ──────────────────────────────────────────────────────────
ct_exists() { pct status "$1" &>/dev/null; }
qm_exists() { qm status "$1" &>/dev/null; }
container_running() {
  local st
  st=$(pct status "$CTID" 2>/dev/null) || return 1
  [[ "$st" == *running* ]]
}
pct_hostname() {
  pct config "$1" 2>/dev/null | LC_ALL=C awk -F': ' '/^hostname:/ {print $2; exit}' || true
}
find_ct_by_hostname() {
  pct list 2>/dev/null | LC_ALL=C awk -v n="$APP_SLUG" '
    NR > 1 && $NF == n { print $1 }' | sed -n '1p' || true
}
next_free_id() {
  local id
  id=$(pvesh get /cluster/nextid --output-format json 2>/dev/null | tr -d '"' || true)
  [[ "$id" =~ ^[1-9][0-9]*$ ]] || id=100
  while ct_exists "$id" || qm_exists "$id"; do
    id=$((id + 1))
  done
  printf '%s\n' "$id"
}
get_ct_ip() {
  pct exec "$1" -- ip -4 -o addr show dev eth0 2>/dev/null \
    | LC_ALL=C awk '$2 == "eth0" && $3 == "inet" && !found { split($4, a, "/"); print a[1]; found = 1 }' || true
}
wait_for_container() {
  CURRENT_STAGE="Container-Start"
  local i
  for (( i = 1; i <= 60; i++ )); do
    container_running && break
    sleep 1
  done
  if ! container_running; then
    msg_err "Container ${CTID} läuft nach 60 s nicht."
    pct status "$CTID" || true
    exit 1
  fi
  CT_IP=""
  for (( i = 1; i <= 90; i++ )); do
    CT_IP=$(get_ct_ip "$CTID")
    [[ -n "$CT_IP" ]] && break
    sleep 1
  done
  if [[ -z "$CT_IP" ]]; then
    msg_err "Container ${CTID} hat keine IPv4-Adresse erhalten."
    pct exec "$CTID" -- ip addr || true
    exit 1
  fi
  msg_ok "Container-IP: ${CT_IP}"
}

# Führt ein Skript (von stdin) im Container aus; Argumente als $1…$n.
ct_run() {
  local script
  script=$(cat)
  pct exec "$CTID" -- bash -c "$script" -- "$@"
}

# ── Storage: Thin-Pools zuerst, aber nur mit Reserve ────────────────────────
pvesm_rows() {
  pvesm status --content rootdir 2>/dev/null | LC_ALL=C awk '
    NR == 1 { kib = ($0 ~ /KiB/) ? 1 : 0; next }
    $3 != "active" { next }
    {
      total = $4; avail = $(NF - 1)
      div = kib ? 1048576 : 1073741824
      printf "%s %s %.1f %.1f\n", $1, $2, total / div, avail / div
    }'
}
select_storage() {
  CURRENT_STAGE="Storage-Wahl"
  local rows name type total avail reserve fits row
  if [[ -n "$STORAGE" ]]; then
    rows=$(pvesm_rows)
    row=$(printf '%s\n' "$rows" | LC_ALL=C awk -v n="$STORAGE" '$1 == n { print; exit }')
    [[ -n "$row" ]] || {
      msg_err "Storage '${STORAGE}' existiert nicht, ist inaktiv oder unterstützt kein rootdir."
      exit 1
    }
    read -r name type total avail <<< "$row"
    fits=$(LC_ALL=C awk -v a="$avail" -v d="$DISK" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
    (( fits )) || {
      msg_err "Storage '${name}' hat nur ${avail} GB frei, ${DISK} GB sind nötig."
      exit 1
    }
    reserve=$(LC_ALL=C awk -v t="$total" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
    fits=$(LC_ALL=C awk -v a="$avail" -v d="$DISK" -v r="$reserve" 'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
    if (( ! fits )); then
      msg_warn "Storage '${name}' explizit vorgegeben – Reserve-Regel (${reserve} GB) nicht erfüllt: nach ${DISK} GB bleiben nur $(LC_ALL=C awk -v a="$avail" -v d="$DISK" 'BEGIN { printf "%.1f", a - d }') GB frei."
    fi
    msg_info "Storage explizit gewählt: ${STORAGE} (${avail} GB frei)"
    return 0
  fi

  rows=$(pvesm_rows)
  local thin_pick="" thin_pick_avail="" other_pick="" other_pick_avail=""
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    read -r name type total avail <<< "$row"
    case "$type" in
      lvmthin|zfspool|btrfs)
        reserve=$(LC_ALL=C awk -v t="$total" 'BEGIN { r = t + 0; r = r * 0.25; if (r < 5) r = 5; printf "%.1f", r }')
        fits=$(LC_ALL=C awk -v a="$avail" -v d="$DISK" -v r="$reserve" 'BEGIN { a += 0; d += 0; r += 0; print (a - d >= r) ? "1" : "0" }')
        if (( fits )) && [[ -z "$thin_pick" ]]; then
          thin_pick="$name"; thin_pick_avail="$avail"
        fi
        ;;
      dir|lvm)
        fits=$(LC_ALL=C awk -v a="$avail" -v d="$DISK" 'BEGIN { a += 0; d += 0; print (a >= d) ? "1" : "0" }')
        if (( fits )) && [[ -z "$other_pick" ]]; then
          other_pick="$name"; other_pick_avail="$avail"
        fi
        ;;
    esac
  done <<< "$rows"

  if [[ -n "$thin_pick" ]]; then
    STORAGE="$thin_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (Thin-Pool, ${thin_pick_avail} GB frei)"
  elif [[ -n "$other_pick" ]]; then
    STORAGE="$other_pick"
    msg_info "Storage automatisch gewählt: ${STORAGE} (${other_pick_avail} GB frei)"
    msg_info "Hinweis: Thin-Pool hatte nicht genug Platz/Reserve – daher ${STORAGE}."
  else
    msg_err "Kein Storage hat genug freien Platz für ${DISK} GB (Thin-Pool zusätzlich mit 25 %/min. 5 GB Reserve)."
    msg_info "pvesm status prüfen, aufräumen, kleineres --disk wählen oder --storage explizit setzen."
    exit 1
  fi
}

select_template() {
  CURRENT_STAGE="Template"
  msg_info "Aktualisiere Template-Liste (pveam update)"
  pveam update >/dev/null 2>&1 || msg_warn "pveam update fehlgeschlagen – nutze vorhandene Liste"

  local arch tpl="" ver
  arch=$(dpkg --print-architecture 2>/dev/null || echo amd64)
  for ver in "$DEFAULT_OS_MAJOR" 12; do
    tpl=$(pveam available --section system 2>/dev/null \
      | LC_ALL=C awk -v p="^${DEFAULT_OS}-${ver}-standard_" -v a="_${arch}.tar" \
          '$2 ~ p && index($2, a) { print $2 }' | sort -V | tail -n1)
    [[ -n "$tpl" ]] && break
  done
  [[ -n "$tpl" ]] || { msg_err "Kein Template ${DEFAULT_OS}-${DEFAULT_OS_MAJOR}/12-standard (${arch}) verfügbar."; exit 1; }

  local tpl_storage="$TEMPLATE_STORAGE"
  msg_info "Lade Template ${tpl} nach ${tpl_storage}"
  pveam download "$tpl_storage" "$tpl" >/dev/null 2>&1 || true

  TEMPLATE_VOLID=$(pveam list "$tpl_storage" 2>/dev/null | LC_ALL=C awk -v b="$tpl" '
    {
      line = $0
      sub(/^.*\//, "", line)
      sub(/[[:space:]].*$/, "", line)
      if (line == b) { print $1; exit }
    }') || true
  [[ -n "$TEMPLATE_VOLID" ]] || {
    msg_err "Template ${tpl} wurde nicht in '${tpl_storage}' gefunden (pveam list ${tpl_storage})."
    exit 1
  }
  msg_ok "Template: ${TEMPLATE_VOLID}"
}

create_container() {
  CURRENT_STAGE="Container-Erstellung"
  local net="name=eth0,bridge=${BRIDGE}"
  if [[ -n "$STATIC_IP" ]]; then
    net+=",ip=${STATIC_IP}"
    [[ -n "$GATEWAY" ]] && net+=",gw=${GATEWAY}"
  else
    net+=",ip=dhcp"
  fi

  local -a args=(
    "$CTID" "$TEMPLATE_VOLID"
    --hostname "$APP_SLUG"
    --cores "$CPU"
    --memory "$RAM"
    --swap "$SWAP"
    --rootfs "${STORAGE}:${DISK}"
    --net0 "$net"
    --unprivileged "$UNPRIV"
    --features "nesting=1,keyctl=1"
    --onboot 1
    --start 0
    --description "${APP_SLUG} - ${REPO_URL}"
  )
  [[ -n "$CT_PASSWORD" ]] && args+=(--password "$CT_PASSWORD")

  msg_info "Erstelle Container ${CTID}: ${CPU} vCPU, ${RAM} MB RAM, ${DISK} GB Disk, ${STORAGE}"
  pct create "${args[@]}"
  pct set "$CTID" --onboot 1 >/dev/null
  pct start "$CTID"
  local onboot_val
  onboot_val=$(pct config "$CTID" 2>/dev/null | LC_ALL=C awk -F': ' '/^onboot:/ { print $2; exit }' || true)
  if [[ "$onboot_val" != "1" ]]; then
    msg_warn "onboot steht nicht auf 1 – setze erneut."
    pct set "$CTID" --onboot 1 >/dev/null
  fi
  msg_ok "Container ${CTID} erstellt und gestartet"
}

# ── .env-Helfer ─────────────────────────────────────────────────────────────
env_set() { # $1 key, $2 value (global ENV_CONTENT)
  local k=$1 v=$2
  ENV_CONTENT=$(printf '%s\n' "$ENV_CONTENT" | awk -v k="$k" -v v="$v" '
    BEGIN { found = 0 }
    index($0, k "=") == 1 { print k "=" v; found = 1; next }
    { print }
    END { if (!found) print k "=" v }')
}
env_get() { # $1 key → value
  printf '%s\n' "$ENV_CONTENT" | awk -v k="$1" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2) } END { print v }'
}

build_fresh_env() {
  ENV_CONTENT="# Rybbit – Konfiguration (Proxmox-Installer ${INSTALLER_VERSION})
# --update erhält diese Datei; eigene Änderungen bleiben stehen.
RYBBIT_INSTALLER_VERSION=${INSTALLER_VERSION}
RYBBIT_IMAGE_TAG=${TARGET_TAG}
IMAGE_TAG=${TARGET_TAG}

# LAN-Betrieb: URL muss exakt der Adresse im Browser entsprechen (IP-Wechsel → --update)
DOMAIN_NAME=${CT_IP}:${APP_PORT}
BASE_URL=http://${CT_IP}:${APP_PORT}
RYBBIT_ADMIN_EMAIL=${ADMIN_EMAIL}

# Authentifizierung (DISABLE_SIGNUP wird nach dem Anlegen des Admin-Kontos auf true gesetzt)
BETTER_AUTH_SECRET=${BETTER_AUTH_SECRET}
DISABLE_SIGNUP=false
DISABLE_TELEMETRY=true

# Netzwerk: nur Caddy auf ${APP_PORT} nach außen, Backend/Client nur auf 127.0.0.1
USE_WEBSERVER=true
HOST_BACKEND_PORT=127.0.0.1:3001:3001
HOST_CLIENT_PORT=127.0.0.1:3002:3002

# Datenbanken (generierte Passwörter; bei --update erhalten)
CLICKHOUSE_DB=analytics
CLICKHOUSE_PASSWORD=${CLICKHOUSE_PASSWORD}
POSTGRES_DB=analytics
POSTGRES_USER=rybbit
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
REDIS_PASSWORD=${REDIS_PASSWORD}

# Ressourcen / optional
CLUSTER_WORKERS=2
LITE_DASHBOARD=false
MAPBOX_TOKEN=
OPENROUTER_API_KEY=
OPENROUTER_MODEL="
}

# ── Upstream-Compose / Version ──────────────────────────────────────────────
resolve_target_tag() {
  local tag=""
  if [[ -n "$OPT_VERSION" ]]; then
    tag="$OPT_VERSION"
  else
    local json
    json=$(curl -fsSL --max-time 20 "$RELEASES_URL" 2>/dev/null || true)
    tag=$(printf '%s' "$json" | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
  fi
  if [[ "$tag" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?([-.][A-Za-z0-9]+)?$ ]]; then
    tag="v${tag}"
  fi
  if [[ "$tag" =~ ^v[0-9]+\.[0-9]+(\.[0-9]+)?([-.][A-Za-z0-9]+)?$ ]]; then
    printf '%s' "$tag"
  else
    printf '%s' "$FALLBACK_TAG"
  fi
}

fetch_compose() { # $1 = Release-Tag, $2 = Ziel-Datei auf dem Host
  local tag=$1 out=$2 tmp url
  url="${COMPOSE_RAW_BASE}/${tag}/docker-compose.yml"
  tmp=$(mktemp "$TMP_DIR/rybbit-compose.XXXXXX")
  if ! curl -fsSL --retry 3 --retry-delay 2 --max-time 30 "$url" -o "$tmp"; then
    rm -f "$tmp"; return 1
  fi
  local marker
  for marker in 'ghcr.io/rybbit-io/rybbit-backend' 'ghcr.io/rybbit-io/rybbit-client' 'IMAGE_TAG' 'profiles: ["with-webserver"]' 'clickhouse/clickhouse-server' 'postgres:'; do
    if ! grep -qF -- "$marker" "$tmp"; then
      rm -f "$tmp"; return 1
    fi
  done
  mv "$tmp" "$out"
}

write_ct_file() { # $1 = Zielpfad im CT, Inhalt via stdin
  pct exec "$CTID" -- tee "$1" >/dev/null
}

write_rybbit_files() { # $1 = Host-Pfad der geprüften docker-compose.yml
  local compose_file=$1
  pct exec "$CTID" -- mkdir -p "$APP_DIR"
  pct exec "$CTID" -- tee "$APP_DIR/docker-compose.yml" < "$compose_file" >/dev/null
  write_ct_file "$APP_DIR/docker-compose.override.yml" <<'YAML'
# Rybbit-Proxmox – LAN-Override (HTTP auf Port 8779, kein automatisches TLS)
services:
  caddy:
    # Nur 8779 statt 80/443/443-udp aus dem Upstream-Compose
    ports: !override
      - "8779:8779"
  backend:
    environment:
      # Better Auth setzt bei NODE_ENV=production Secure-Cookies (SameSite=None).
      # Über http://<CT-IP>:8779 sendet der Browser diese nicht → LAN-Modus
      # nutzt development (SameSite=Lax, kein Secure-Flag, Log-Level debug).
      # Für öffentliches HTTPS später NODE_ENV=production + Reverse Proxy nutzen.
      NODE_ENV: development
  clickhouse:
    healthcheck:
      # Erststart dauert im LXC ~60 s (Entrypoint startet den Server zweimal für
      # User/DB-Anlage). Upstream: start_period 10s/retries 5 → faelschlich
      # "unhealthy", bevor Compose backend startet.
      start_period: 180s
      retries: 20
YAML
  write_ct_file "$APP_DIR/Caddyfile" <<'CADDY'
# Rybbit-Proxmox – LAN-Caddyfile (HTTP, Port 8779, kein automatisches TLS)
{
    auto_https off
    admin off
}

:8779 {
    encode zstd gzip

    # Datenschutz: keine externen Skripte/Aufrufe im Browser.
    # Blockiert u. a. VersionCheck -> app.rybbit.io, Demo-Globus -> demo.rybbit.com
    # und das stripe.js-Billing-Skript des Upstream-Clients.
    # Same-Origin-API/WebSockets, Inline-Styles und Next.js-Hydration bleiben erlaubt.
    header Content-Security-Policy "default-src 'self'; script-src 'self' 'unsafe-inline' 'unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; font-src 'self' data:; connect-src 'self'; frame-src 'none'; object-src 'none'; base-uri 'self'; form-action 'self'"

    request_body {
        max_size 50MiB
    }

    handle /api/* {
        reverse_proxy backend:3001
    }
    handle /.well-known/oauth-* {
        reverse_proxy backend:3001
    }
    handle /.well-known/openid-configuration* {
        reverse_proxy backend:3001
    }
    handle {
        reverse_proxy client:3002
    }
}
CADDY
  write_ct_file "$APP_DIR/.env" <<< "$ENV_CONTENT"
  pct exec "$CTID" -- chmod 600 "$APP_DIR/.env"
  pct exec "$CTID" -- chmod 644 "$APP_DIR/docker-compose.yml" "$APP_DIR/docker-compose.override.yml" "$APP_DIR/Caddyfile"
}

# ── In-Container-Setup ──────────────────────────────────────────────────────
install_docker_inner() {
  CURRENT_STAGE="Docker-Installation"
  ct_run "$APP_DIR" <<'SCRIPT'
set -Eeuo pipefail
export PATH="${PATH}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export LANG=C.UTF-8 LC_ALL=C.UTF-8
export DEBIAN_FRONTEND=noninteractive
APP_DIR="$1"

apt_retry() {
  local n
  for n in 1 2 3 4 5; do
    if apt-get -o Acquire::Retries=3 "$@"; then return 0; fi
    echo "apt-get $* fehlgeschlagen (Versuch ${n}/5, evtl. apt-Lock) – warte 10 s" >&2
    sleep 10
  done
  return 1
}

echo ">>> Paketliste aktualisieren"
apt_retry update -qq
apt_retry install -y -qq ca-certificates curl gnupg

if ! command -v docker >/dev/null 2>&1; then
  echo ">>> Docker CE aus dem offiziellen Debian-Repo installieren"
  mkdir -p /etc/apt/keyrings /etc/apt/sources.list.d
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL --retry 3 --retry-delay 2 https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc
  arch="$(dpkg --print-architecture)"
  # shellcheck disable=SC1091
  . /etc/os-release
  codename="${VERSION_CODENAME:-trixie}"
  echo "deb [arch=${arch} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian ${codename} stable" > /etc/apt/sources.list.d/docker.list
  apt_retry update -qq
  apt_retry install -y -qq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
else
  echo ">>> Docker bereits vorhanden: $(docker --version 2>/dev/null || echo unbekannt)"
fi

dpkg -s docker-ce >/dev/null 2>&1 || { echo "docker-ce ist nach der Installation nicht registriert." >&2; exit 1; }
apt-get check >/dev/null
command -v docker >/dev/null 2>&1 || { echo "docker-Binary fehlt nach der Installation." >&2; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "docker compose Plugin fehlt." >&2; exit 1; }

# Log-Rotation für alle Container (json-file), damit die 20-GB-Disk nicht vollläuft
mkdir -p /etc/docker
if [ ! -f /etc/docker/daemon.json ]; then
  cat > /etc/docker/daemon.json <<'JSON'
{"log-driver":"json-file","log-opts":{"max-size":"10m","max-file":"3"}}
JSON
fi

echo ">>> Docker-Daemon aktivieren/starten"
systemctl enable docker >/dev/null 2>&1 || true
systemctl start docker >/dev/null 2>&1 || true
ok=0
for i in $(seq 1 30); do
  if docker info >/dev/null 2>&1; then ok=1; break; fi
  sleep 2
done
[ "$ok" -eq 1 ] || { echo "Docker-Daemon antwortet nicht (systemctl status docker / journalctl -u docker)." >&2; exit 1; }

mkdir -p "$APP_DIR"
timedatectl set-timezone Europe/Berlin >/dev/null 2>&1 || true
echo ">>> Docker bereit: $(docker --version 2>/dev/null), $(docker compose version 2>/dev/null)"
SCRIPT
}

compose_pull_inner() {
  CURRENT_STAGE="Images ziehen"
  ct_run "$APP_DIR" <<'SCRIPT'
set -Eeuo pipefail
export PATH="${PATH}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export LANG=C.UTF-8 LC_ALL=C.UTF-8
APP_DIR="$1"
cd "$APP_DIR"
echo ">>> Compose-Datei pruefen (docker compose config -q)"
docker compose --profile with-webserver config -q || { echo "docker compose config meldet Fehler (docker-compose.yml/.env/Override prüfen)." >&2; exit 1; }
avail_kb=$(df -Pk / | awk 'NR==2 {print $4}')
if [ "${avail_kb:-0}" -lt 5242880 ]; then
  echo ">>> Hinweis: weniger als 5 GB frei auf / (${avail_kb} KiB) – Images/DB brauchen Platz." >&2
fi
echo ">>> Images ziehen (docker compose pull - ca. 1,1 GB Download, kann einige Minuten dauern)"
pulled=0
for n in 1 2 3; do
  if docker compose --profile with-webserver pull; then pulled=1; break; fi
  echo "docker compose pull fehlgeschlagen (Versuch ${n}/3) – warte 10 s" >&2
  sleep 10
done
[ "$pulled" -eq 1 ] || { echo "docker compose pull fehlgeschlagen – Images nicht erreichbar (GHCR/Docker Hub)." >&2; exit 1; }
echo ">>> Images bereit"
SCRIPT
}

setup_systemd_inner() {
  CURRENT_STAGE="systemd-Unit"
  ct_run "$APP_DIR" <<'SCRIPT'
set -Eeuo pipefail
export PATH="${PATH}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export LANG=C.UTF-8 LC_ALL=C.UTF-8
APP_DIR="$1"
mkdir -p /etc/systemd/system
cat > /etc/systemd/system/rybbit.service <<UNIT
[Unit]
Description=Rybbit Analytics (Docker Compose)
After=network-online.target docker.service
Wants=network-online.target
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${APP_DIR}
ExecStart=/usr/bin/docker compose --profile with-webserver up -d --remove-orphans
ExecStop=-/usr/bin/docker compose --profile with-webserver down
TimeoutStartSec=900

[Install]
WantedBy=multi-user.target
UNIT
chmod 644 /etc/systemd/system/rybbit.service
systemctl daemon-reload
systemctl enable rybbit >/dev/null 2>&1 || true
systemctl restart rybbit
SCRIPT
}

# ── HTTP-/Admin-Helfer ──────────────────────────────────────────────────────
app_url() { printf 'http://%s:%s' "$CT_IP" "$APP_PORT"; }

wait_health() {
  local url="$1" i code="000"
  # 300 × 2 s = bis zu 10 Minuten: der Backend-Cluster braucht nach einem
  # Neustart auf 2-vCPU-/Langsam-Disk-Hosts (Migrationen + Worker-Import)
  # teils 3–5 Minuten, bis Port 3001 lauscht.
  for (( i = 1; i <= 300; i++ )); do
    code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${url}${HEALTH_PATH}" 2>/dev/null || true)
    [[ "$code" == "200" ]] && return 0
    sleep 2
  done
  return 1
}

verify_stack() {
  CURRENT_STAGE="Verifikation"
  local ok=1 i active=0 health=0 ui=0 scriptjs=0
  local base code="000" ui_code="000" js_code="000"

  for (( i = 1; i <= 60; i++ )); do
    if pct exec "$CTID" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null; then
      active=1; break
    fi
    sleep 2
  done
  if (( active )); then
    msg_ok "Service ${SERVICE_NAME} ist aktiv"
  else
    msg_err "Service ${SERVICE_NAME} ist NICHT aktiv"
    ok=0
  fi

  base=$(app_url)
  if wait_health "$base"; then
    health=1
    msg_ok "Health-Check: ${base}${HEALTH_PATH} → HTTP 200"
  else
    msg_err "Health-Check antwortet nach 600 s nicht (letzter HTTP-Code: ${code:-000})."
    ok=0
  fi

  if (( health )); then
    for (( i = 1; i <= 90; i++ )); do
      ui_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${base}/" 2>/dev/null || true)
      case "$ui_code" in 200|301|302|307|308) ui=1; break ;; esac
      sleep 2
    done
    if (( ui )); then
      msg_ok "Web-UI: ${base}/ → HTTP ${ui_code}"
    else
      msg_err "Web-UI antwortet nach 180 s nicht (letzter HTTP-Code: ${ui_code:-000})."
      ok=0
    fi
    for (( i = 1; i <= 30; i++ )); do
      js_code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${base}/api/script.js" 2>/dev/null || true)
      [[ "$js_code" == "200" ]] && { scriptjs=1; break; }
      sleep 2
    done
    if (( scriptjs )); then
      msg_ok "Tracker-Script: ${base}/api/script.js → HTTP 200"
    else
      msg_err "Tracker-Script ${base}/api/script.js antwortet nicht (HTTP ${js_code:-000})."
      ok=0
    fi
  fi

  if (( ! ok )); then
    show_diagnostics || true
    msg_err "Installation unvollständig – siehe Ausgabe oben."
    exit 1
  fi
}

verify_admin_login() {
  CURRENT_STAGE="Login-Verifikation"
  local origin base payload code="000" i
  local body="$TMP_DIR/login.body" hdr="$TMP_DIR/login.headers" jar="$TMP_DIR/cookies.txt"
  base=$(app_url)
  origin="$base"
  payload=$(printf '{"email":"%s","password":"%s"}' "$ADMIN_EMAIL" "$ADMIN_PASSWORD")
  rm -f "$body" "$hdr" "$jar"
  for (( i = 1; i <= 30; i++ )); do
    code=$(printf '%s' "$payload" | curl -sS -o "$body" -D "$hdr" -c "$jar" -w '%{http_code}' --max-time 30 -X POST \
      -H 'Content-Type: application/json' -H "Origin: ${origin}" -H "Referer: ${origin}/login" \
      --data-binary @- "${origin}/api/auth/sign-in/email" 2>/dev/null || true)
    [[ "$code" == "200" ]] && break
    sleep 2
  done
  if [[ "$code" != "200" ]]; then
    msg_err "Login mit dem Admin-Konto fehlgeschlagen (HTTP ${code:-000})."
    show_diagnostics || true
    exit 1
  fi
  local sc
  sc=$(grep -i '^set-cookie:' "$hdr" 2>/dev/null || true)
  if [[ -z "$sc" ]]; then
    msg_err "Login lieferte kein Set-Cookie."
    exit 1
  fi
  if [[ "$sc" == *"Secure"* || "$sc" == *"secure"* ]]; then
    msg_err "Login-Cookie trägt das Secure-Flag – über ${base} würde der Browser es nicht senden."
    exit 1
  fi
  msg_ok "Login-Check (${ADMIN_EMAIL}) → HTTP 200, Cookie ohne Secure-Flag"

  code=$(curl -sS -o "$body" -b "$jar" -w '%{http_code}' --max-time 20 "${origin}/api/auth/get-session" 2>/dev/null || true)
  local sess sess_compact
  sess=$(cat "$body" 2>/dev/null || true)
  sess_compact=${sess// /}
  if [[ "$code" == "200" && "$sess" == *"$ADMIN_EMAIL"* ]]; then
    if [[ "$sess_compact" == *'"role":"admin"'* ]]; then
      msg_ok "Session-Cookie funktioniert (get-session HTTP 200, Rolle admin)"
    else
      msg_err "Erstes Konto hat nicht die Rolle admin (get-session ohne \"role\":\"admin\")."
      exit 1
    fi
  else
    msg_err "Session-Cookie-Test fehlgeschlagen (HTTP ${code:-000})."
    show_diagnostics || true
    exit 1
  fi
}

bootstrap_admin() {
  CURRENT_STAGE="Admin-Konto"
  local base origin name payload code="000" i
  base=$(app_url)
  origin="$base"
  name="${ADMIN_EMAIL%%@*}"
  payload=$(printf '{"email":"%s","name":"%s","password":"%s"}' "$ADMIN_EMAIL" "$name" "$ADMIN_PASSWORD")
  local body="$TMP_DIR/signup.body"
  rm -f "$body"
  for (( i = 1; i <= 30; i++ )); do
    code=$(printf '%s' "$payload" | curl -sS -o "$body" -w '%{http_code}' --max-time 30 -X POST \
      -H 'Content-Type: application/json' -H "Origin: ${origin}" -H "Referer: ${origin}/signup" \
      --data-binary @- "${origin}/api/auth/sign-up/email" 2>/dev/null || true)
    [[ "$code" == "200" || "$code" == "201" ]] && break
    sleep 2
  done
  if [[ "$code" != "200" && "$code" != "201" ]]; then
    msg_err "Admin-Konto konnte nicht angelegt werden (HTTP ${code:-000})."
    show_diagnostics || true
    exit 1
  fi
  local resp
  resp=$(cat "$body" 2>/dev/null || true)
  if [[ "$resp" != *"$ADMIN_EMAIL"* && "$resp" != *'"user"'* ]]; then
    msg_warn "Signup-Antwort unerwartet (HTTP $code) – prüfe Login."
  fi
  msg_ok "Admin-Konto angelegt: ${ADMIN_EMAIL}"

  env_set DISABLE_SIGNUP true
  write_ct_file "$APP_DIR/.env" <<< "$ENV_CONTENT"
  pct exec "$CTID" -- chmod 600 "$APP_DIR/.env"
  msg_info "Deaktiviere öffentliche Registrierung (DISABLE_SIGNUP=true)"
  ct_run "$APP_DIR" <<'SCRIPT'
set -Eeuo pipefail
export PATH="${PATH}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export LANG=C.UTF-8 LC_ALL=C.UTF-8
cd "$1"
docker compose --profile with-webserver up -d --force-recreate backend
SCRIPT
  if ! wait_health "$base"; then
    msg_err "Backend antwortet nach Deaktivierung der Registrierung nicht."
    show_diagnostics || true
    exit 1
  fi
  local cfg
  cfg=$(curl -sS --max-time 10 "${base}/api/config" 2>/dev/null || true)
  cfg=${cfg// /}
  if [[ "$cfg" == *'"disableSignup":true'* ]]; then
    msg_ok "Registrierung deaktiviert (disableSignup=true)"
  else
    msg_err "Konfiguration meldet disableSignup nicht als true (${cfg:0:160})."
    exit 1
  fi
  verify_admin_login
}

# ── Summary ─────────────────────────────────────────────────────────────────
summary() {
  local cfg cores mem rootfs size st url login_line
  cfg=$(pct config "$CTID" 2>/dev/null || true)
  cores=$(printf '%s\n' "$cfg" | LC_ALL=C awk -F': ' '/^cores:/ { print $2; exit }')
  mem=$(printf '%s\n' "$cfg" | LC_ALL=C awk -F': ' '/^memory:/ { print $2; exit }')
  rootfs=$(printf '%s\n' "$cfg" | LC_ALL=C awk -F': ' '/^rootfs:/ { print $2; exit }')
  size=$(printf '%s' "$rootfs" | sed -n 's/.*size=\([^,]*\).*/\1/p')
  st=${rootfs%%:*}
  url=$(env_get BASE_URL)
  [[ -n "$url" ]] || url=$(app_url)
  if [[ -n "$ADMIN_PASSWORD" ]]; then
    login_line=$(printf 'E-Mail %s%s%s / Passwort %s%s%s (einmalig angezeigt – sicher speichern; in der UI änderbar)' "$GN" "$ADMIN_EMAIL" "$CL" "$GN" "$ADMIN_PASSWORD" "$CL")
  else
    login_line=$(printf 'E-Mail %s%s%s (Passwort unverändert)' "$GN" "${ADMIN_EMAIL:-$(env_get RYBBIT_ADMIN_EMAIL)}" "$CL")
  fi

  printf '\n'
  msg_ok "${APP_NAME} wurde erfolgreich installiert."
  printf '  URL       : %s%s%s\n' "$GN" "$url" "$CL"
  printf '  Anmeldung : %s\n' "$login_line"
  printf '  Version   : %s (Images ghcr.io/rybbit-io/rybbit-*:%s, Upstream %s)\n' "$TARGET_TAG" "$TARGET_TAG" "$UPSTREAM_URL"
  printf '  Modus     : LAN-HTTP, Port %s (BASE_URL %s)\n' "$APP_PORT" "$url"
  printf '  Hostname  : %s\n' "$APP_SLUG"
  printf '  CTID      : %s\n' "$CTID"
  printf '  Ressourcen: %s vCPU, %s MB RAM, %s Disk' "${cores:-$CPU}" "${mem:-$RAM}" "${size:-${DISK}G}"
  [[ -n "$st" ]] && printf ' (%s)' "$st"
  printf '\n'
  if [[ -n "$CT_PASSWORD" ]]; then
    printf '  Root-PW   : %s (wird im Klartext angezeigt – danach ändern!)\n' "$CT_PASSWORD"
  fi
  printf '  Update    : bash -c "$(wget --no-cache --no-cookies -qLO - %s)" -- --update --id %s\n' "$RAW_URL" "$CTID"
  printf '  Status    : bash -c "$(wget --no-cache --no-cookies -qLO - %s)" -- --status --id %s\n' "$RAW_URL" "$CTID"
  printf '  Entfernen : bash -c "$(wget --no-cache --no-cookies -qLO - %s)" -- --uninstall --id %s --yes\n' "$RAW_URL" "$CTID"
  printf '  Konsole   : pct enter %s\n' "$CTID"
  printf '\n'
  printf '%sHinweise:%s\n' "$YW" "$CL"
  printf '  • Erster Login: Organisation + Website anlegen, Tracking-Snippet kopieren:\n'
  printf '      <script src="%s/api/script.js?siteId=1" defer></script>\n' "$url"
  printf '  • LAN-HTTP ist nur zum Testen/Intranet gedacht. Eine öffentliche HTTPS-Website\n'
  printf '    kann ein http-Script nicht laden (Mixed Content) – dafür Rybbit zusätzlich\n'
  printf '    über HTTPS/Domain + Reverse Proxy erreichbar machen.\n'
  printf '  • Die BASE_URL hängt an der CT-IP: statische IP oder DHCP-Reservierung setzen;\n'
  printf '    nach einem IP-Wechsel den Installer mit --update erneut ausführen.\n'
  printf '  • Telemetrie ist deaktiviert (DISABLE_TELEMETRY=true); öffentliche Registrierung\n'
  printf '    ist zu (DISABLE_SIGNUP=true) – weitere Nutzer legt der Admin in der Organisation an.\n'
}

# ── Update ──────────────────────────────────────────────────────────────────
resolve_existing_ctid() {
  [[ -n "$CTID" ]] && return 0
  local id
  id=$(find_ct_by_hostname)
  if [[ -n "$id" ]]; then
    CTID="$id"
    msg_info "Container ${CTID} (${APP_SLUG}) automatisch gefunden"
    return 0
  fi
  if (( NON_INTERACTIVE )); then
    die "Kein Container für '${APP_SLUG}' gefunden – --id <CTID> setzen."
  fi
  local input=""
  printf 'Container-ID der bestehenden Installation: '
  read -r input || true
  [[ -n "$input" ]] || die "Keine Container-ID angegeben."
  CTID="$input"
}

secret_hash() {
  printf '%s\n' "$1" | grep -E '^(BETTER_AUTH_SECRET|CLICKHOUSE_PASSWORD|POSTGRES_PASSWORD|REDIS_PASSWORD)=' | sort | sha256sum | cut -d' ' -f1
}

ensure_env_secret() { # $1 key, $2 length
  local k=$1 len=$2 cur
  cur=$(env_get "$k")
  if [[ -z "$cur" ]]; then
    env_set "$k" "$(gen_secret "$len")"
    msg_warn "Fehlenden Wert ${k} in .env neu generiert."
  fi
}

update_script() {
  CURRENT_STAGE="Update"
  ct_exists "$CTID" || die "Container ${CTID} existiert nicht."
  if ! container_running; then
    msg_info "Starte gestoppten Container ${CTID}"
    pct start "$CTID"
  fi
  wait_for_container

  local env_raw
  env_raw=$(pct exec "$CTID" -- cat "$APP_DIR/.env" 2>/dev/null || true)
  [[ -n "$env_raw" ]] || die "Keine Rybbit-Installation in CT ${CTID} (${APP_DIR}/.env fehlt)."
  ENV_CONTENT="$env_raw"
  local current_tag new_tag old_hash
  # Vor den Anpassungen (Version/URL/Secrets) sichern, damit echte Secret-
  # Änderungen (z. B. ergänzte Werte) am Ende auch gemeldet werden.
  old_hash=$(secret_hash "$ENV_CONTENT")
  current_tag=$(env_get RYBBIT_IMAGE_TAG); [[ -n "$current_tag" ]] || current_tag="unbekannt"
  new_tag=$(resolve_target_tag)
  msg_info "Version: ${current_tag} → ${new_tag}"

  # LAN-URL automatisch an eine geänderte CT-IP anpassen
  local cur_base cur_dom
  cur_base=$(env_get BASE_URL)
  cur_dom=$(env_get DOMAIN_NAME)
  if [[ "$cur_base" =~ ^http://[0-9.]+:${APP_PORT}$ && "$cur_base" != "http://${CT_IP}:${APP_PORT}" ]]; then
    env_set BASE_URL "http://${CT_IP}:${APP_PORT}"
    env_set DOMAIN_NAME "${CT_IP}:${APP_PORT}"
    msg_info "CT-IP geändert: BASE_URL → http://${CT_IP}:${APP_PORT}"
  elif [[ "$cur_dom" =~ ^[0-9.]+:${APP_PORT}$ && "$cur_dom" != "${CT_IP}:${APP_PORT}" ]]; then
    env_set DOMAIN_NAME "${CT_IP}:${APP_PORT}"
  fi
  [[ -n "$(env_get RYBBIT_ADMIN_EMAIL)" ]] || env_set RYBBIT_ADMIN_EMAIL "$ADMIN_EMAIL"

  env_set RYBBIT_INSTALLER_VERSION "$INSTALLER_VERSION"
  env_set RYBBIT_IMAGE_TAG "$new_tag"
  env_set IMAGE_TAG "$new_tag"
  if [[ -z "$(env_get LITE_DASHBOARD)" ]]; then env_set LITE_DASHBOARD false; fi
  ensure_env_secret BETTER_AUTH_SECRET 64
  ensure_env_secret CLICKHOUSE_PASSWORD 32
  ensure_env_secret POSTGRES_PASSWORD 32
  ensure_env_secret REDIS_PASSWORD 32
  local disable_signup disable_telemetry
  disable_signup=$(env_get DISABLE_SIGNUP); [[ -n "$disable_signup" ]] || env_set DISABLE_SIGNUP true
  disable_telemetry=$(env_get DISABLE_TELEMETRY); [[ -n "$disable_telemetry" ]] || env_set DISABLE_TELEMETRY true
  ADMIN_EMAIL=$(env_get RYBBIT_ADMIN_EMAIL)
  ADMIN_PASSWORD=""
  TARGET_TAG="$new_tag"

  mkdir -p "$TMP_DIR"
  local compose_tmp="$TMP_DIR/docker-compose.yml"
  if ! fetch_compose "$new_tag" "$compose_tmp"; then
    die "Upstream-Compose (${COMPOSE_RAW_BASE}/${new_tag}/docker-compose.yml) konnte nicht geladen/geprüft werden – Dateien unverändert."
  fi

  # Backup der alten Dateien im CT
  pct exec "$CTID" -- cp -p "$APP_DIR/docker-compose.yml" "$APP_DIR/docker-compose.yml.bak" 2>/dev/null || true
  pct exec "$CTID" -- cp -p "$APP_DIR/docker-compose.override.yml" "$APP_DIR/docker-compose.override.yml.bak" 2>/dev/null || true
  pct exec "$CTID" -- cp -p "$APP_DIR/Caddyfile" "$APP_DIR/Caddyfile.bak" 2>/dev/null || true
  pct exec "$CTID" -- cp -p "$APP_DIR/.env" "$APP_DIR/.env.bak" 2>/dev/null || true

  write_rybbit_files "$compose_tmp"
  if ! compose_pull_inner; then
    msg_warn "Image-Pull fehlgeschlagen – stelle vorherige Konfiguration wieder her."
    pct exec "$CTID" -- cp -p "$APP_DIR/docker-compose.yml.bak" "$APP_DIR/docker-compose.yml" 2>/dev/null || true
    pct exec "$CTID" -- cp -p "$APP_DIR/docker-compose.override.yml.bak" "$APP_DIR/docker-compose.override.yml" 2>/dev/null || true
    pct exec "$CTID" -- cp -p "$APP_DIR/Caddyfile.bak" "$APP_DIR/Caddyfile" 2>/dev/null || true
    pct exec "$CTID" -- cp -p "$APP_DIR/.env.bak" "$APP_DIR/.env" 2>/dev/null || true
    die "Update abgebrochen – alte Konfiguration wiederhergestellt, Daten unberührt."
  fi
  setup_systemd_inner
  verify_stack

  local new_hash
  new_hash=$(secret_hash "$ENV_CONTENT")
  if [[ "$new_hash" == "$old_hash" ]]; then
    msg_ok "Konfiguration/Secrets unverändert erhalten"
  else
    msg_warn "Secrets wurden ergänzt/neu generiert (Daten-Volumes unberührt)."
  fi
  summary
  msg_ok "Update abgeschlossen."
}

# ── Status ──────────────────────────────────────────────────────────────────
status_script() {
  CURRENT_STAGE="Status"
  resolve_existing_ctid
  ct_exists "$CTID" || die "Container ${CTID} existiert nicht."
  local state="stopped" svc="inactive" code="000" ver="unbekannt" signup="?" telemetry="?" url=""
  local ip="" env_raw=""
  container_running && state="running"
  if [[ "$state" == "running" ]]; then
    pct exec "$CTID" -- systemctl is-active --quiet "$SERVICE_NAME" 2>/dev/null && svc="active" || true
    ip=$(get_ct_ip "$CTID")
    if [[ -n "$ip" ]]; then
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "http://${ip}:${APP_PORT}${HEALTH_PATH}" 2>/dev/null || true)
      [[ -n "$code" ]] || code="000"
    fi
    env_raw=$(pct exec "$CTID" -- cat "$APP_DIR/.env" 2>/dev/null || true)
    if [[ -n "$env_raw" ]]; then
      ENV_CONTENT="$env_raw"
      ver=$(env_get RYBBIT_IMAGE_TAG); [[ -n "$ver" ]] || ver="unbekannt"
      signup=$(env_get DISABLE_SIGNUP); [[ -n "$signup" ]] || signup="?"
      telemetry=$(env_get DISABLE_TELEMETRY); [[ -n "$telemetry" ]] || telemetry="?"
      url=$(env_get BASE_URL)
    fi
  fi
  printf '  Container : %s (%s)\n' "$CTID" "$APP_SLUG"
  printf '  Zustand   : %s\n' "$state"
  printf '  Service   : %s (%s)\n' "$svc" "$SERVICE_NAME"
  printf '  IP        : %s\n' "${ip:-<keine>}"
  printf '  HTTP      : %s → http://%s:%s%s\n' "$code" "${ip:-<ip>}" "$APP_PORT" "$HEALTH_PATH"
  printf '  Version   : %s\n' "$ver"
  printf '  URL       : %s\n' "${url:-<unbekannt>}"
  printf '  Signup aus: %s | Telemetrie aus: %s\n' "$signup" "$telemetry"
  [[ "$state" == "running" && "$svc" == "active" && "$code" == "200" ]] || exit 1
}

# ── Uninstall ───────────────────────────────────────────────────────────────
uninstall_script() {
  CURRENT_STAGE="Uninstall"
  resolve_existing_ctid
  ct_exists "$CTID" || die "Container ${CTID} existiert nicht."
  if (( ! ASSUME_YES )); then
    if (( NON_INTERACTIVE )); then
      die "Uninstall im non-interactive Modus benötigt --yes."
    fi
    local answer=""
    printf 'Container %s (%s) inkl. Datenbank-Volumes wirklich löschen? [j/N]: ' "$CTID" "$APP_NAME"
    read -r answer || true
    [[ "$answer" =~ ^[jJyY]$ ]] || { msg_info "Abgebrochen."; exit 0; }
  fi
  if container_running; then
    pct stop "$CTID" --timeout 60 || true
  fi
  pct destroy "$CTID" --purge
  msg_ok "Container ${CTID} (${APP_NAME}) entfernt."
}

# ── Interaktion ─────────────────────────────────────────────────────────────
ask() { # <Prompt> <Default> <Zielvariable>
  local prompt=$1 default=$2 __var=$3 answer=""
  if (( NON_INTERACTIVE )); then
    printf -v "$__var" '%s' "$default"
    return
  fi
  if [[ -n "$default" ]]; then
    read -erp "${prompt} [${default}]: " answer || true
  else
    read -erp "${prompt}: " answer || true
  fi
  printf -v "$__var" '%s' "${answer:-$default}"
}
ask_yes_no() { # <Prompt> <Default y|n>
  local prompt=$1 default=${2:-n} answer=""
  if (( NON_INTERACTIVE )); then
    [[ "$default" == "y" ]]
    return
  fi
  read -r -p "${prompt} [j/N]: " answer || true
  answer=${answer:-$default}
  [[ "$answer" =~ ^[jJyY]$ ]]
}
ask_password() { # <Prompt> <Zielvariable>
  local prompt=$1 __var=$2 p1="" p2=""
  if (( NON_INTERACTIVE )); then
    return 0
  fi
  if [[ ! -t 0 ]]; then
    return 0
  fi
  while true; do
    read -rsp "${prompt} (leer = automatisch generieren, mind. 12 Zeichen): " p1 || true; echo
    if [[ -z "$p1" ]]; then
      printf -v "$__var" ''
      return 0
    fi
    if (( ${#p1} < 12 )); then
      msg_warn "Mindestens 12 Zeichen."
      continue
    fi
    case "$p1" in
      *[[:space:]]*|*\"*|*\'*|*\\*) msg_warn "Keine Leerzeichen, Anführungs- oder Backslash-Zeichen."; continue ;;
    esac
    read -rsp "Passwort wiederholen: " p2 || true; echo
    if [[ "$p1" == "$p2" ]]; then
      printf -v "$__var" '%s' "$p1"
      return 0
    fi
    msg_warn "Passwörter stimmen nicht überein."
  done
}

interactive_prompts() {
  (( NON_INTERACTIVE )) && return 0
  local input
  while true; do
    ask "Container-ID" "$CTID" input
    if ! validate_id_format "$input"; then continue; fi
    if ct_exists "$input" || qm_exists "$input"; then
      msg_err "ID $input ist bereits belegt."
      continue
    fi
    CTID="$input"
    break
  done
  ask "CPU-Kerne" "$CPU" CPU
  ask "RAM in MB" "$RAM" RAM
  ask "Disk in GB" "$DISK" DISK
  if ask_yes_no "Unprivileged Container (empfohlen)?" y; then UNPRIV=1; else UNPRIV=0; msg_warn "Privileged Container – mehr Host-Angriffsfläche."; fi
  ask "Statische IP (CIDR, leer = DHCP; empfohlen wegen BASE_URL)" "$STATIC_IP" STATIC_IP
  if [[ -n "$STATIC_IP" ]]; then ask "Gateway" "$GATEWAY" GATEWAY; fi
  ask_password "Root-Passwort für Container ${CTID}" CT_PASSWORD
  ask "Admin-E-Mail für Rybbit" "$ADMIN_EMAIL" ADMIN_EMAIL
  ask_password "Admin-Passwort für Rybbit" ADMIN_PASSWORD
  OPT_ID="$CTID"; OPT_CORES="$CPU"; OPT_MEMORY="$RAM"; OPT_DISK="$DISK"
  OPT_UNPRIV="$UNPRIV"; OPT_IP="$STATIC_IP"; OPT_GATEWAY="$GATEWAY"
  OPT_CT_PASSWORD="$CT_PASSWORD"; OPT_ADMIN_EMAIL="$ADMIN_EMAIL"; OPT_ADMIN_PASSWORD="$ADMIN_PASSWORD"
  CTID=""
  apply_runtime_defaults
  validate_options install || exit 1
}

# ── Hauptablauf ─────────────────────────────────────────────────────────────
main() {
  parse_args "$@"
  require_root
  require_pve
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
  : > "$LOG_FILE"
  chmod 600 "$LOG_FILE" 2>/dev/null || true
  exec > >(tee "$LOG_FILE") 2>&1
  if (( DEBUG )); then set -x; fi
  TMP_DIR=$(mktemp -d)
  trap cleanup EXIT
  trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR
  apply_runtime_defaults
  msg_info "${APP_NAME}-Installer ${INSTALLER_VERSION} (Log: ${LOG_FILE})"

  case "$ACTION" in
    status)
      validate_options update || exit 1
      status_script
      exit 0
      ;;
    uninstall)
      validate_options update || exit 1
      uninstall_script
      exit 0
      ;;
    update)
      validate_options update || exit 1
      resolve_existing_ctid
      validate_id_format "$CTID" || exit 1
      update_script
      exit 0
      ;;
  esac

  # Installations-Pfad: bestehenden eigenen CT finden oder neue ID wählen
  if [[ -n "$CTID" ]]; then
    validate_id_format "$CTID" || exit 1
    if ct_exists "$CTID" || qm_exists "$CTID"; then
      if ct_exists "$CTID" && [[ "$(pct_hostname "$CTID")" == "$APP_SLUG" ]]; then
        : # eigener CT → unten behandelt
      else
        die "ID ${CTID} ist bereits belegt (CT/VM) – bitte andere --id wählen."
      fi
    fi
  else
    existing=$(find_ct_by_hostname)
    if [[ -n "$existing" ]]; then
      CTID="$existing"
      msg_info "Bestehende Installations-Container ${CTID} (${APP_SLUG}) gefunden"
    else
      CTID=$(next_free_id)
    fi
  fi

  if ct_exists "$CTID"; then
    if (( FORCE )); then
      if (( ! ASSUME_YES )) && (( ! NON_INTERACTIVE )); then
        ask_yes_no "Container ${CTID} inkl. Daten löschen und neu installieren?" n || { msg_info "Abgebrochen."; exit 0; }
      elif (( NON_INTERACTIVE && ! ASSUME_YES )); then
        die "--force im non-interactive Modus benötigt --yes."
      fi
      local forced_id="$CTID"
      pct stop "$CTID" --timeout 60 2>/dev/null || true
      pct destroy "$CTID" --purge
      msg_ok "Alter Container ${forced_id} entfernt – Neuinstallation folgt."
      CTID="$forced_id"
    else
      msg_warn "Container ${CTID} existiert bereits."
      if (( NON_INTERACTIVE )) || ask_yes_no "Update von ${APP_NAME} in ${CTID} durchführen?" y; then
        validate_options update || exit 1
        update_script
        exit 0
      fi
      msg_info "Kein Update gewünscht – beende."
      exit 0
    fi
  fi

  interactive_prompts
  validate_options install || exit 1
  CT_PASSWORD="${CT_PASSWORD:-$(gen_secret 18)}"
  if [[ -z "$ADMIN_PASSWORD" ]]; then
    ADMIN_PASSWORD=$(gen_secret 20)
    msg_warn "Kein Admin-Passwort angegeben – Zufallspasswort generiert (wird in der Summary einmal angezeigt)."
  fi
  BETTER_AUTH_SECRET=$(gen_secret 64)
  CLICKHOUSE_PASSWORD=$(gen_secret 32)
  POSTGRES_PASSWORD=$(gen_secret 32)
  REDIS_PASSWORD=$(gen_secret 32)
  TARGET_TAG=$(resolve_target_tag)
  [[ -n "$TARGET_TAG" ]] || TARGET_TAG="$FALLBACK_TAG"
  msg_info "Rybbit-Version: ${TARGET_TAG}"

  # Compose früh laden/prüfen – noch vor pct create, damit ein Downloadfehler keinen CT hinterlässt.
  mkdir -p "$TMP_DIR"
  local compose_tmp="$TMP_DIR/docker-compose.yml"
  fetch_compose "$TARGET_TAG" "$compose_tmp" || die "Upstream-Compose (${COMPOSE_RAW_BASE}/${TARGET_TAG}/docker-compose.yml) konnte nicht geladen/geprüft werden."

  select_storage
  select_template
  create_container
  wait_for_container

  install_docker_inner

  build_fresh_env
  msg_info "Schreibe Compose-Dateien, Caddyfile und .env nach ${APP_DIR}"
  write_rybbit_files "$compose_tmp"

  compose_pull_inner
  setup_systemd_inner
  verify_stack
  bootstrap_admin
  summary
}

main "$@"
