#!/usr/bin/env bash
# Local test stack for Reeframe: backends, a Coordinator and the desktop app,
# built from source checkouts and run as your own user. Nothing is installed
# and nothing needs root.
#
#   stack.sh up a              one backend + the desktop app
#   stack.sh up b              one backend + a Coordinator + the desktop app
#   stack.sh up c [2|3]        2 (or 3) backends + a Coordinator + the desktop app
#   stack.sh status            what runs, URLs, ports, PIDs and logs
#   stack.sh down              stop everything this script started
#   stack.sh stop-backend N    stop backend N (to test a site going offline)
#   stack.sh start-backend N   start it again
#   stack.sh add-user NAME ROLE   add a test user (admin, auditor, operator, viewer)
#   stack.sh reset             delete the stack's data dir, after asking
#
# Options for up: --no-build (use what is built), --no-app (no desktop app).
# See local-stack/README.md for the settings and the test checklists.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PARENT=$(cd "$HERE/../.." && pwd)

BACKEND_SRC=${REEFRAME_BACKEND_DIR:-$PARENT/ReeframeBackend-reeflow}
COORDINATOR_SRC=${REEFRAME_COORDINATOR_DIR:-$PARENT/ReeframeCoordinator}
FRONTEND_SRC=${REEFRAME_FRONTEND_DIR:-$PARENT/ReeframeDesign/frontend-redesign}
FRONTEND_BUILD=${REEFRAME_FRONTEND_BUILD:-$FRONTEND_SRC/build-redesign}
DATA=${REEFRAME_STACK_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/reeframe-stack}
MIN_FREE_GB=${REEFRAME_STACK_MIN_FREE_GB:-30}

BACKEND_API_PORT=8090   # backend N: API 8089+N, RTSP 8589+N, WebRTC UDP 8689+N
BACKEND_RTSP_PORT=8590
BACKEND_WEBRTC_PORT=8690
COORD_PORT=8443         # Coordinator API, plain HTTP
COORD_TLS_PORT=8444     # TLS proxy in front of it, for the backends
COORD_QUIC_PORT=8445    # kept unused, so backends use the WebSocket channel
COORD_API="http://127.0.0.1:$COORD_PORT"
# The backend serves HTTPS on its API port with a self-signed certificate and
# writes a one-time setup token on its first start. Older backends serve
# plain HTTP and need no token; start_backend finds out which one runs.
BACKEND_SETUP_TOKEN_FILE=${REEFRAME_STACK_SETUP_TOKEN_FILE:-setup-token}
COORD_TLS_URL="https://localhost:$COORD_TLS_PORT"

RUN="$DATA/run"
LOGS="$DATA/logs"
PASSWORDS="$DATA/passwords"
TLS="$DATA/tls"

NO_BUILD=0
NO_APP=0

say() { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

need() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null || die "$tool is required"
  done
}

# -- Process bookkeeping ----------------------------------------------------
# Every process runs in its own session and process group (setsid). The pid
# file holds the pid and its start time, so a reused pid is never mistaken
# for ours, and down signals only that process group.

