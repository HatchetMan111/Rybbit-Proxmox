#!/usr/bin/env bash
# =============================================================================
#  📊 Rybbit-Proxmox – Mock-Harness
#  Testet install/rybbit.sh gegen eine gemockte Proxmox- und Container-Umgebung
#  (unshare -r, Fake-Binaries für Host + CT, Mock-HTTP für Health/Auth/Config).
#  Usage: bash harness/run.sh [-v]   (Exit 0 = alle Cases grün)
# =============================================================================
set -u
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
SCRIPT="$ROOT/install/rybbit.sh"
[[ -f "$SCRIPT" ]] || { echo "✘ Installer nicht gefunden: $SCRIPT"; exit 1; }
command -v unshare >/dev/null 2>&1 || { echo "✘ unshare fehlt (util-linux)"; exit 1; }

MK=$(mktemp -d /tmp/rybbit-harness.XXXXXX)
KEEP="${HARNESS_KEEP:-0}"
cleanup() {
  if [[ "$KEEP" == "1" ]]; then echo "(Behalten: $MK)"; else rm -rf "$MK"; fi
}
trap cleanup EXIT

HS="$MK/state"
HOSTBIN="$MK/bin-host"
MOCKS="$MK/mocks-inner"
CASES="$MK/cases"
CT_IP="10.120.5.42"
VERBOSE="${HARNESS_VERBOSE:-0}"
mkdir -p "$HS/templates" "$HOSTBIN" "$MOCKS" "$CASES" "$MK/etc" "$MK/opt" \
         "$MK/var/log" "$MK/root" "$MK/tmp" "$MK/usr/bin" "$MK/usr/local/bin" \
         "$MK/etc/systemd/system" "$MK/etc/docker"

PASSED=0; FAILED=0; CUR_NAME=""; CUR_DIR=""; CASE_N=0
pass() { PASSED=$((PASSED + 1)); echo "  ✔ $CUR_NAME – $1"; }
fail() { FAILED=$((FAILED + 1)); echo "  ✘ $CUR_NAME – $1"; [[ -n "${2:-}" ]] && echo "      ↳ $2"; }
t()    { CASE_N=$((CASE_N + 1)); CUR_NAME="$1"; CUR_DIR="$CASES/case.$(printf %02d "$CASE_N")"; mkdir -p "$CUR_DIR"; }

assert_exit() {
  local want="$1" got="$2"
  if [[ "$got" == "$want" ]]; then pass "exit=$got (erwartet $want)"
  else fail "exit=$got, erwartet $want"; [[ "$VERBOSE" == "1" ]] && dump_case; fi
}
assert_nonzero() {
  local got="$1"
  if [[ "$got" != "0" ]]; then pass "exit=$got (≠0, erwartet)"
  else fail "exit=0, Fehler erwartet"; [[ "$VERBOSE" == "1" ]] && dump_case; fi
}
assert_out() {
  if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe enthält: $1"
  else fail "Ausgabe enthält NICHT: $1"; [[ "$VERBOSE" == "1" ]] && dump_case; fi
}
assert_no_out() {
  if /bin/grep -qF -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then fail "Ausgabe enthält (sollte nicht): $1"
  else pass "Ausgabe enthält nicht: $1"; fi
}
assert_out_re() {
  if /bin/grep -qE -- "$1" "$CUR_DIR/out.log" 2>/dev/null; then pass "Ausgabe matcht: $1"
  else fail "Ausgabe matcht NICHT: $1"; [[ "$VERBOSE" == "1" ]] && dump_case; fi
}
assert_file() {
  if [[ -f "$1" ]]; then pass "Datei: ${1#"$MK"}"
  else fail "Datei fehlt: ${1#"$MK"}"; fi
}
assert_no_file() {
  if [[ ! -e "$1" ]]; then pass "Datei fehlt (korrekt): ${1#"$MK"}"
  else fail "Datei existiert (sollte nicht): ${1#"$MK"}"; fi
}
assert_fcontains() {
  if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then pass "$(basename "$1") enthält: $2"
  else fail "$(basename "$1") enthält NICHT: $2"; fi
}
assert_no_fcontains() {
  if [[ -f "$1" ]] && /bin/grep -qF -- "$2" "$1"; then fail "$(basename "$1") enthält (sollte nicht): $2"
  else pass "$(basename "$1") enthält nicht (korrekt): $2"; fi
}
assert_calls() {
  local want="$1" needle="$2" got
  got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
  if [[ "$got" -ge "$want" ]]; then pass "Calls ≥$want: $needle (ist $got)"
  else fail "Calls <$want: $needle (ist $got)"; fi
}
assert_no_calls() {
  local needle="$1" got
  got=$(/bin/grep -cF -- "$needle" "$HS/calls.log" 2>/dev/null || true)
  if [[ "$got" -eq 0 ]]; then pass "Calls 0: $needle"
  else fail "Calls >0 (unerwartet): $needle (ist $got)"; fi
}
dump_case() {
  echo "---- out.log ($CUR_NAME) ----"; tail -n 100 "$CUR_DIR/out.log" 2>/dev/null
  echo "---- calls.log ----"; tail -n 60 "$HS/calls.log" 2>/dev/null
}

# ── Fixture: Upstream-Compose (Marker wie im echten Rybbit-Compose) ──────────
cat > "$MK/fixture-compose.yml" <<'COMPOSE'
# Rybbit Upstream-Compose (Test-Fixture)
services:
  caddy:
    profiles: ["with-webserver"]
    image: caddy:2.11.9
    ports:
      - "80:80"
      - "443:443"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile

  clickhouse:
    image: clickhouse/clickhouse-server:26.3.62.3
    environment:
      CLICKHOUSE_DB: ${CLICKHOUSE_DB:-analytics}
      CLICKHOUSE_PASSWORD: ${CLICKHOUSE_PASSWORD:-frog}
    ports:
      - "127.0.0.1:8123:8123"

  postgres:
    image: postgres:17.4
    environment:
      POSTGRES_USER: ${POSTGRES_USER:-frog}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:-frog}
      POSTGRES_DB: ${POSTGRES_DB:-analytics}
    ports:
      - "127.0.0.1:5432:5432"

  redis:
    image: redis:8.6.4-alpine
    ports:
      - "127.0.0.1:6379:6379"

  backend:
    image: ghcr.io/rybbit-io/rybbit-backend:${IMAGE_TAG:-latest}
    environment:
      - NODE_ENV=production
      - CLICKHOUSE_PASSWORD=${CLICKHOUSE_PASSWORD:-frog}
      - POSTGRES_PASSWORD=${POSTGRES_PASSWORD:-frog}
      - REDIS_PASSWORD=${REDIS_PASSWORD:-changeme}
      - BETTER_AUTH_SECRET=${BETTER_AUTH_SECRET}
      - BASE_URL=${BASE_URL}
      - DISABLE_SIGNUP=${DISABLE_SIGNUP}
      - DISABLE_TELEMETRY=${DISABLE_TELEMETRY}
    ports:
      - "${HOST_BACKEND_PORT:-127.0.0.1:3001:3001}"

  client:
    image: ghcr.io/rybbit-io/rybbit-client:${IMAGE_TAG:-latest}
    environment:
      - NODE_ENV=production
      - NEXT_PUBLIC_BACKEND_URL=${BASE_URL}
    ports:
      - "${HOST_CLIENT_PORT:-127.0.0.1:3002:3002}"

volumes:
  clickhouse-data:
  postgres-data:
  redis-data:
  caddy_data:
  caddy_config:
COMPOSE

# ── Host-Mocks ──────────────────────────────────────────────────────────────
cat > "$HOSTBIN/mock-sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$HOSTBIN/mock-pvesh" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesh $*" >> "$HS/calls.log"
if [[ "${1:-}" == "get" && "${2:-}" == "/cluster/nextid" ]]; then
  printf '"%s"\n' "$(cat "$HS/nextid" 2>/dev/null || echo 150)"
  exit 0
fi
exit 0
EOF

cat > "$HOSTBIN/mock-qm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "qm $*" >> "$HS/calls.log"
case "${1:-}" in
  list) printf '      VMID NAME                 STATUS     MEM(MB)    BOOTDISK(GB) PID\n'; cat "$HS/qm_list" 2>/dev/null; exit 0 ;;
  status) if /bin/grep -qE "^[[:space:]]*${2:-}[[:space:]]" "$HS/qm_list" 2>/dev/null; then exit 0; else exit 2; fi ;;
  *) exit 0 ;;
esac
EOF

cat > "$HOSTBIN/mock-pvesm" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pvesm $*" >> "$HS/calls.log"
cat "$HS/pvesm_rows"
EOF

cat > "$HOSTBIN/mock-pveam" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "pveam $*" >> "$HS/calls.log"
case "${1:-}" in
  update) exit 0 ;;
  available) cat "$HS/pveam_available"; exit 0 ;;
  list)
    for f in "$HS/templates"/*; do
      [[ -e "$f" ]] || continue
      printf 'local:vztmpl/%s  123.93MB\n' "$(basename "$f")"
    done
    exit 0 ;;
  download)
    [[ -f "$HS/download_fail" ]] && exit 1
    touch "$HS/templates/$(basename "${*: -1}")"
    exit 0 ;;
  *) exit 0 ;;
esac
EOF

cat > "$HOSTBIN/mock-dpkg" <<'EOF'
#!/usr/bin/env bash
set -u
if [[ "${1:-}" == "--print-architecture" ]]; then
  cat "$HARNESS_STATE/arch" 2>/dev/null || echo amd64
fi
exit 0
EOF

cat > "$HOSTBIN/mock-pct" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "pct $*" >> "$HS/calls.log"
cmd="${1:-}"; id="${2:-}"
shift || true; shift || true

case "$cmd" in
  list)
    printf 'VMID       Status     Lock Name\n'
    cat "$HS/ct_list" 2>/dev/null
    exit 0 ;;
  status)
    f="$HS/ct_${id}.status"
    [[ -f "$f" ]] || exit 2
    echo "status: $(cat "$f")"; exit 0 ;;
  config)
    [[ -f "$HS/ct_${id}.status" ]] || exit 2
    echo "hostname: $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)"
    echo "cores: $(cat "$HS/ct_${id}.cores" 2>/dev/null || echo 2)"
    echo "memory: $(cat "$HS/ct_${id}.memory" 2>/dev/null || echo 4096)"
    echo "swap: $(cat "$HS/ct_${id}.swap" 2>/dev/null || echo 2048)"
    echo "onboot: $(cat "$HS/ct_${id}.onboot" 2>/dev/null || echo 0)"
    echo "unprivileged: $(cat "$HS/ct_${id}.unpriv" 2>/dev/null || echo 1)"
    echo "features: $(cat "$HS/ct_${id}.features" 2>/dev/null || echo nesting=1,keyctl=1)"
    echo "rootfs: $(cat "$HS/ct_${id}.rootfs" 2>/dev/null || echo local-lvm:vm-$id-disk-0,size=20G)"
    echo "description: $(cat "$HS/ct_${id}.description" 2>/dev/null || echo rybbit)"
    exit 0 ;;
  set)
    prev=""
    for a in "$@"; do
      case "$a" in
        --onboot) prev="onboot" ;;
        --memory) prev="memory" ;;
        --cores) prev="cores" ;;
        *)
          case "$prev" in
            onboot) echo "$a" > "$HS/ct_${id}.onboot" ;;
            memory) echo "$a" > "$HS/ct_${id}.memory" ;;
            cores) echo "$a" > "$HS/ct_${id}.cores" ;;
          esac
          prev=""
          ;;
      esac
    done
    exit 0 ;;
  create)
    if [[ -f "$HS/create_fail" ]]; then echo "mock: pct create fehlgeschlagen" >&2; exit 255; fi
    tmpl="$1"; shift
    tmpl_base="${tmpl##*/}"
    if [[ ! -f "$HS/templates/$tmpl_base" ]]; then
      echo "mock: Template $tmpl nicht vorhanden" >&2; exit 2
    fi
    hostname="ct-$id"; rootfs="local-lvm:vm-$id-disk-0,size=20G"; cores=2; memory=4096
    swap=2048; net0=""; unpriv=1; features=""; desc=""; startflag=0
    prev=""
    for a in "$@"; do
      case "$prev" in
        --hostname) hostname="$a" ;;
        --cores) cores="$a" ;;
        --memory) memory="$a" ;;
        --swap) swap="$a" ;;
        --rootfs) st="${a%%:*}"; sz="${a##*:}"; rootfs="${st}:vm-${id}-disk-0,size=${sz}G" ;;
        --net0) net0="$a" ;;
        --unprivileged) unpriv="$a" ;;
        --features) features="$a" ;;
        --description) desc="$a" ;;
        --start) startflag="$a" ;;
      esac
      prev="$a"
    done
    { echo "TEMPLATE=$tmpl"; printf 'ARGS=%s\n' "$*"; } > "$HS/ct_${id}.create"
    echo "$hostname" > "$HS/ct_${id}.hostname"
    echo "$cores" > "$HS/ct_${id}.cores"
    echo "$memory" > "$HS/ct_${id}.memory"
    echo "$swap" > "$HS/ct_${id}.swap"
    echo "$rootfs" > "$HS/ct_${id}.rootfs"
    echo "$net0" > "$HS/ct_${id}.net0"
    echo "$unpriv" > "$HS/ct_${id}.unpriv"
    echo "$features" > "$HS/ct_${id}.features"
    echo "$desc" > "$HS/ct_${id}.description"
    echo "0" > "$HS/ct_${id}.onboot"
    if [[ "$startflag" == "1" ]]; then
      echo "running" > "$HS/ct_${id}.status"
      echo "$id running $hostname" >> "$HS/ct_list"
    else
      echo "stopped" > "$HS/ct_${id}.status"
      echo "$id stopped $hostname" >> "$HS/ct_list"
    fi
    if [[ "$net0" =~ ip=([0-9.]+)/([0-9]+) ]]; then
      echo "${BASH_REMATCH[1]}" > "$HS/ct_ip"
    fi
    c=$(cat "$HS/create_count" 2>/dev/null || echo 0); echo $((c + 1)) > "$HS/create_count"
    exit 0 ;;
  start)
    [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
    echo "running" > "$HS/ct_${id}.status"
    /bin/sed -i "s|^$id .*|$id running $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
    exit 0 ;;
  stop)
    [[ -f "$HS/ct_${id}.status" ]] || { echo "mock: CT $id unbekannt" >&2; exit 2; }
    echo "stopped" > "$HS/ct_${id}.status"
    /bin/sed -i "s|^$id .*|$id stopped $(cat "$HS/ct_${id}.hostname" 2>/dev/null || echo ct-$id)|" "$HS/ct_list"
    exit 0 ;;
  destroy)
    /bin/sed -i "/^$id /d" "$HS/ct_list"
    rm -f "$HS/ct_${id}".status "$HS/ct_${id}".create "$HS/ct_${id}".hostname \
          "$HS/ct_${id}".onboot "$HS/ct_${id}".cores "$HS/ct_${id}".memory \
          "$HS/ct_${id}".swap "$HS/ct_${id}".rootfs "$HS/ct_${id}".net0 \
          "$HS/ct_${id}".unpriv "$HS/ct_${id}".features "$HS/ct_${id}".description
    exit 0 ;;
  exec)
    [[ "${1:-}" == "--" ]] && shift
    if [[ ! -f "$HS/ct_${id}.status" || "$(cat "$HS/ct_${id}.status" 2>/dev/null)" != "running" ]]; then
      echo "mock: CT $id läuft nicht" >&2
      echo "pct exec $id (ABGELEHNT – CT gestoppt)" >> "$HS/calls.log"
      exit 255
    fi
    if [[ -f "$HS/exec_fail" ]]; then echo "mock: exec erzwingt Fehler" >&2; exit 255; fi
    rewrite_path() {
      local a="$1"
      case "$a" in "$MK"/*|"$MK") printf '%s' "$a"; return ;; esac
      a="${a//\/tmp\//$MK/tmp/}"
      a="${a//\/opt\/rybbit/$MK/opt/rybbit}"
      a="${a//\/etc\//$MK/etc/}"
      a="${a//\/var\/log\//$MK/var/log/}"
      a="${a//\/root\//$MK/root/}"
      a="${a//\/usr\/local\//$MK/usr/local/}"
      a="${a//\/usr\/bin\//$MK/usr/bin/}"
      printf '%s' "$a"
    }
    newargs=()
    for a in "$@"; do newargs+=("$(rewrite_path "$a")"); done
    exec env -i PATH="$MK/mocks-inner:$MK/usr/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
        HARNESS_STATE="$HS" MKROOT="$MK" HOME=/root TERM=dumb LANG=C.UTF-8 "${newargs[@]}"
    ;;
  *) exit 0 ;;
esac
EOF

cat > "$HOSTBIN/mock-curl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
orig="$*"
url=""; outfile=""; writefmt=""; data=""; dumpheader=""; cookiejar=""; cookie=""
while (( $# > 0 )); do
  case "$1" in
    -o|--output) outfile="${2:-}"; shift 2 ;;
    -w|--write-out) writefmt="${2:-}"; shift 2 ;;
    -D|--dump-header) dumpheader="${2:-}"; shift 2 ;;
    -c|--cookie-jar) cookiejar="${2:-}"; shift 2 ;;
    -b|--cookie) cookie="${2:-}"; shift 2 ;;
    -H|--header|-X|--request|--max-time|-m|--connect-timeout|--retry|--retry-delay)
      shift 2 ;;
    --data-binary|--data|--data-raw|-d) data="${2:-}"; shift 2 ;;
    --) shift ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
if [[ "$data" == "@-" ]]; then data=$(cat 2>/dev/null || true); fi
echo "curl $orig" >> "$HS/calls.log" 2>/dev/null || true

emit_body() {
  if [[ -n "$outfile" ]]; then
    [[ "$outfile" != "/dev/null" ]] && printf '%s' "$1" > "$outfile"
  else
    printf '%s' "$1"
  fi
}
emit_code() { if [[ "$writefmt" == *http_code* ]]; then printf '%s' "$1"; fi; }
emit_headers() { # $1 code, $2 extra header lines
  if [[ -n "$dumpheader" ]]; then
    printf 'HTTP/1.1 %s OK\r\ncontent-type: application/json\r\n' "$1" > "$dumpheader"
    [[ -n "${2:-}" ]] && printf '%b\r\n' "$2" >> "$dumpheader"
    printf '\r\n' >> "$dumpheader"
  fi
}
respond() { # $1 code, $2 body, $3 extra headers, $4 exit
  emit_headers "$1" "${3:-}"
  emit_body "$2"
  emit_code "$1"
  exit "${4:-0}"
}
env_signup_disabled() {
  local v
  v=$(/bin/sed -n 's/^DISABLE_SIGNUP=//p' "$MK/opt/rybbit/.env" 2>/dev/null | head -n1)
  [[ "$v" == "true" ]]
}
json_field() { # $1 json, $2 field
  printf '%s' "$1" | /bin/sed -n "s/.*\"$2\":\"\\([^\"]*\\)\".*/\\1/p" | head -n1
}