start_time() {
  local stat
  stat=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
  stat=${stat##*) }
  # shellcheck disable=SC2086
  set -- $stat
  echo "${20}"
}

is_running() {
  local file="$RUN/$1.pid" pid started now
  [[ -f $file ]] || return 1
  read -r pid started <"$file" || return 1
  now=$(start_time "$pid") || return 1
  [[ $now == "$started" ]]
}

pid_of() {
  local pid _
  read -r pid _ <"$RUN/$1.pid"
  echo "$pid"
}

# start_process NAME DIR CMD... (VAR=value words before CMD go to env)
start_process() {
  local name=$1 dir=$2 pid
  shift 2
  mkdir -p "$RUN" "$LOGS"
  printf '\n--- %s started %s\n' "$name" "$(date -Is)" >>"$LOGS/$name.log"
  (cd "$dir" && exec setsid env NO_COLOR=1 "$@") >>"$LOGS/$name.log" 2>&1 </dev/null &
  pid=$!
  echo "$pid $(start_time "$pid")" >"$RUN/$name.pid"
}

stop_process() {
  local name=$1 pid pgid
  if ! is_running "$name"; then
    rm -f "$RUN/$name.pid"
    return 0
  fi
  pid=$(pid_of "$name")
  pgid=$(ps -o pgid= -p "$pid" | tr -d ' ')
  local target=$pid
  [[ $pgid == "$pid" ]] && target=-$pid
  kill -TERM -- "$target" 2>/dev/null || true
  for _ in $(seq 100); do
    is_running "$name" || break
    sleep 0.1
  done
  if is_running "$name"; then
    warn "$name did not stop in 10 s, killing it"
    kill -KILL -- "$target" 2>/dev/null || true
  fi
  rm -f "$RUN/$name.pid"
  say "stopped $name (pid $pid)"
}

port_busy() {
  (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null
}

check_port_free() {
  local port=$1 what=$2
  port_busy "$port" && die "port $port is in use by another program, so $what cannot start"
  return 0
}

wait_http() {
  local url=$1 seconds=$2
  for _ in $(seq $((seconds * 5))); do
    curl -fsS -o /dev/null -m 2 "$url" 2>/dev/null && return 0
    sleep 0.2
  done
  return 1
}

# -- Secrets ------------------------------------------------------------------

random_password() {
  openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | head -c 20
}

ensure_data_dir() {
  mkdir -p "$DATA" "$RUN" "$LOGS"
  chmod 700 "$DATA"
  if [[ ! -f $PASSWORDS ]]; then
    (umask 077 && printf '# Reeframe local stack sign-ins: name, URL, user, password.\n' >"$PASSWORDS")
  fi
  chmod 600 "$PASSWORDS"
}

# get_password NAME USER
get_password() {
  awk -v n="$1" -v u="$2" '$1 == n && $3 == u { p = $4 } END { if (p != "") print p }' "$PASSWORDS"
}

# save_password NAME URL USER PASSWORD
save_password() {
  local tmp
  tmp=$(mktemp "$DATA/.passwords.XXXXXX")
  awk -v n="$1" -v u="$3" '!($1 == n && $3 == u)' "$PASSWORDS" >"$tmp"
  printf '%s %s %s %s\n' "$1" "$2" "$3" "$4" >>"$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$PASSWORDS"
}

# Two base64 keys per backend, created once and never printed.
ensure_backend_env() {
  local dir=$1
  [[ -f $dir/env ]] && return 0
  (
    umask 077
    printf 'VMS_ENCRYPTION_KEY=%s\nVMS_AUTH__JWT_SECRET=%s\n' \
      "$(openssl rand -base64 32)" "$(openssl rand -base64 32)" >"$dir/env"
  )
}

# A test CA and a certificate for localhost, for the TLS proxy.
ensure_tls() {
  [[ -f $TLS/server.pem && -f $TLS/ca.pem ]] && return 0
  mkdir -p "$TLS"
  chmod 700 "$TLS"
  (
    umask 077
    cd "$TLS"
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
      -subj "/CN=Reeframe local stack CA" -keyout ca.key -out ca.pem 2>/dev/null
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
      -subj "/CN=localhost" -keyout server.key -out server.csr 2>/dev/null
    printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\n' >server.ext
    openssl x509 -req -in server.csr -CA ca.pem -CAkey ca.key -CAcreateserial \
      -days 3650 -extfile server.ext -out server.pem 2>/dev/null
  ) || die "cannot create the test certificates in $TLS"
}

# -- Building -----------------------------------------------------------------

backend_bin() { echo "${CARGO_TARGET_DIR:-$BACKEND_SRC/target}/release/vms-daemon"; }
coordinator_bin() { echo "${CARGO_TARGET_DIR:-$COORDINATOR_SRC/target}/release/coordinator-daemon"; }
app_bin() { echo "$FRONTEND_BUILD/reeframe-fe"; }

check_disk() {
  local dir free_kb
  for dir in "$@"; do
    [[ -d $dir ]] || continue
    free_kb=$(df -Pk "$dir" | awk 'NR == 2 { print $4 }')
    if ((free_kb < MIN_FREE_GB * 1024 * 1024)); then
      die "only $((free_kb / 1024 / 1024)) GB free on the disk of $dir, need $MIN_FREE_GB GB"
    fi
  done
}

# build NAME DIR CMD...: runs a build in DIR, output to its own log.
build() {
  local name=$1 dir=$2 log="$LOGS/build-$1.log"
  shift 2
  say "building $name (log: $log)"
  if ! (cd "$dir" && "$@") >"$log" 2>&1; then
    tail -n 30 "$log" >&2
    die "building $name failed, see $log"
  fi
}

build_backend() {
  [[ -f $BACKEND_SRC/Cargo.toml ]] || die "no backend checkout at $BACKEND_SRC (set REEFRAME_BACKEND_DIR)"
  if ((NO_BUILD)); then
    [[ -x $(backend_bin) ]] || die "$(backend_bin) is not built; run without --no-build"
    return 0
  fi
  need cargo
  if [[ -x $BACKEND_SRC/dist/sdk/fetch-sdk.sh ]] && ! compgen -G "$BACKEND_SRC/.reeflow-sdk/reeflow-sdk-*.tar.xz" >/dev/null; then
    build reeflow-sdk "$BACKEND_SRC" dist/sdk/fetch-sdk.sh
  fi
  build backend "$BACKEND_SRC" cargo build --release -p vms-daemon
}

build_coordinator() {
  [[ -f $COORDINATOR_SRC/Cargo.toml ]] || die "no Coordinator checkout at $COORDINATOR_SRC (set REEFRAME_COORDINATOR_DIR)"
  if ((NO_BUILD)); then
    [[ -x $(coordinator_bin) ]] || die "$(coordinator_bin) is not built; run without --no-build"
    return 0
  fi
  need cargo
  build coordinator "$COORDINATOR_SRC" cargo build --release -p coordinator-daemon
}

build_app() {
  if ((NO_BUILD)); then
    [[ -x $(app_bin) ]] || die "$(app_bin) is not built; run without --no-build"
    return 0
  fi
  [[ -f $FRONTEND_SRC/CMakeLists.txt ]] || die "no desktop app checkout at $FRONTEND_SRC (set REEFRAME_FRONTEND_DIR)"
  need cmake
  if [[ ! -f $FRONTEND_BUILD/CMakeCache.txt ]]; then
    local args=(-S "$FRONTEND_SRC" -B "$FRONTEND_BUILD" -DCMAKE_BUILD_TYPE=RelWithDebInfo)
    command -v ninja >/dev/null && args+=(-G Ninja)
    [[ -n ${QT_PREFIX:-} ]] && args+=("-DCMAKE_PREFIX_PATH=$QT_PREFIX")
    build app-configure "$FRONTEND_SRC" cmake "${args[@]}"
  fi
  build app "$FRONTEND_SRC" cmake --build "$FRONTEND_BUILD" --target reeframe-fe
}

# -- Backends -----------------------------------------------------------------

backend_dir() { echo "$DATA/backend-$1"; }
backend_port() { echo $((BACKEND_API_PORT + $1 - 1)); }
backend_scheme() { cat "$RUN/backend-$1.scheme" 2>/dev/null || echo https; }
backend_url() { echo "$(backend_scheme "$1")://127.0.0.1:$(backend_port "$1")"; }
backend_fingerprint() { cat "$RUN/backend-$1.fingerprint" 2>/dev/null; }

# bcurl N ARGS...: curl to backend N. Over HTTPS the self-signed certificate
# is not checked against a CA (-k), but its public key must match the one
# recorded when the backend started.
bcurl() {
  local n=$1 pin
  shift
  pin=$(cat "$RUN/backend-$n.pin" 2>/dev/null) || pin=""
  if [[ -n $pin && $(backend_scheme "$n") == https ]]; then
    curl -k --pinnedpubkey "sha256//$pin" "$@"
  else
    curl "$@"
  fi
}

# Waits until backend N answers on https or http, and records which, the
# certificate fingerprint and the public key pin.
wait_backend() {
  local n=$1 seconds=$2 port scheme pem
  port=$(backend_port "$n")
  rm -f "$RUN/backend-$n.scheme" "$RUN/backend-$n.pin" "$RUN/backend-$n.fingerprint"
  for _ in $(seq $((seconds * 5))); do
    for scheme in https http; do
      if curl -fsS -k -o /dev/null -m 2 "$scheme://127.0.0.1:$port/health" 2>/dev/null; then
        echo "$scheme" >"$RUN/backend-$n.scheme"
        [[ $scheme == http ]] && return 0
        pem=$(openssl s_client -connect "127.0.0.1:$port" -servername localhost </dev/null 2>/dev/null |
          openssl x509 2>/dev/null) || return 1
        openssl x509 -noout -fingerprint -sha256 <<<"$pem" | sed 's/^[^=]*=//' >"$RUN/backend-$n.fingerprint"
        openssl x509 -noout -pubkey <<<"$pem" | openssl pkey -pubin -outform der 2>/dev/null |
          openssl dgst -sha256 -binary | base64 >"$RUN/backend-$n.pin"
        return 0
      fi
    done
    sleep 0.2
  done
  return 1
}

# The one-time setup token of backend N: from the file it writes, else from
# its log. Empty when there is none (an older backend, or an admin exists).
backend_setup_token() {
  local dir f
  dir=$(backend_dir "$1")
  for f in "$dir/$BACKEND_SETUP_TOKEN_FILE" "$dir/data/$BACKEND_SETUP_TOKEN_FILE"; do
    if [[ -r $f ]]; then
      tr -d '[:space:]' <"$f"
      return 0
    fi
  done
  sed -n 's/.*[Ss]etup token[^A-Za-z0-9]*\([A-Za-z0-9._~+/=-]\{8,\}\).*/\1/p' "$LOGS/backend-$1.log" 2>/dev/null | tail -n 1
}

# write_backend_config N MODE: MODE is local (standalone) or coordinator.
write_backend_config() {
  local n=$1 mode=$2 dir
  dir=$(backend_dir "$n")
  mkdir -p "$dir/recordings"
  ensure_backend_env "$dir"
  {
    printf '# Written by local-stack/stack.sh on every start. Keys are in ./env.\n'
    printf 'log_level = "info"\n\n'
    printf '[database]\nurl = "sqlite://%s/reeframe.db?mode=rwc"\n\n' "$dir"
    printf '[media]\nrecording_dir = "%s/recordings"\nopenh264_path = "%s/openh264/libopenh264.so"\n\n' "$dir" "$DATA"
    printf '[api]\nbind = "127.0.0.1:%s"\n\n' "$(backend_port "$n")"
    printf '[rtsp]\nbind = "127.0.0.1:%s"\npublic_host = "127.0.0.1"\n\n' $((BACKEND_RTSP_PORT + n - 1))
    printf '[webrtc]\nudp_bind = "127.0.0.1:%s"\nannounce_ip = "127.0.0.1"\n\n' $((BACKEND_WEBRTC_PORT + n - 1))
    if [[ $mode == coordinator ]]; then
      printf '[auth]\nmode = "oidc"\njwks_url = "%s/.well-known/jwks.json"\n\n' "$COORD_TLS_URL"
      printf '[identity]\npath = "%s/site_identity.json"\n\n' "$dir"
      printf '[coordinator]\nca_file = "%s/ca.pem"\ncontrol_addr = "localhost:%s"\n' "$TLS" "$COORD_QUIC_PORT"
    else
      # A standalone backend ignores an identity from an earlier Coordinator
      # setup. If it was enrolled before, its database may still hold
      # auth.mode = "oidc", which needs jwks_url and a site ID to start;
      # sync_backend_settings then switches it back to local.
      printf '[auth]\nmode = "local"\n'
      if [[ -f $dir/site_id ]]; then printf 'jwks_url = "%s/.well-known/jwks.json"\n' "$COORD_TLS_URL"; fi
      printf '\n[identity]\npath = "%s/standalone-no-identity.json"\n\n' "$dir"
      printf '[coordinator]\nca_file = "%s/ca.pem"\n' "$TLS"
      if [[ -f $dir/site_id ]]; then printf 'be_id = "%s"\n' "$(<"$dir/site_id")"; fi
    fi
  } >"$dir/reeframe.toml"
  echo "$mode" >"$RUN/backend-$n.mode"
}

backend_env_args() {
  local dir=$1 line args=()
  while IFS= read -r line; do
    [[ $line == VMS_* ]] && args+=("$line")
  done <"$dir/env"
  printf '%s\n' "${args[@]}"
}

start_backend() {
  local n=$1 dir name="backend-$1"
  dir=$(backend_dir "$n")
  [[ -f $dir/reeframe.toml ]] || die "backend $n has not been set up; run stack.sh up first"
  if is_running "$name"; then
    say "$name already runs"
    return 0
  fi
  check_port_free "$(backend_port "$n")" "$name"
  local env_args
  mapfile -t env_args < <(backend_env_args "$dir")
  start_process "$name" "$dir" "${env_args[@]}" "$(backend_bin)"
  wait_backend "$n" 60 || die "$name did not answer on port $(backend_port "$n") (https or http), see $LOGS/$name.log"
  say "$name runs on $(backend_url "$n") (pid $(pid_of "$name"))"
  [[ -n $(backend_fingerprint "$n") ]] && say "$name certificate fingerprint: $(backend_fingerprint "$n")"
  return 0
}

# Creates the backend's first admin through /auth/setup with its one-time
# setup token, once.
ensure_backend_admin() {
  local n=$1 url name="backend-$1" pw code out token
  url=$(backend_url "$n")
  pw=$(get_password "$name" admin)
  if [[ -n $pw ]] && backend_login_ok "$n" admin "$pw"; then
    return 0
  fi
  pw=$(random_password)
  token=$(backend_setup_token "$n")
  out=$(mktemp)
  code=$(jq -n --arg p "$pw" --arg t "$token" \
    '{username: "admin", password: $p} + (if $t == "" then {} else {setup_token: $t} end)' |
    bcurl "$n" -sS -o "$out" -w '%{http_code}' -X POST "$url/auth/setup" \
      -H 'content-type: application/json' --data-binary @-)
  case $code in
    200 | 201)
      save_password "$name" "$url" admin "$pw"
      say "$name: created admin user 'admin'${token:+ with the setup token}"
      ;;
    409) warn "$name already has users, but its admin password is not in $PASSWORDS; run stack.sh reset to start over" ;;
    *)
      [[ -z $token ]] && warn "$name: no setup token in $(backend_dir "$n")/$BACKEND_SETUP_TOKEN_FILE or $LOGS/$name.log"
      die "$name: POST /auth/setup answered $code: $(head -c 300 "$out")"
      ;;
  esac
  rm -f "$out"
}

backend_token() {
  jq -n --arg u "$2" --arg p "$3" '{username: $u, password: $p}' |
    bcurl "$1" -fsS -X POST "$(backend_url "$1")/auth/login" -H 'content-type: application/json' --data-binary @- 2>/dev/null |
    jq -r '.access_token // empty'
}

# The backend copies some settings into its database on the first start, and
# from then on the stored value wins over reeframe.toml. auth.mode changes
# between setups, so set the stored values through the API and restart when
# they differ.
sync_backend_settings() {
  local n=$1 url token current want patch mode
  url=$(backend_url "$n")
  mode=$(<"$RUN/backend-$n.mode")
  token=$(backend_token "$n" admin "$(get_password "backend-$n" admin)")
  [[ -n $token ]] || {
    warn "backend-$n: cannot sign in as admin, so its stored settings are not checked"
    return 0
  }
  want=$(jq -n --arg mode "$([[ $mode == coordinator ]] && echo oidc || echo local)" \
    --arg api "127.0.0.1:$(backend_port "$n")" --arg rtsp "127.0.0.1:$((BACKEND_RTSP_PORT + n - 1))" \
    --arg rec "$(backend_dir "$n")/recordings" \
    '{"auth.mode": $mode, "api.bind": $api, "rtsp.bind": $rtsp, "media.recording_dir": $rec}')
  current=$(bcurl "$n" -fsS "$url/system/settings" -H "authorization: Bearer $token" |
    jq -c 'map({(.key): .value}) | add') || die "backend-$n: GET /system/settings failed"
  patch=$(jq -cn --argjson want "$want" --argjson cur "$current" \
    '$want | with_entries(select(.value != $cur[.key]))')
  [[ $patch == "{}" ]] && return 0
  say "backend-$n: updating stored settings $(jq -r 'keys | join(", ")' <<<"$patch") and restarting"
  bcurl "$n" -fsS -o /dev/null -X PATCH "$url/system/settings" -H "authorization: Bearer $token" \
    -H 'content-type: application/json' -d "$patch" || die "backend-$n: PATCH /system/settings failed"
  stop_process "backend-$n" >/dev/null
  start_backend "$n"
}