case "$url" in
  https://api.github.com/repos/rybbit-io/rybbit/releases/latest)
    if [[ -f "$HS/release_fail" ]]; then emit_code 000; exit 22; fi
    tag=$(cat "$HS/latest_tag" 2>/dev/null || echo 2.10.0)
    respond 200 "{\"tag_name\":\"v${tag}\"}" "" ;;
  https://raw.githubusercontent.com/rybbit-io/rybbit/*/docker-compose.yml)
    if [[ -f "$HS/compose_fail" ]]; then emit_code 000; exit 22; fi
    if [[ -n "$outfile" && "$outfile" != "/dev/null" ]]; then
      cp "$MK/fixture-compose.yml" "$outfile"
    else
      cat "$MK/fixture-compose.yml"
    fi
    emit_code 200
    exit 0 ;;
esac

if [[ "$url" =~ ^http://10\.[0-9]+\.[0-9]+\.[0-9]+:8779/ ]]; then
  path=$(printf '%s' "$url" | /bin/sed -E 's#^http://[^/]+##')
  if [[ -f "$HS/health_fail" && "$path" == "/api/health" ]]; then emit_code 000; exit 7; fi
  if [[ ! -f "$HS/stack_running" ]]; then emit_code 000; exit 7; fi
  case "$path" in
    /api/health)
      respond 200 "OK" "" ;;
    /api/script.js)
      if [[ -f "$HS/script_fail" ]]; then respond 500 "err" ""; fi
      respond 200 "/* rybbit tracker mock */" "" ;;
    /api/config)
      if [[ -f "$HS/config_signup_fail" ]]; then
        respond 200 '{"disableSignup":false,"mapboxToken":"","liteDashboard":false}' ""
      elif env_signup_disabled; then
        respond 200 '{"disableSignup":true,"mapboxToken":"","liteDashboard":false}' ""
      else
        respond 200 '{"disableSignup":false,"mapboxToken":"","liteDashboard":false}' ""
      fi ;;
    /api/auth/sign-up/email)
      if [[ -f "$HS/signup_fail" ]]; then respond 400 '{"message":"mock signup fail"}' ""; fi
      if env_signup_disabled; then respond 403 '{"message":"signup disabled"}' ""; fi
      email=$(json_field "$data" email); password=$(json_field "$data" password)
      if [[ -z "$email" || -z "$password" ]]; then respond 400 '{"message":"missing fields"}' ""; fi
      printf '%s' "$email" > "$HS/admin_email"
      printf '%s' "$password" > "$HS/admin_password"
      touch "$HS/admin_created"
      respond 200 "{\"user\":{\"email\":\"${email}\",\"role\":\"admin\"}}" "" ;;
    /api/auth/sign-in/email)
      if [[ -f "$HS/login_fail" ]]; then respond 401 '{"message":"mock login fail"}' ""; fi
      if [[ ! -f "$HS/admin_created" ]]; then respond 401 '{"message":"no admin"}' ""; fi
      email=$(json_field "$data" email); password=$(json_field "$data" password)
      want_e=$(cat "$HS/admin_email" 2>/dev/null || true); want_p=$(cat "$HS/admin_password" 2>/dev/null || true)
      if [[ "$email" != "$want_e" || "$password" != "$want_p" ]]; then
        respond 401 '{"message":"invalid credentials"}' ""; fi
      if [[ -n "$cookiejar" ]]; then
        printf '# Netscape HTTP Cookie File\n.example\tTRUE\t/\tFALSE\t0\tbetter-auth.session_token\tmocktoken\n' > "$cookiejar"
      fi
      if [[ -f "$HS/secure_cookie" ]]; then
        respond 200 "{\"user\":{\"email\":\"${email}\"}}" "set-cookie: better-auth.session_token=mocktoken; Path=/; HttpOnly; Secure; SameSite=Lax" ""
      else
        respond 200 "{\"user\":{\"email\":\"${email}\"}}" "set-cookie: better-auth.session_token=mocktoken; Path=/; HttpOnly; SameSite=Lax" ""
      fi ;;
    /api/auth/get-session)
      if [[ -z "$cookie" || ! -s "$cookie" ]]; then respond 401 '{"message":"no cookie"}' ""; fi
      email=$(cat "$HS/admin_email" 2>/dev/null || true)
      if [[ -f "$HS/session_user" ]]; then
        respond 200 "{\"session\":{\"id\":\"mock\"},\"user\":{\"email\":\"${email}\",\"role\":\"user\"}}" ""
      else
        respond 200 "{\"session\":{\"id\":\"mock\"},\"user\":{\"email\":\"${email}\",\"role\":\"admin\"}}" ""
      fi ;;
    /)
      if [[ -f "$HS/ui_fail" ]]; then respond 500 "err" ""; fi
      respond 200 "<html><body>Rybbit mock</body></html>" "" ;;
    *)
      echo "curl mock: unerwarteter Pfad: ${path:-<leer>}" >&2
      exit 22 ;;
  esac
fi
echo "curl mock: unerwartete URL: ${url:-<leer>}" >&2
exit 22
EOF

# ── Inner-Container-Mocks ───────────────────────────────────────────────────
cat > "$MOCKS/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

cat > "$MOCKS/apt-get" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
MK="$(dirname "$HS")"
echo "apt-get $*" >> "$HS/calls.log"
while [[ "${1:-}" == "-o" || "${1:-}" == "-q" || "${1:-}" == "-qq" ]]; do
  if [[ "$1" == "-o" ]]; then shift 2; else shift; fi
done
sub="${1:-}"; shift || true
if [[ "$sub" == "update" ]]; then
  [[ -f "$HS/apt_fail" ]] && exit 100
  exit 0
fi
if [[ "$sub" == "install" ]]; then
  for a in "$@"; do
    case "$a" in
      docker-ce|docker-ce-cli|containerd.io|docker-buildx-plugin|docker-compose-plugin)
        echo "$a" >> "$HS/installed_pkgs"
        ln -sf "$MK/mock-docker" "$MK/mocks-inner/docker"
        ln -sf "$MK/mock-docker" "$MK/usr/bin/docker"
        ;;
    esac
  done
  exit 0
fi
exit 0
EOF

cat > "$MOCKS/dpkg" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "--print-architecture" ]]; then
  echo amd64
  exit 0
fi
if [[ "${1:-}" == "-s" ]]; then
  /bin/grep -qx -- "${2:-}" "$HS/installed_pkgs" 2>/dev/null && exit 0
  exit 1
fi
exit 0
EOF

cat > "$MOCKS/curl" <<'EOF'
#!/usr/bin/env bash
set -u
outfile=""; url=""
while (( $# > 0 )); do
  case "$1" in
    -o|--output) outfile="${2:-}"; shift 2 ;;
    --retry|--retry-delay|--max-time|-m|-H|--header) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
case "$url" in
  https://download.docker.com/linux/debian/gpg)
    body="-----BEGIN PGP PUBLIC KEY BLOCK-----
MOCK
-----END PGP PUBLIC KEY BLOCK-----"
    if [[ -n "$outfile" ]]; then printf '%s\n' "$body" > "$outfile"; else printf '%s\n' "$body"; fi
    exit 0 ;;
esac
echo "inner-curl mock: unerwartete URL: ${url:-<leer>}" >&2
exit 22
EOF

cat > "$MOCKS/timedatectl" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
cat > "$MOCKS/journalctl" <<'EOF'
#!/usr/bin/env bash
echo "-- mock journalctl --"
exit 0
EOF
cat > "$MOCKS/ip" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
ipaddr=$(cat "$HS/ct_ip" 2>/dev/null || echo 10.120.5.42)
if [[ "${1:-}" == "-4" ]]; then
  echo "2: eth0    inet ${ipaddr}/24 brd 10.120.5.255 scope global eth0"
  exit 0
fi
echo "1: lo: <LOOPBACK,UP> inet 127.0.0.1/8"
echo "2: eth0: <BROADCAST,MULTICAST,UP> inet ${ipaddr}/24"
EOF
cat > "$MOCKS/hostname" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
if [[ "${1:-}" == "-I" ]]; then cat "$HS/ct_ip" 2>/dev/null || echo 10.120.5.42; else echo rybbit; fi
exit 0
EOF

cat > "$MOCKS/systemctl" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "systemctl $*" >> "$HS/calls.log"
sub="${1:-}"; shift || true
quiet=0; svc=""
for a in "$@"; do
  case "$a" in
    --quiet|-q) quiet=1 ;;
    -*) ;;
    *) [[ -z "$svc" ]] && svc="$a" ;;
  esac
done
svc="${svc%.service}"
start_unit() {
  [[ -n "$svc" ]] || return 0
  if [[ "$svc" == "rybbit" ]]; then
    if [[ -f "$HS/systemctl_fail" ]]; then echo "mock: systemctl start rybbit fehlgeschlagen" >&2; return 1; fi
    touch "$HS/stack_running"
    touch "$HS/svc_${svc}.active"
  fi
  touch "$HS/svc_${svc}.active"
  return 0
}
stop_unit() {
  [[ -n "$svc" ]] || return 0
  rm -f "$HS/svc_${svc}.active"
  if [[ "$svc" == "rybbit" ]]; then rm -f "$HS/stack_running"; fi
}
case "$sub" in
  daemon-reload) exit 0 ;;
  enable) echo "$svc" >> "$HS/enabled_units"; exit 0 ;;
  start) start_unit; exit $? ;;
  stop) stop_unit; exit 0 ;;
  restart) stop_unit; start_unit; rc=$?; echo "restart $svc" >> "$HS/restarts.log"; exit "$rc" ;;
  is-active)
    if [[ -f "$HS/svc_${svc}.active" ]]; then (( quiet )) || echo "active"; exit 0; fi
    (( quiet )) || echo "inactive"; exit 3 ;;
  is-enabled) exit 0 ;;
  status) echo "mock: ${svc:-unknown} active (mock)"; exit 0 ;;
  *) exit 0 ;;
esac
EOF

cat > "$MK/mock-docker" <<'EOF'
#!/usr/bin/env bash
set -u
HS="${HARNESS_STATE:?}"
echo "docker $*" >> "$HS/calls.log"
sub="${1:-}"
case "$sub" in
  --version|-v) echo "Docker version 28.5.1, build mock"; exit 0 ;;
  info) exit 0 ;;
  volume|network) exit 0 ;;
  compose)
    shift
    cwd="$PWD"
    while (( $# > 0 )); do
      case "$1" in
        --profile|-f|--file|--env-file|--project-name|-p) shift 2 ;;
        --project-directory) cwd="${2:-$PWD}"; shift 2 ;;
        -*) shift ;;
        *) break ;;
      esac
    done
    csub="${1:-}"; shift || true
    case "$csub" in
      version) echo "Docker Compose version v5.8.1"; exit 0 ;;
      config)
        [[ -f "$HS/compose_config_fail" ]] && { echo "mock: compose config fehlgeschlagen" >&2; exit 15; }
        [[ -f "$cwd/docker-compose.yml" ]] || { echo "docker-compose.yml fehlt" >&2; exit 15; }
        [[ -f "$cwd/docker-compose.override.yml" ]] || { echo "docker-compose.override.yml fehlt" >&2; exit 15; }
        [[ -f "$cwd/Caddyfile" ]] || { echo "Caddyfile fehlt" >&2; exit 15; }
        [[ -f "$cwd/.env" ]] || { echo ".env fehlt" >&2; exit 15; }
        /bin/grep -qE '^IMAGE_TAG=v' "$cwd/.env" || { echo "IMAGE_TAG fehlt in .env" >&2; exit 15; }
        /bin/grep -q 'ghcr.io/rybbit-io/rybbit-backend:' "$cwd/docker-compose.yml" || exit 15
        /bin/grep -q 'ghcr.io/rybbit-io/rybbit-client:' "$cwd/docker-compose.yml" || exit 15
        /bin/grep -q 'NODE_ENV: development' "$cwd/docker-compose.override.yml" || exit 15
        /bin/grep -q 'start_period: 180s' "$cwd/docker-compose.override.yml" || exit 15
        /bin/grep -q ':8779' "$cwd/Caddyfile" || exit 15
        /bin/grep -q "connect-src 'self'" "$cwd/Caddyfile" || exit 15
        exit 0 ;;
      pull)
        if [[ -f "$HS/pull_fail" ]]; then
          if [[ "$(cat "$HS/pull_fail")" == "once" ]]; then rm -f "$HS/pull_fail"; fi
          echo "mock: docker compose pull fehlgeschlagen" >&2
          exit 1
        fi
        /bin/grep -E '^[[:space:]]*image:' "$cwd/docker-compose.yml" > "$HS/images_pulled"
        echo "pulled $(tr '\n' ' ' < "$HS/images_pulled")"
        exit 0 ;;
      up)
        [[ -f "$HS/up_fail" ]] && { echo "mock: compose up fehlgeschlagen" >&2; exit 1; }
        touch "$HS/stack_running"
        echo "up $* ($cwd)" >> "$HS/stack_up.log"
        exit 0 ;;
      down) rm -f "$HS/stack_running"; exit 0 ;;
      ps)
        echo "NAME                    STATUS"
        if [[ -f "$HS/stack_running" ]]; then
          echo "rybbit-caddy-1          running"
          echo "rybbit-clickhouse-1     running"
          echo "rybbit-postgres-1       running"
          echo "rybbit-redis-1          running"
          echo "rybbit-backend-1        running"
          echo "rybbit-client-1         running"
        fi
        exit 0 ;;
      logs) echo "mock compose logs (caddy/clickhouse/postgres/redis/backend/client)"; exit 0 ;;
      exec) exit 0 ;;
      *) exit 0 ;;
    esac ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$HOSTBIN"/mock-* "$MOCKS"/* "$MK/mock-docker"