backend_login_ok() {
  jq -n --arg u "$2" --arg p "$3" '{username: $u, password: $p}' |
    bcurl "$1" -fsS -o /dev/null -X POST "$(backend_url "$1")/auth/login" -H 'content-type: application/json' --data-binary @- 2>/dev/null
}

# -- Coordinator --------------------------------------------------------------

COORD_TOKEN=""

start_coordinator() {
  mkdir -p "$DATA/coordinator"
  ensure_tls
  if ! is_running coordinator; then
    check_port_free "$COORD_PORT" coordinator
    start_process coordinator "$DATA/coordinator" RUST_LOG=info \
      COORDINATOR_API_BIND="127.0.0.1:$COORD_PORT" \
      COORDINATOR_PUBLIC_HOSTS=localhost \
      "$(coordinator_bin)"
    wait_http "$COORD_API/status" 30 || die "the Coordinator did not start, see $LOGS/coordinator.log"
    say "coordinator runs on $COORD_API (pid $(pid_of coordinator))"
  fi
  if ! is_running coordinator-tls; then
    check_port_free "$COORD_TLS_PORT" "the Coordinator's TLS proxy"
    need python3
    start_process coordinator-tls "$DATA" python3 -u "$HERE/tls_proxy.py" \
      --listen "127.0.0.1:$COORD_TLS_PORT" --upstream "127.0.0.1:$COORD_PORT" \
      --cert "$TLS/server.pem" --key "$TLS/server.key"
    for _ in $(seq 50); do
      curl -fsS -o /dev/null --cacert "$TLS/ca.pem" "$COORD_TLS_URL/status" 2>/dev/null && break
      sleep 0.1
    done
    curl -fsS -o /dev/null --cacert "$TLS/ca.pem" "$COORD_TLS_URL/status" ||
      die "the TLS proxy does not reach the Coordinator, see $LOGS/coordinator-tls.log"
    say "coordinator TLS proxy runs on $COORD_TLS_URL (pid $(pid_of coordinator-tls))"
  fi
}

coord_login() {
  jq -n --arg u "$1" --arg p "$2" '{username: $u, password: $p}' |
    curl -fsS -X POST "$COORD_API/login" -H 'content-type: application/json' --data-binary @- 2>/dev/null |
    jq -r '.access_token // empty'
}

# coord METHOD PATH [BODY]: an admin request; prints the body, fails on non-2xx.
coord() {
  local args=(-fsS -X "$1" "$COORD_API$2" -H "authorization: Bearer $COORD_TOKEN")
  [[ -n ${3:-} ]] && args+=(-H 'content-type: application/json' -d "$3")
  curl "${args[@]}"
}

# Creates the Coordinator's first admin with the setup token from its log,
# and gives it the Admin role on every site.
ensure_coordinator_admin() {
  local pw token
  pw=$(get_password coordinator admin)
  if [[ -n $pw ]]; then
    COORD_TOKEN=$(coord_login admin "$pw")
  fi
  if [[ -z $COORD_TOKEN ]]; then
    token=$(sed -n 's/^First-run setup token (save this, shown once): //p' "$LOGS/coordinator.log" | tail -n 1)
    [[ -n $token ]] || die "the Coordinator has users, but its admin password is not in $PASSWORDS; run stack.sh reset to start over"
    pw=$(random_password)
    jq -n --arg p "$pw" '{username: "admin", password: $p}' |
      curl -fsS -o /dev/null -X POST "$COORD_API/setup" -H 'content-type: application/json' \
        -H "x-setup-token: $token" --data-binary @- || die "POST /setup on the Coordinator failed"
    save_password coordinator "$COORD_API" admin "$pw"
    COORD_TOKEN=$(coord_login admin "$pw")
    [[ -n $COORD_TOKEN ]] || die "cannot log in to the Coordinator as admin"
    say "coordinator: created admin user 'admin'"
  fi
  local admin_id admin_role
  admin_id=$(coord GET /users | jq -r '.[] | select(.username == "admin") | .id')
  admin_role=$(coord GET /roles | jq -r '.[] | select(.name == "Admin") | .id')
  if ! coord GET /grants | jq -e --arg u "$admin_id" '.[] | select(.user_id == $u and .be_id == null)' >/dev/null; then
    coord POST /grants "$(jq -n --arg u "$admin_id" --arg r "$admin_role" '{user_id: $u, role_id: $r}')" >/dev/null ||
      die "cannot grant the Coordinator admin access to every site"
  fi
}