ln -sf "$HOSTBIN/mock-curl"  "$HOSTBIN/curl"
ln -sf "$HOSTBIN/mock-pct"   "$HOSTBIN/pct"
ln -sf "$HOSTBIN/mock-qm"    "$HOSTBIN/qm"
ln -sf "$HOSTBIN/mock-pvesh" "$HOSTBIN/pvesh"
ln -sf "$HOSTBIN/mock-pveam" "$HOSTBIN/pveam"
ln -sf "$HOSTBIN/mock-pvesm" "$HOSTBIN/pvesm"
ln -sf "$HOSTBIN/mock-dpkg"  "$HOSTBIN/dpkg"
ln -sf "$HOSTBIN/mock-sleep" "$HOSTBIN/sleep"

# ── State-Reset ─────────────────────────────────────────────────────────────
reset_state() {
  rm -rf "$HS" "${MK:?}/opt" "${MK:?}/etc/systemd/system" "${MK:?}/etc/docker" "${MK:?}/var/log" \
         "${MK:?}/root" "${MK:?}/tmp" "${MK:?}/usr/bin" "${MK:?}/usr/local"
  mkdir -p "$HS/templates" "$MK/opt" "$MK/etc/systemd/system" "$MK/etc/docker" \
           "$MK/var/log" "$MK/root" "$MK/tmp" "$MK/usr/bin" "$MK/usr/local/bin"
  rm -f "$MOCKS/docker"
  echo "$CT_IP" > "$HS/ct_ip"
  echo "150" > "$HS/nextid"
  echo "2.10.0" > "$HS/latest_tag"
  echo "amd64" > "$HS/arch"
  : > "$HS/ct_list"
  : > "$HS/qm_list"
  : > "$HS/calls.log"
  : > "$HS/installed_pkgs"
  touch "$HS/templates/debian-13-standard_13.6-1_amd64.tar.zst"
  touch "$HS/templates/debian-12-standard_12.12-1_amd64.tar.zst"
  cat > "$MK/etc/os-release" <<'OSR'
ID=debian
VERSION_CODENAME=trixie
OSR
  cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        47526168        23600000   66.80%
local-lvm     lvmthin     active       165195776        20000000       145195776   12.11%
ROWS
  cat > "$HS/pveam_available" <<'AVAIL'
system          debian-13-standard_13.6-1_amd64.tar.zst
system          debian-13-standard_13.6-1_arm64.tar.zst
system          debian-12-standard_12.12-1_amd64.tar.zst
AVAIL
}