# Registers backend N as a site and enrolls it. Returns 1 when the
# Coordinator refuses the site (Community allows two).
ensure_site() {
  local n=$1 dir name="backend-$1" be_id="" out code
  dir=$(backend_dir "$n")
  if [[ -f $dir/site_id && -f $dir/site_identity.json ]]; then
    be_id=$(<"$dir/site_id")
    if coord GET /sites | jq -e --arg id "$be_id" '.[] | select(.be_id == $id)' >/dev/null; then
      return 0
    fi
    warn "$name was enrolled with a Coordinator that no longer knows it; enrolling again"
  fi
  out=$(mktemp)
  code=$(curl -sS -o "$out" -w '%{http_code}' -X POST "$COORD_API/sites" \
    -H "authorization: Bearer $COORD_TOKEN" -H 'content-type: application/json' \
    -d "$(jq -n --arg name "Site $n" --arg url "$(backend_url "$n")" '{name: $name, be_url: $url}')")
  if [[ $code == 403 ]]; then
    say "coordinator refused site $n: $(jq -r '"\(.message) (\(.code))"' "$out" 2>/dev/null || cat "$out")"
    cp "$out" "$RUN/backend-$n.refused"
    rm -f "$out"
    return 1
  fi
  [[ $code == 201 || $code == 200 ]] || die "POST /sites for site $n answered $code: $(head -c 300 "$out")"
  be_id=$(jq -r .be_id "$out")
  rm -f "$out"
  local enroll_code
  enroll_code=$(coord POST /enrollment-codes "$(jq -n --arg id "$be_id" '{be_id: $id}')" | jq -r .code)
  [[ -n $enroll_code && $enroll_code != null ]] || die "cannot create an enrollment code for site $n"
  write_backend_config "$n" coordinator
  local env_args
  mapfile -t env_args < <(backend_env_args "$dir")
  if ! (cd "$dir" && env "${env_args[@]}" "$(backend_bin)" enroll --force \
    --coordinator "$COORD_TLS_URL" --code "$enroll_code") >>"$LOGS/$name.log" 2>&1; then
    die "vms-daemon enroll failed for $name, see $LOGS/$name.log"
  fi
  echo "$be_id" >"$dir/site_id"
  rm -f "$RUN/backend-$n.refused"
  say "$name enrolled as site $n ($be_id)"
}

wait_site_online() {
  local n=$1 be_id
  be_id=$(<"$(backend_dir "$n")/site_id")
  for _ in $(seq 60); do
    coord GET /me/sites | jq -e --arg id "$be_id" '.[] | select(.be_id == $id and .online == true)' >/dev/null && {
      say "site $n is online on the Coordinator"
      return 0
    }
    sleep 0.5
  done
  die "site $n did not come online on the Coordinator in 30 s, see $LOGS/backend-$n.log"
}

# -- Desktop app --------------------------------------------------------------

start_app() {
  if is_running app; then
    say "desktop app already runs"
    return 0
  fi
  local home="$DATA/desktop"
  mkdir -p "$home/config" "$home/data" "$home/cache" "$home/state"
  start_process app "$home" XDG_CONFIG_HOME="$home/config" XDG_DATA_HOME="$home/data" \
    XDG_CACHE_HOME="$home/cache" XDG_STATE_HOME="$home/state" "$(app_bin)"
  sleep 2
  is_running app || die "the desktop app exited right away, see $LOGS/app.log"
  say "desktop app runs (pid $(pid_of app)), settings in $home"
}

# -- Commands -----------------------------------------------------------------

backend_count() {
  case $1 in
    a | b) echo 1 ;;
    c) echo "${2:-2}" ;;
  esac
}