run_installer() {
  ( unshare -r env -i PATH="$HOSTBIN:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
      RYBBIT_LOG_FILE="$CUR_DIR/installer.log" \
      bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
  local ec=$?
  /bin/sleep 0.15
  echo "$ec"
}
run_installer_env() {
  local envs="$1"; shift
  local -a ev=()
  read -r -a ev <<< "$envs"
  ( unshare -r env -i PATH="$HOSTBIN:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
      RYBBIT_LOG_FILE="$CUR_DIR/installer.log" "${ev[@]}" \
      bash "$SCRIPT" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
  local ec=$?
  /bin/sleep 0.15
  echo "$ec"
}
run_installer_bash_c() {
  ( unshare -r env -i PATH="$HOSTBIN:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
      HARNESS_STATE="$HS" HOME=/root TERM=dumb LANG=C.UTF-8 \
      RYBBIT_LOG_FILE="$CUR_DIR/installer.log" \
      bash -c "$(cat "$SCRIPT")" "$@" < /dev/null > "$CUR_DIR/out.log" 2>&1 )
  local ec=$?
  /bin/sleep 0.15
  echo "$ec"
}

ENV_MOCK="$MK/opt/rybbit/.env"
COMPOSE_MOCK="$MK/opt/rybbit/docker-compose.yml"
OVERRIDE_MOCK="$MK/opt/rybbit/docker-compose.override.yml"
CADDY_MOCK="$MK/opt/rybbit/Caddyfile"
UNIT_MOCK="$MK/etc/systemd/system/rybbit.service"

exec > >(tee "$MK/harness.log") 2>&1
echo "════════════════════════════════════════════════════════════"
echo " 📊 Rybbit-Proxmox Harness – $(date +%H:%M:%S)"
echo "════════════════════════════════════════════════════════════"

# ════════════════ A. Argumente & Validierung ════════════════
t "--help"
reset_state
ec=$(run_installer --help); assert_exit 0 "$ec"
assert_out "--update"; assert_out "--admin-email"; assert_out "--admin-password"; assert_out "--non-interactive"; assert_out "8779"

t "unbekannte Option"
reset_state
ec=$(run_installer --bogus); assert_exit 1 "$ec"; assert_out "Unbekannte Option"

t "--id ungültig / belegt (CT)"
reset_state
ec=$(run_installer --id abc --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige Container-ID"
reset_state
ec=$(run_installer --id 50 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige Container-ID"
reset_state
echo "150 stopped admidio" >> "$HS/ct_list"; echo "stopped" > "$HS/ct_150.status"; echo "admidio" > "$HS/ct_150.hostname"
ec=$(run_installer --id 150 --non-interactive); assert_exit 1 "$ec"; assert_out "bereits belegt"

t "--id belegt (VM)"
reset_state
echo "150 VerkaufBareInstanz stopped 4096 32.00 0" >> "$HS/qm_list"
ec=$(run_installer --id 150 --non-interactive); assert_exit 1 "$ec"; assert_out "bereits belegt"

t "--cores / --memory / --disk / --swap ungültig"
reset_state
ec=$(run_installer --cores abc --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige CPU-Anzahl"
reset_state
ec=$(run_installer --memory 256 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige RAM-Größe"
reset_state
ec=$(run_installer --disk 2 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige Disk-Größe"
reset_state
ec=$(run_installer --swap 70000 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige Swap-Größe"

t "--ip / --gateway ungültig"
reset_state
ec=$(run_installer --ip 10.0.0.5 --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige statische IP"
reset_state
ec=$(run_installer --gateway 10.0.0.1 --non-interactive); assert_exit 1 "$ec"; assert_out "braucht --ip"
reset_state
ec=$(run_installer --ip 10.0.0.5/24 --gateway nope --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültiges Gateway"

t "--admin-email / --admin-password / --version ungültig"
reset_state
ec=$(run_installer --admin-email 'nope' --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige Admin-E-Mail"
reset_state
ec=$(run_installer --admin-password 'kurz' --non-interactive); assert_exit 1 "$ec"; assert_out "mindestens 12 Zeichen"
reset_state
ec=$(run_installer --admin-password 'mit leerzeichen 123' --non-interactive); assert_exit 1 "$ec"; assert_out "keine Leerzeichen"
reset_state
ec=$(run_installer --version 'bad/tag' --non-interactive); assert_exit 1 "$ec"; assert_out "Ungültige App-Version"

t "--debug zeigt bash-Trace"
reset_state
ec=$(run_installer --debug --disk 2 --non-interactive); assert_exit 1 "$ec"
assert_out_re '^\+ msg_err'

# ════════════════ B. Frische Installation (Defaults) ════════════════
t "Standard-Installation (non-interactive, Defaults)"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "erfolgreich installiert"
assert_out "http://10.120.5.42:8779"
assert_out "CTID      : 150"
assert_out "Anmeldung : E-Mail admin@rybbit.local / Passwort"
assert_out "Modus     : LAN-HTTP, Port 8779"
assert_out "2 vCPU, 4096 MB RAM, 20 GB Disk"
assert_out "local-lvm (Thin-Pool"
assert_out "-- --update --id 150"
assert_out "-- --status --id 150"
assert_out "-- --uninstall --id 150 --yes"
assert_out "Hinweise:"
assert_out "DISABLE_SIGNUP=true"
assert_fcontains "$HS/ct_150.create" "--hostname rybbit"
assert_fcontains "$HS/ct_150.create" "--unprivileged 1"
assert_fcontains "$HS/ct_150.create" "--features nesting=1,keyctl=1"
assert_fcontains "$HS/ct_150.create" "--rootfs local-lvm:20"
assert_fcontains "$HS/ct_150.create" "--memory 4096"
assert_fcontains "$HS/ct_150.create" "--cores 2"
assert_fcontains "$HS/ct_150.create" "--swap 2048"
assert_fcontains "$HS/ct_150.create" "--start 0"
assert_fcontains "$HS/ct_150.create" "debian-13-standard_13.6-1_amd64.tar.zst"
assert_fcontains "$HS/ct_150.create" "ip=dhcp"
if [[ "$(cat "$HS/ct_150.onboot" 2>/dev/null)" == "1" ]]; then pass "onboot=1 nach pct set"; else fail "onboot nicht 1"; fi
assert_file "$ENV_MOCK"
assert_fcontains "$ENV_MOCK" "RYBBIT_IMAGE_TAG=v2.10.0"
assert_fcontains "$ENV_MOCK" "IMAGE_TAG=v2.10.0"
assert_fcontains "$ENV_MOCK" "BASE_URL=http://10.120.5.42:8779"
assert_fcontains "$ENV_MOCK" "DOMAIN_NAME=10.120.5.42:8779"
assert_fcontains "$ENV_MOCK" "DISABLE_TELEMETRY=true"
assert_fcontains "$ENV_MOCK" "DISABLE_SIGNUP=true"
assert_fcontains "$ENV_MOCK" "CLUSTER_WORKERS=2"
assert_fcontains "$ENV_MOCK" "POSTGRES_USER=rybbit"
assert_fcontains "$ENV_MOCK" "RYBBIT_ADMIN_EMAIL=admin@rybbit.local"
assert_no_fcontains "$ENV_MOCK" "frog"
assert_no_fcontains "$ENV_MOCK" "changeme"
if /bin/grep -qE '^BETTER_AUTH_SECRET=[A-Za-z0-9]{64}$' "$ENV_MOCK"; then pass "BETTER_AUTH_SECRET 64 Zeichen"; else fail "BETTER_AUTH_SECRET fehlt/zu kurz"; fi
if /bin/grep -qE '^CLICKHOUSE_PASSWORD=[A-Za-z0-9]{32}$' "$ENV_MOCK"; then pass "ClickHouse-Passwort generiert"; else fail "ClickHouse-Passwort fehlt"; fi
if /bin/grep -qE '^POSTGRES_PASSWORD=[A-Za-z0-9]{32}$' "$ENV_MOCK"; then pass "Postgres-Passwort generiert"; else fail "Postgres-Passwort fehlt"; fi
if /bin/grep -qE '^REDIS_PASSWORD=[A-Za-z0-9]{32}$' "$ENV_MOCK"; then pass "Redis-Passwort generiert"; else fail "Redis-Passwort fehlt"; fi
if [[ "$(stat -c '%a' "$ENV_MOCK" 2>/dev/null)" == "600" ]]; then pass ".env Rechte 600"; else fail ".env Rechte nicht 600"; fi
assert_fcontains "$COMPOSE_MOCK" 'ghcr.io/rybbit-io/rybbit-backend:${IMAGE_TAG:-latest}'
assert_fcontains "$COMPOSE_MOCK" 'ghcr.io/rybbit-io/rybbit-client:${IMAGE_TAG:-latest}'
assert_file "$OVERRIDE_MOCK"
assert_fcontains "$OVERRIDE_MOCK" 'ports: !override'
assert_fcontains "$OVERRIDE_MOCK" '8779:8779'
assert_fcontains "$OVERRIDE_MOCK" 'NODE_ENV: development'
assert_fcontains "$OVERRIDE_MOCK" 'start_period: 180s'
assert_file "$CADDY_MOCK"
assert_fcontains "$CADDY_MOCK" 'auto_https off'
assert_fcontains "$CADDY_MOCK" ':8779 {'
assert_fcontains "$CADDY_MOCK" "connect-src 'self'"
assert_fcontains "$CADDY_MOCK" "script-src 'self' 'unsafe-inline' 'unsafe-eval'"
assert_fcontains "$CADDY_MOCK" 'reverse_proxy backend:3001'
assert_fcontains "$CADDY_MOCK" 'reverse_proxy client:3002'
assert_file "$UNIT_MOCK"
assert_fcontains "$UNIT_MOCK" "Type=oneshot"
assert_fcontains "$UNIT_MOCK" "RemainAfterExit=yes"
assert_fcontains "$UNIT_MOCK" "WorkingDirectory="
assert_fcontains "$UNIT_MOCK" "docker compose --profile with-webserver up -d --remove-orphans"
assert_fcontains "$UNIT_MOCK" "docker compose --profile with-webserver down"
assert_file "$HS/admin_created"
assert_fcontains "$HS/admin_email" "admin@rybbit.local"
if /bin/grep -qE '^[A-Za-z0-9]{20}$' "$HS/admin_password" 2>/dev/null; then pass "Admin-Passwort generiert (20 Zeichen)"; else fail "Admin-Passwort fehlt/zu kurz"; fi
assert_calls 1 "install -y -qq docker-ce"
assert_calls 1 "docker compose --profile with-webserver pull"
assert_calls 1 "systemctl restart rybbit"
assert_calls 1 "/api/auth/sign-up/email"
assert_calls 1 "/api/auth/sign-in/email"
assert_calls 1 "/api/auth/get-session"
assert_calls 1 "up -d --force-recreate backend"
assert_file "$HS/stack_running"
if [[ "$(cat "$HS/ct_150.status" 2>/dev/null)" == "running" ]]; then pass "CT 150 running"; else fail "CT 150 nicht running"; fi

# ════════════════ C. Optionen ════════════════
t "Installation mit allen Optionen"
reset_state
ec=$(run_installer --non-interactive --id 151 --cores 4 --memory 8192 --disk 30 --swap 4096 \
  --ip 10.120.5.43/24 --gateway 10.120.5.1 --ct-password rootpw123 \
  --admin-email ops@example.de --admin-password 'SicheresPasswort123' --version 2.10.0); assert_exit 0 "$ec"
assert_out "http://10.120.5.43:8779"
assert_out "E-Mail ops@example.de / Passwort SicheresPasswort123"
assert_out "v2.10.0"
assert_fcontains "$HS/ct_151.create" "--cores 4"
assert_fcontains "$HS/ct_151.create" "--memory 8192"
assert_fcontains "$HS/ct_151.create" "--rootfs local-lvm:30"
assert_fcontains "$HS/ct_151.create" "ip=10.120.5.43/24"
assert_fcontains "$HS/ct_151.create" "gw=10.120.5.1"
assert_fcontains "$ENV_MOCK" "BASE_URL=http://10.120.5.43:8779"
assert_fcontains "$ENV_MOCK" "RYBBIT_ADMIN_EMAIL=ops@example.de"
assert_fcontains "$ENV_MOCK" "RYBBIT_IMAGE_TAG=v2.10.0"
assert_fcontains "$ENV_MOCK" "IMAGE_TAG=v2.10.0"
assert_fcontains "$HS/admin_email" "ops@example.de"
assert_fcontains "$HS/admin_password" "SicheresPasswort123"
assert_no_out "Anmeldung : E-Mail admin@rybbit.local"

t "Umgebungsvariablen (APP_PASSWORD / ADMIN_EMAIL / RAM / DISK)"
reset_state
ec=$(run_installer_env "ADMIN_EMAIL=env@example.de APP_PASSWORD=EnvPasswort123456 RAM=3072 DISK=16" --non-interactive --id 152); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_152.create" "--memory 3072"
assert_fcontains "$HS/ct_152.create" "--rootfs local-lvm:16"
assert_fcontains "$HS/admin_email" "env@example.de"
assert_fcontains "$HS/admin_password" "EnvPasswort123456"

# ════════════════ D. Storage & Template ════════════════
t "Storage: Thin-Pool fast voll → Fallback auf dir"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        46306168        24820000   65.10%
local-lvm     lvmthin     active       165195776       141400000        23795776   85.60%
ROWS
ec=$(run_installer --non-interactive --id 150 --disk 16); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local ("
assert_fcontains "$HS/ct_150.create" "--rootfs local:16"

t "Storage: alles zu voll → Abbruch vor pct create"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local             dir     active        71126168        68000000         3126168   95.60%
local-lvm     lvmthin     active       165195776       162000000         3195776   98.10%
ROWS
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Kein Storage hat genug freien Platz"
assert_no_file "$HS/ct_150.create"

t "Storage: explizit vorgegeben trotz Reserve-Verletzung"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local-lvm     lvmthin     active       165195776       141400000        23795776   85.60%
ROWS
ec=$(run_installer --non-interactive --id 150 --storage local-lvm --disk 12); assert_exit 0 "$ec"
assert_out "Reserve-Regel"
assert_fcontains "$HS/ct_150.create" "--rootfs local-lvm:12"

t "Storage: explizit zu groß / unbekannt"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
local-lvm     lvmthin     active       165195776       141400000        23795776   85.60%
ROWS
ec=$(run_installer --non-interactive --id 150 --storage local-lvm --disk 30); assert_exit 1 "$ec"
assert_out "hat nur"
reset_state
ec=$(run_installer --non-interactive --id 150 --storage foo); assert_exit 1 "$ec"
assert_out "existiert nicht"

t "Storage: inaktive Storage wird übersprungen"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status     Total (KiB)      Used (KiB) Available (KiB)        %
FujiBackUp         pbs   inactive               0                0                0    0.00%
local             dir     active        71126168        47526168        23600000   66.80%
ROWS
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local (22.5 GB frei)"

t "Storage: Bytes-Format (alte PVE-Version)"
reset_state
cat > "$HS/pvesm_rows" <<'ROWS'
Name             Type     Status            Total (B)         Used (B)    Available (B)        %
local             dir     active      76304646144      50000000000      26304646144   65.50%
ROWS
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "Storage automatisch gewählt: local (24.5 GB frei)"

t "Template: nur arm64 → Fehler"
reset_state
cat > "$HS/pveam_available" <<'AVAIL'
system          debian-13-standard_13.6-1_arm64.tar.zst
AVAIL
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Kein Template"; assert_no_file "$HS/ct_150.create"

t "Template: Fallback Debian 12"
reset_state
cat > "$HS/pveam_available" <<'AVAIL'
system          debian-12-standard_12.12-1_amd64.tar.zst
AVAIL
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_fcontains "$HS/ct_150.create" "debian-12-standard_12.12-1_amd64.tar.zst"

t "Template: Download-Fehler, aber lokal vorhanden"
reset_state
touch "$HS/download_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"

# ════════════════ E. One-Liner-Formen ════════════════
t "One-Liner mit --"
reset_state
ec=$(run_installer_bash_c -- --non-interactive --id 150); assert_exit 0 "$ec"

t "One-Liner ohne Trenner (\$0=--non-interactive)"
reset_state
ec=$(run_installer_bash_c --non-interactive --id 150); assert_exit 0 "$ec"

t "One-Liner mit überzähligen Anführungszeichen"
reset_state
ec=$(run_installer_bash_c -- --non-interactive --id 150 '"' "'"); assert_exit 0 "$ec"

t "Update über One-Liner"
ec=$(run_installer_bash_c -- --update --id 150); assert_exit 0 "$ec"
assert_out "Update abgeschlossen"

# ════════════════ F. Update ════════════════
t "Update: neue Version, Secrets/Konfiguration bleiben erhalten"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
printf 'CUSTOM_SETTING=keepme\n' >> "$ENV_MOCK"
cp "$ENV_MOCK" "$CUR_DIR/env.before"
echo "2.11.0" > "$HS/latest_tag"
touch "$MK/opt/rybbit/data-marker"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 0 "$ec"
assert_out "Version: v2.10.0 → v2.11.0"
assert_out "Update abgeschlossen"
assert_out "unverändert erhalten"
assert_fcontains "$ENV_MOCK" "RYBBIT_IMAGE_TAG=v2.11.0"
assert_fcontains "$ENV_MOCK" "IMAGE_TAG=v2.11.0"
assert_fcontains "$ENV_MOCK" "CUSTOM_SETTING=keepme"
assert_fcontains "$ENV_MOCK" "DISABLE_SIGNUP=true"
assert_fcontains "$ENV_MOCK" "RYBBIT_ADMIN_EMAIL=admin@rybbit.local"
for k in BETTER_AUTH_SECRET CLICKHOUSE_PASSWORD POSTGRES_PASSWORD REDIS_PASSWORD; do
  a=$(/bin/sed -n "s/^${k}=//p" "$CUR_DIR/env.before"); b=$(/bin/sed -n "s/^${k}=//p" "$ENV_MOCK")
  if [[ -n "$a" && "$a" == "$b" ]]; then pass "${k} erhalten"; else fail "${k} verändert"; fi
done
assert_file "$MK/opt/rybbit/data-marker"
assert_file "$MK/opt/rybbit/.env.bak"
assert_file "$MK/opt/rybbit/docker-compose.yml.bak"
assert_fcontains "$COMPOSE_MOCK" 'ghcr.io/rybbit-io/rybbit-backend:${IMAGE_TAG:-latest}'
assert_file "$HS/stack_running"

t "Update: fehlendes Secret wird ergänzt und gemeldet"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
before_secret=$(/bin/sed -n 's/^BETTER_AUTH_SECRET=//p' "$ENV_MOCK")
/bin/sed -i '/^BETTER_AUTH_SECRET=/d' "$ENV_MOCK"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 0 "$ec"
assert_out "Secrets wurden ergänzt/neu generiert"
after_secret=$(/bin/sed -n 's/^BETTER_AUTH_SECRET=//p' "$ENV_MOCK")
if [[ -n "$after_secret" && "$after_secret" != "$before_secret" ]]; then pass "BETTER_AUTH_SECRET neu erzeugt"; else fail "BETTER_AUTH_SECRET nicht neu erzeugt"; fi

t "Update mit gepinnter Version"
ec=$(run_installer --non-interactive --update --id 150 --version 2.10.0); assert_exit 0 "$ec"
assert_fcontains "$ENV_MOCK" "RYBBIT_IMAGE_TAG=v2.10.0"
assert_fcontains "$ENV_MOCK" "IMAGE_TAG=v2.10.0"

t "Update: Release-API nicht erreichbar → Fallback"
reset_state
echo "2.11.0" > "$HS/latest_tag"
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
echo "2.11.0" > "$HS/latest_tag"
touch "$HS/release_fail"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 0 "$ec"
assert_out "Version: v2.11.0 → v2.10.0"
assert_fcontains "$ENV_MOCK" "RYBBIT_IMAGE_TAG=v2.10.0"

t "Update: Compose nicht ladbar → Dateien unverändert"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
echo "2.11.0" > "$HS/latest_tag"
touch "$HS/compose_fail"
before_c=$(sha256sum "$COMPOSE_MOCK" | cut -d' ' -f1)
before_e=$(sha256sum "$ENV_MOCK" | cut -d' ' -f1)
ec=$(run_installer --non-interactive --update --id 150); assert_exit 1 "$ec"
assert_out "konnte nicht geladen/geprüft"
if [[ "$(sha256sum "$COMPOSE_MOCK" | cut -d' ' -f1)" == "$before_c" ]]; then pass "Compose unverändert"; else fail "Compose verändert"; fi
if [[ "$(sha256sum "$ENV_MOCK" | cut -d' ' -f1)" == "$before_e" ]]; then pass ".env unverändert"; else fail ".env verändert"; fi

t "Update startet gestoppten CT"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
echo "stopped" > "$HS/ct_150.status"
rm -f "$HS/stack_running" "$HS/svc_rybbit.active"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 0 "$ec"
assert_out "Starte gestoppten Container"
if [[ "$(cat "$HS/ct_150.status")" == "running" ]]; then pass "CT wieder running"; else fail "CT nicht gestartet"; fi

t "Update: geänderte CT-IP → BASE_URL/DOMAIN_NAME aktualisiert"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
echo "10.120.5.99" > "$HS/ct_ip"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 0 "$ec"
assert_out "CT-IP geändert"
assert_fcontains "$ENV_MOCK" "BASE_URL=http://10.120.5.99:8779"
assert_fcontains "$ENV_MOCK" "DOMAIN_NAME=10.120.5.99:8779"

t "Update: pull schlägt fehl → alte Dateien wiederhergestellt"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
echo "2.11.0" > "$HS/latest_tag"
before_c=$(sha256sum "$COMPOSE_MOCK" | cut -d' ' -f1)
before_e=$(sha256sum "$ENV_MOCK" | cut -d' ' -f1)
echo "always" > "$HS/pull_fail"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 1 "$ec"
assert_out "alte Konfiguration wiederhergestellt"
if [[ "$(sha256sum "$ENV_MOCK" | cut -d' ' -f1)" == "$before_e" ]]; then pass ".env wiederhergestellt"; else fail ".env nicht wiederhergestellt"; fi
if [[ "$(sha256sum "$COMPOSE_MOCK" | cut -d' ' -f1)" == "$before_c" ]]; then pass "Compose wiederhergestellt"; else fail "Compose nicht wiederhergestellt"; fi
assert_file "$HS/stack_running"

t "Update: fehlender CT / fehlende Installation"
reset_state
ec=$(run_installer --non-interactive --update --id 999); assert_exit 1 "$ec"; assert_out "existiert nicht"
reset_state
echo "150 stopped fremdapp" >> "$HS/ct_list"; echo "stopped" > "$HS/ct_150.status"; echo "fremdapp" > "$HS/ct_150.hostname"
ec=$(run_installer --non-interactive --update --id 150); assert_exit 1 "$ec"; assert_out "Keine Rybbit-Installation"

# ════════════════ G. Status ════════════════
t "Status: laufend, gesund"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
ec=$(run_installer --status --id 150); assert_exit 0 "$ec"
assert_out "Zustand   : running"
assert_out "Service   : active"
assert_out "HTTP      : 200"
assert_out "Version   : v2.10.0"
assert_out "URL       : http://10.120.5.42:8779"
assert_out "Signup aus: true | Telemetrie aus: true"

t "Status: CT gestoppt → exit 1"
echo "stopped" > "$HS/ct_150.status"
ec=$(run_installer --status --id 150); assert_exit 1 "$ec"
assert_out "Zustand   : stopped"

t "Status: Health kaputt → exit 1"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
rm -f "$HS/stack_running"
ec=$(run_installer --status --id 150); assert_exit 1 "$ec"
assert_out "HTTP      : 000"

t "Status: automatisch per Hostname gefunden"
touch "$HS/stack_running"
ec=$(run_installer --status); assert_exit 0 "$ec"
assert_out "Container : 150"

t "Status: unbekannter CT"
ec=$(run_installer --status --id 999); assert_exit 1 "$ec"
assert_out "existiert nicht"

# ════════════════ H. Uninstall ════════════════
t "Uninstall: Schutz ohne --yes"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
ec=$(run_installer --uninstall --id 150 --non-interactive); assert_exit 1 "$ec"
assert_out "benötigt --yes"
assert_file "$HS/ct_150.status"

t "Uninstall mit --yes"
ec=$(run_installer --uninstall --id 150 --yes); assert_exit 0 "$ec"
assert_out "entfernt"
assert_no_file "$HS/ct_150.status"
assert_calls 1 "pct destroy 150 --purge"

t "Uninstall: unbekannter CT"
ec=$(run_installer --uninstall --id 150 --yes); assert_exit 1 "$ec"
assert_out "existiert nicht"

# ════════════════ I. Idempotenz & --force ════════════════
t "Erneuter Lauf auf bestehendem CT → Update"
reset_state
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "existiert bereits"
assert_out "Update abgeschlossen"
if [[ "$(cat "$HS/create_count" 2>/dev/null)" == "1" ]]; then pass "kein zweites pct create"; else fail "pct create mehrfach"; fi

t "Installation ohne --id findet eigenen CT per Hostname"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_out "Bestehende Installations-Container 150"
if [[ "$(cat "$HS/create_count" 2>/dev/null)" == "1" ]]; then pass "kein zweites pct create"; else fail "pct create mehrfach"; fi

t "--force non-interactive ohne --yes → Fehler"
ec=$(run_installer --non-interactive --force --id 150); assert_exit 1 "$ec"
assert_out "benötigt --yes"

t "--force mit --yes → neu installieren"
ec=$(run_installer --non-interactive --force --yes --id 150); assert_exit 0 "$ec"
assert_out "entfernt – Neuinstallation folgt"
if [[ "$(cat "$HS/create_count" 2>/dev/null)" == "2" ]]; then pass "pct create erneut (count=2)"; else fail "create_count=$(cat "$HS/create_count" 2>/dev/null)"; fi
assert_file "$HS/ct_150.create"

t "nächste freie ID überspringt belegten CT"
reset_state
echo "130 running belegt" >> "$HS/ct_list"; echo "running" > "$HS/ct_130.status"; echo "belegt" > "$HS/ct_130.hostname"
echo "130" > "$HS/nextid"
ec=$(run_installer --non-interactive); assert_exit 0 "$ec"
assert_file "$HS/ct_131.create"
assert_out "CTID      : 131"

# ════════════════ J. Fehlerkette ════════════════
t "pct create schlägt fehl → vollständige Fehlerkette"
reset_state
touch "$HS/create_fail"
ec=$(run_installer --non-interactive --id 150); assert_nonzero "$ec"
assert_out "FEHLER"
assert_out "Phase     : Container-Erstellung"
assert_out "Befehl    :"
assert_out "CTID      : 150"
assert_out "Logzeilen"

t "docker compose config schlägt fehl → Diagnose"
reset_state
touch "$HS/compose_config_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "docker compose config meldet Fehler"
assert_out "Diagnose aus Container 150"
assert_out "docker compose ps -a"

t "systemd-Start schlägt fehl → Fehlerkette"
reset_state
touch "$HS/systemctl_fail"
ec=$(run_installer --non-interactive --id 150); assert_nonzero "$ec"
assert_out "FEHLER"
assert_out "systemctl"

t "pull schlägt bei frischer Installation 3× fehl"
reset_state
echo "always" > "$HS/pull_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Versuch 3/3"
assert_calls 3 "docker compose --profile with-webserver pull"

t "pull: einmaliger Fehler → Retry klappt"
reset_state
echo "once" > "$HS/pull_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_out "Versuch 1/3"
assert_calls 2 "docker compose --profile with-webserver pull"

t "Health-Check kaputt → Fehler"
reset_state
touch "$HS/health_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Health-Check antwortet nach 600 s nicht"
assert_out "Diagnose aus Container 150"

t "UI kaputt → Fehler"
reset_state
touch "$HS/ui_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Web-UI antwortet nach 180 s nicht"

t "Tracker-Script kaputt → Fehler"
reset_state
touch "$HS/script_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "/api/script.js antwortet nicht"

t "Signup schlägt fehl → Fehler"
reset_state
touch "$HS/signup_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Admin-Konto konnte nicht angelegt werden"
assert_no_fcontains "$ENV_MOCK" "DISABLE_SIGNUP=true"

t "disableSignup wird nicht true → Fehler"
reset_state
touch "$HS/config_signup_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "disableSignup nicht als true"

t "Login schlägt fehl → Fehler"
reset_state
touch "$HS/login_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Login mit dem Admin-Konto fehlgeschlagen"

t "Erstes Konto ohne Admin-Rolle → Fehler"
reset_state
touch "$HS/session_user"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "nicht die Rolle admin"

t "Login-Cookie mit Secure-Flag → Fehler (LAN-HTTP)"
reset_state
touch "$HS/secure_cookie"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "Secure-Flag"

t "Compose-Download schlägt fehl → kein CT angelegt"
reset_state
touch "$HS/compose_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 1 "$ec"
assert_out "konnte nicht geladen/geprüft"
assert_no_file "$HS/ct_150.create"

t "API-Release kaputt → Fallback v2.10.0"
reset_state
touch "$HS/release_fail"
ec=$(run_installer --non-interactive --id 150); assert_exit 0 "$ec"
assert_fcontains "$ENV_MOCK" "RYBBIT_IMAGE_TAG=v2.10.0"

echo
echo "════════════════════════════════════════════════════════════"
if [[ "${FAILED:-0}" -gt 0 ]]; then
  echo "ERGEBNIS: FEHLGESCHLAGEN ($FAILED Fehler, $PASSED grün)"
  exit 1
fi
echo "ERGEBNIS: ALLE CASES GRÜN ($PASSED Assertions)"
exit 0