cmd_up() {
  local setup=${1:-} count=""
  shift || true
  case $setup in
    a | b) ;;
    c)
      if [[ ${1:-} == 2 || ${1:-} == 3 ]]; then
        count=$1
        shift
      fi
      ;;
    *) die "usage: stack.sh up a|b|c [2|3] [--no-build] [--no-app]" ;;
  esac
  local arg
  for arg in "$@"; do
    case $arg in
      --no-build) NO_BUILD=1 ;;
      --no-app) NO_APP=1 ;;
      *) die "unknown option $arg" ;;
    esac
  done
  count=$(backend_count "$setup" "$count")
  need curl jq openssl awk setsid

  ensure_data_dir
  if [[ -f $RUN/setup ]] && any_running; then
    step "Stopping the previous setup ($(<"$RUN/setup"))"
    cmd_down
  fi

  step "Checking disk space"
  check_disk "$DATA" "$BACKEND_SRC" "$COORDINATOR_SRC" "$FRONTEND_SRC"
  say "at least $MIN_FREE_GB GB free"

  step "Building"
  build_backend
  if [[ $setup != a ]]; then build_coordinator; fi
  if ((!NO_APP)); then build_app; fi

  echo "$setup $count" >"$RUN/setup"
  ensure_tls
  local n
  if [[ $setup == a ]]; then
    step "Starting backend 1"
    write_backend_config 1 local
    start_backend 1
    ensure_backend_admin 1
    sync_backend_settings 1
  else
    step "Starting the Coordinator"
    start_coordinator
    ensure_coordinator_admin
    step "Registering and enrolling the backends"
    for n in $(seq "$count"); do
      if ensure_site "$n"; then
        write_backend_config "$n" coordinator
      else
        write_backend_config "$n" local
      fi
    done
    step "Starting the backends"
    for n in $(seq "$count"); do
      start_backend "$n"
      ensure_backend_admin "$n"
      sync_backend_settings "$n"
    done
    for n in $(seq "$count"); do
      [[ $(<"$RUN/backend-$n.mode") == coordinator ]] && wait_site_online "$n"
    done
  fi

  if ((!NO_APP)); then
    step "Starting the desktop app"
    start_app
  fi
  step "Ready"
  print_signin "$setup" "$count"
}

print_signin() {
  local setup=$1 count=$2 n
  say "In the desktop app:"
  if [[ $setup == a ]]; then
    say "  Add a site:      $(backend_url 1)"
    [[ -n $(backend_fingerprint 1) ]] && say "  Fingerprint:     $(backend_fingerprint 1)"
    say "  User:            admin"
    say "  Password:        in $PASSWORDS (line 'backend-1')"
  else
    say "  Add a Coordinator: $COORD_API"
    say "  User:              admin"
    say "  Password:          in $PASSWORDS (line 'coordinator')"
    for n in $(seq "$count"); do
      if [[ -f $RUN/backend-$n.refused ]]; then
        say "  Site $n was refused by the Coordinator; add it directly: $(backend_url "$n") (user admin, password: line backend-$n)"
      fi
    done
    for n in $(seq "$count"); do
      [[ -n $(backend_fingerprint "$n") ]] && say "  Site $n fingerprint: $(backend_fingerprint "$n")"
    done
  fi
  if [[ -n $(backend_fingerprint 1) ]]; then
    say "Compare the fingerprints with the ones the app shows when it first connects."
  fi
  say "Status: $HERE/stack.sh status    Stop: $HERE/stack.sh down"
}

any_running() {
  local f
  for f in "$RUN"/*.pid; do
    [[ -e $f ]] || continue
    is_running "$(basename "$f" .pid)" && return 0
  done
  return 1
}

cmd_down() {
  [[ -d $RUN ]] || {
    say "nothing to stop"
    return 0
  }
  local name f
  # The app first, the Coordinator last, so the backends log a clean stop.
  for name in app backend-3 backend-2 backend-1 coordinator-tls coordinator; do
    [[ -e $RUN/$name.pid ]] && stop_process "$name"
  done
  for f in "$RUN"/*.pid; do
    [[ -e $f ]] && stop_process "$(basename "$f" .pid)"
  done
  return 0
}

describe_setup() {
  case $1 in
    a) echo "one backend + the desktop app" ;;
    b) echo "one backend + Coordinator + the desktop app" ;;
    c) echo "$2 backends + Coordinator + the desktop app" ;;
  esac
}

cmd_status() {
  [[ -f $RUN/setup ]] || {
    say "The stack has not been started (data dir $DATA)."
    return 0
  }
  local setup count
  read -r setup count <"$RUN/setup"
  say "Setup:     $setup ($(describe_setup "$setup" "$count"))"
  say "Data dir:  $DATA"
  say "Passwords: $PASSWORDS"
  say ""
  printf '%-16s %-9s %-8s %-34s %s\n' NAME STATE PID ADDRESS LOG
  local n state pid addr
  row() { # name address
    if is_running "$1"; then
      state=running
      pid=$(pid_of "$1")
    else
      state=stopped
      pid=-
    fi
    printf '%-16s %-9s %-8s %-34s %s\n' "$1" "$state" "$pid" "$2" "$LOGS/$1.log"
  }
  if [[ $setup != a ]]; then
    row coordinator "$COORD_API"
    row coordinator-tls "$COORD_TLS_URL"
  fi
  for n in $(seq "$count"); do
    addr="$(backend_url "$n") rtsp :$((BACKEND_RTSP_PORT + n - 1))"
    row "backend-$n" "$addr"
  done
  [[ -e $RUN/app.pid ]] && row app "XDG dirs in $DATA/desktop"
  say ""
  for n in $(seq "$count"); do
    local health mode
    mode=$(cat "$RUN/backend-$n.mode" 2>/dev/null || echo "?")
    health=$(bcurl "$n" -fsS -m 3 "$(backend_url "$n")/health" 2>/dev/null | jq -r '.status // "ok"' 2>/dev/null || echo "no answer")
    say "backend-$n: health $health, auth $([[ $mode == coordinator ]] && echo "through the Coordinator" || echo "local only")"
    [[ -n $(backend_fingerprint "$n") ]] && say "  certificate fingerprint: $(backend_fingerprint "$n")"
    [[ -f $RUN/backend-$n.refused ]] &&
      say "  refused by the Coordinator: $(jq -r .message "$RUN/backend-$n.refused" 2>/dev/null)"
  done
  if [[ $setup != a ]] && is_running coordinator; then
    local pw
    pw=$(get_password coordinator admin)
    COORD_TOKEN=$(coord_login admin "$pw")
    if [[ -n $COORD_TOKEN ]]; then
      say ""
      say "Sites on the Coordinator:"
      coord GET /me/sites | jq -r '.[] | "  \(.name)  \(.be_url)  \(if .online then "online" else "offline" end)\(if .pro_required then "  (pro_required)" else "" end)"'
    fi
  fi
}

cmd_stop_backend() {
  local n=${1:-}
  [[ $n =~ ^[1-3]$ ]] || die "usage: stack.sh stop-backend N"
  if is_running "backend-$n"; then
    stop_process "backend-$n"
  else
    say "backend-$n is not running"
  fi
}

cmd_start_backend() {
  local n=${1:-}
  [[ $n =~ ^[1-3]$ ]] || die "usage: stack.sh start-backend N"
  [[ -f $RUN/backend-$n.mode ]] || die "backend-$n is not part of the current setup"
  start_backend "$n"
}

cmd_add_user() {
  local user=${1:-} role=${2:-}
  [[ -n $user && $role =~ ^(admin|auditor|operator|viewer)$ ]] ||
    die "usage: stack.sh add-user NAME admin|auditor|operator|viewer"
  [[ -f $RUN/setup ]] || die "the stack has not been started"
  local setup pw
  read -r setup _ <"$RUN/setup"
  pw=$(random_password)
  if [[ $setup == a ]]; then
    local url token
    url=$(backend_url 1)
    token=$(backend_token 1 admin "$(get_password backend-1 admin)")
    [[ -n $token ]] || die "cannot sign in to backend-1 as admin; is the stack up?"
    jq -n --arg u "$user" --arg p "$pw" --arg r "$role" '{username: $u, password: $p, role: $r}' |
      bcurl 1 -fsS -o /dev/null -X POST "$url/users" -H "authorization: Bearer $token" \
        -H 'content-type: application/json' --data-binary @- || die "creating $user on backend-1 failed"
    save_password backend-1 "$url" "$user" "$pw"
    say "created $user ($role) on backend-1; password in $PASSWORDS"
  else
    COORD_TOKEN=$(coord_login admin "$(get_password coordinator admin)")
    [[ -n $COORD_TOKEN ]] || die "cannot log in to the Coordinator; is the stack up?"
    local id role_id cap
    cap="${role^}"
    id=$(coord POST /users "$(jq -n --arg u "$user" --arg p "$pw" '{username: $u, password: $p}')" | jq -r .id) ||
      die "creating $user on the Coordinator failed"
    role_id=$(coord GET /roles | jq -r --arg r "$cap" '.[] | select(.name == $r) | .id')
    coord POST /grants "$(jq -n --arg u "$id" --arg r "$role_id" '{user_id: $u, role_id: $r}')" >/dev/null ||
      die "granting $cap to $user failed"
    save_password coordinator "$COORD_API" "$user" "$pw"
    say "created $user on the Coordinator with $cap on every site; password in $PASSWORDS"
  fi
}

cmd_reset() {
  [[ -d $DATA ]] || {
    say "nothing to reset: $DATA does not exist"
    return 0
  }
  any_running && die "the stack is running; run stack.sh down first"
  [[ -f $DATA/passwords || -d $DATA/run ]] || die "$DATA does not look like a stack data dir, not deleting it"
  say "This deletes $DATA: databases, recordings, keys, passwords and the app settings of the stack."
  local answer=""
  read -r -p "Type 'delete' to continue: " answer </dev/tty || true
  [[ $answer == delete ]] || die "not deleted"
  rm -rf -- "$DATA"
  say "deleted $DATA"
}

main() {
  local cmd=${1:-help}
  shift || true
  case $cmd in
    up) cmd_up "$@" ;;
    down) cmd_down ;;
    status) cmd_status ;;
    stop-backend) cmd_stop_backend "$@" ;;
    start-backend) cmd_start_backend "$@" ;;
    add-user) cmd_add_user "$@" ;;
    reset) cmd_reset ;;
    help | -h | --help) sed -n '2,17p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' ;;
    *) die "unknown command $cmd (try stack.sh help)" ;;
  esac
}

main "$@"
