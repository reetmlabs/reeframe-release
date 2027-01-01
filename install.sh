#!/usr/bin/env bash
#
# Reeframe installer: backend service and desktop app.
#
#   curl -fsSL https://github.com/reetmlabs/reeframe-release/releases/latest/download/install.sh | bash
#
# That is the installer of the latest release. A given release's installer,
# which installs the versions pinned below, is at
# https://github.com/reetmlabs/reeframe-release/releases/download/vX.Y.Z/install.sh
#
# Installs the Reeframe backend (a .deb running as reeframe.service, or a
# Docker container with --docker) and the desktop app (a .deb), all prebuilt
# from GitHub Releases. Run with --help for options; --demo shows the
# installer without changing anything.

# Stop early with a clear message when started by sh/dash instead of bash.
if [ -z "${BASH_VERSION:-}" ]; then
  echo "This installer needs bash. Run it as: curl -fsSL <url> | bash" >&2
  exit 1
fi

set -uo pipefail

# ---------------------------------------------------------------------------
# Pinned versions
# ---------------------------------------------------------------------------
INSTALLER_VERSION="0.2.0"
REEFRAME_VERSION="0.4.2"
BACKEND_VERSION="0.4.3"
FRONTEND_VERSION="0.4.1"

BACKEND_REPO="reetmlabs/reeframe-backend"
FRONTEND_REPO="reetmlabs/reeframe-frontend"
DOCKER_IMAGE="ghcr.io/reetmlabs/reeframe-backend:$BACKEND_VERSION"
DOCKER_CONTAINER="reeframe"
DOCKER_LABEL="io.reeframe.installer"
RELEASE_URL="https://github.com/reetmlabs/reeframe-release/releases"
INSTALL_URL="$RELEASE_URL/latest/download/install.sh"
# Cap the container log (Docker's local driver, at most 5 files of 10 MB), so
# a noisy or debug run can't fill the disk. A re-run recreates a container
# that lacks these options.
DOCKER_LOG_DRIVER="local"
DOCKER_LOG_MAX_SIZE="10m"
DOCKER_LOG_MAX_FILE="5"
DOCKER_LOG_OPTS=(--log-driver "$DOCKER_LOG_DRIVER"
  --log-opt "max-size=$DOCKER_LOG_MAX_SIZE" --log-opt "max-file=$DOCKER_LOG_MAX_FILE")
DOCKER_LOG_CONFIG="$DOCKER_LOG_DRIVER max-size=$DOCKER_LOG_MAX_SIZE max-file=$DOCKER_LOG_MAX_FILE"
DOCKER_DOCS="https://docs.docker.com/engine/install/"
# --docker needs the backend image for BACKEND_VERSION on GHCR. Set this to
# 0 for a backend release without one: --docker then stops early and points
# to the package install.
DOCKER_PUBLISHED=1

BACKEND_PORT=8080
# The backend serves HTTPS on its API port, with a self-signed certificate
# unless one is configured. Backends before that serve plain HTTP, so
# wait_for_backend tries https first and keeps whichever answers.
API_URL="https://localhost:$BACKEND_PORT"
ETC_DIR="/etc/reeframe"
ENV_FILE="$ETC_DIR/env"
FRONTEND_DEFAULTS="$ETC_DIR/frontend-defaults.json"
DATA_DIR="/var/lib/reeframe"
# The backend's data_dir (VMS_DATA_DIR) is /var/lib/reeframe for the package
# (its working directory) and for the Docker image (the mounted volume). With
# no users yet it keeps a one-time setup token there (0600, service user);
# POST /auth/setup needs it, and the backend deletes it after use.
SETUP_TOKEN_FILE="$DATA_DIR/setup-token"
SETUP_TOKEN_WAIT=30
# Prints the certificate fingerprint (SHA-256 of the leaf certificate DER,
# uppercase hex pairs separated by ':').
DAEMON_BIN="vms-daemon"
FINGERPRINT_ARGS=(fingerprint)
INSTALL_LOG="/var/log/reeframe-install.log"
HEALTH_TIMEOUT=120

# ---------------------------------------------------------------------------
# Runtime state
# ---------------------------------------------------------------------------
DEMO=0
PLAIN=0
DEMO_FAIL=0
MODE="install"
USE_DOCKER=0
NO_DESKTOP=0
REMOVED=()
LOG_FILE=""
LOG_DEST=""
LOG_COPY_PENDING=0
SUDO_KEEPALIVE_PID=""
OS_ID="" OS_VERSION="" OS_PRETTY="" OS_TAG="" OS_ARCH=""
BACKEND_PKG="" FRONTEND_PKG=""
BACKEND_OLD="" FRONTEND_OLD=""
ADMIN_SKIP=0
ADMIN_RESULT=""
WORKDIR=""
UI_READY=0
SPINNER_PID=""
BG_PID=""
TTY_SAVED=""
STEP_N=0
STEP_TOTAL=0
STEP_TITLE=""
STEP_START=0
STEP_ACTIVE=0
STEP_MODE=""
STEP_ERROR=""
STEP_LOG_MARK=0
STEP_WARNINGS=()
ALL_WARNINGS=()
RUN_START=0
COLS=80
NOW_US=0
ADMIN_USER=""
ADMIN_PASSWORD=""
CERT_FINGERPRINT=""
SETUP_TOKEN=""

C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW="" C_CYAN=""
CUR_HIDE="" CUR_SHOW="" EL="" CUU1=""
GRADIENT=()
ICON_RUN="" ICON_OK="" ICON_WARN="" ICON_FAIL=""

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

# Current time in microseconds, in NOW_US (no subshell).
now_us() { NOW_US=${EPOCHREALTIME//[!0-9]/}; }

# Format microseconds as "0.8s", "12.4s" or "2m 05s", in REPLY.
fmt_duration() {
  local ds=$(($1 / 100000))
  if ((ds < 600)); then
    REPLY="$((ds / 10)).$((ds % 10))s"
  else
    local s=$((ds / 10))
    printf -v REPLY '%dm %02ds' $((s / 60)) $((s % 60))
  fi
}

# Format a byte count as "512 B", "1.4 KiB", "38.0 MiB", in REPLY.
fmt_bytes() {
  local b=$1 u="B" d=1
  if ((b >= 1073741824)); then u="GiB" d=1073741824
  elif ((b >= 1048576)); then u="MiB" d=1048576
  elif ((b >= 1024)); then u="KiB" d=1024
  fi
  if ((d == 1)); then
    REPLY="$b B"
  else
    local t=$((b * 10 / d))
    REPLY="$((t / 10)).$((t % 10)) $u"
  fi
}

# Repeat a string N times, in REPLY.
repeat() {
  local s
  printf -v s '%*s' "$2" ''
  REPLY=${s// /$1}
}

log() {
  [[ -n $LOG_FILE ]] || return 0
  printf '%(%F %T)T %s\n' -1 "$*" >>"$LOG_FILE"
}

have_tty() { { : </dev/tty; } 2>/dev/null; }

# ---------------------------------------------------------------------------
# Terminal setup
# ---------------------------------------------------------------------------

ensure_utf8() {
  case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
    *[Uu][Tt][Ff]-8* | *[Uu][Tt][Ff]8*) ;;
    *) { export LC_ALL=C.UTF-8; } 2>/dev/null ;;
  esac
}

ui_init() {
  # Fd 3 always points at the real stdout, so steps whose output goes to the
  # log can still draw progress.
  exec 3>&1

  if ((PLAIN == 0)); then
    if [[ ! -t 1 || ${TERM:-dumb} == dumb || -n ${NO_COLOR:-} ]]; then
      PLAIN=1
    fi
  fi

  if ((PLAIN)); then
    ICON_RUN="[....]" ICON_OK="[ ok ]" ICON_WARN="[warn]" ICON_FAIL="[FAIL]"
    UI_READY=1
    return
  fi

  ensure_utf8
  ICON_RUN="⏳" ICON_OK="✅" ICON_WARN="⚠️" ICON_FAIL="❌"

  if tput sgr0 >/dev/null 2>&1; then
    C_RESET=$(tput sgr0)
    C_BOLD=$(tput bold)
    C_DIM=$(tput dim 2>/dev/null || true)
    C_RED=$(tput setaf 1)
    C_GREEN=$(tput setaf 2)
    C_YELLOW=$(tput setaf 3)
   
    C_CYAN=$(tput setaf 6)
    CUR_HIDE=$(tput civis 2>/dev/null || true)
    CUR_SHOW=$(tput cnorm 2>/dev/null || true)
    EL=$(tput el 2>/dev/null || printf '\e[K')
    CUU1=$(tput cuu1 2>/dev/null || printf '\e[A')
    COLS=$(tput cols 2>/dev/null || echo 80)
    local ncolors
    ncolors=$(tput colors 2>/dev/null || echo 8)
    if ((ncolors >= 256)); then
      local c
      for c in 51 45 39 33 63 99 135 171; do GRADIENT+=("$(tput setaf "$c")"); done
    fi
  else
    C_RESET=$'\e[0m' C_BOLD=$'\e[1m' C_DIM=$'\e[2m'
    C_RED=$'\e[31m' C_GREEN=$'\e[32m' C_YELLOW=$'\e[33m' C_CYAN=$'\e[36m'
    CUR_HIDE=$'\e[?25l' CUR_SHOW=$'\e[?25h' EL=$'\e[K' CUU1=$'\e[A'
  fi
  [[ $COLS =~ ^[0-9]+$ ]] || COLS=80
  UI_READY=1
}

# ---------------------------------------------------------------------------
# Cleanup and signals
# ---------------------------------------------------------------------------

stop_pid() {
  local pid=$1
  [[ -n $pid ]] || return 0
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  return 0
}

restore_terminal() {
  stop_pid "$SPINNER_PID"
  SPINNER_PID=""
  if [[ -n $TTY_SAVED ]]; then
    stty "$TTY_SAVED" </dev/tty 2>/dev/null
    TTY_SAVED=""
  fi
  if ((UI_READY && !PLAIN)); then
    printf '%s%s' "$C_RESET" "$CUR_SHOW" >&3
  fi
}

cleanup() {
  local rc=$?
  stop_pid "$BG_PID"
  BG_PID=""
  restore_terminal
  finalize_log
  stop_pid "$SUDO_KEEPALIVE_PID"
  SUDO_KEEPALIVE_PID=""
  if [[ -n $WORKDIR && -d $WORKDIR ]]; then rm -rf -- "$WORKDIR"; fi
  exit "$rc"
}

on_signal() {
  local name=$1 code=$2
  trap - INT TERM HUP
  stop_pid "$BG_PID"
  BG_PID=""
  stop_pid "$SPINNER_PID"
  SPINNER_PID=""
  if ((STEP_ACTIVE)); then
    STEP_ERROR="Interrupted"
    step_finish fail
  elif ((UI_READY)); then
    printf '\n' >&3
  fi
  log "Interrupted by SIG$name"
  if ((UI_READY)); then
    printf '\n  %s%sInstaller interrupted.%s Nothing more will be done.\n' \
      "$C_BOLD" "$C_RED" "$C_RESET" >&3
    [[ -n $LOG_DEST ]] && printf '  Log file: %s\n\n' "$LOG_DEST" >&3
  fi
  exit "$code"
}

# ---------------------------------------------------------------------------
# Banner, sections, boxes
# ---------------------------------------------------------------------------

ui_banner() {
  if ((PLAIN)); then
    printf '\nReeframe %s installer (%s)\n' "$REEFRAME_VERSION" "$INSTALLER_VERSION"
    printf 'Backend service and desktop app\n'
    printf '%s\n' "========================================"
    ((DEMO)) && printf 'DEMO MODE: nothing on this computer will be changed.\n'
    return
  fi

  local -a top=('█▀█' '█▀▀' '█▀▀' '█▀▀' '█▀█' '▄▀█' '█▀▄▀█' '█▀▀')
  local -a bot=('█▀▄' '██▄' '██▄' '█▀ ' '█▀▄' '█▀█' '█ ▀ █' '██▄')
  local i color l1="" l2=""
  for i in "${!top[@]}"; do
    if ((${#GRADIENT[@]})); then color=${GRADIENT[i]}; else color=$C_CYAN; fi
    l1+="${C_BOLD}${color}${top[i]}${C_RESET} "
    l2+="${C_BOLD}${color}${bot[i]}${C_RESET} "
  done
  local rule
  repeat '─' 33
  rule=$REPLY

  printf '\n    %s\n    %s\n' "$l1" "$l2"
  printf '    %s%s%s\n' "$C_DIM" "$rule" "$C_RESET"
  printf '    %sReeframe %s%s  %s·  backend service and desktop app  ·  installer %s%s\n' \
    "$C_BOLD" "$REEFRAME_VERSION" "$C_RESET" "$C_DIM" "$INSTALLER_VERSION" "$C_RESET"
  if ((DEMO)); then
    printf '    %s%sDEMO MODE%s %s·  nothing on this computer will be changed%s\n' \
      "$C_BOLD" "$C_YELLOW" "$C_RESET" "$C_YELLOW" "$C_RESET"
  fi
}

ui_section() {
  log "== $1 =="
  if ((PLAIN)); then
    printf '\n== %s ==\n' "$1"
  else
    printf '\n  %s%s%s\n\n' "$C_BOLD" "$1" "$C_RESET"
  fi
}

ui_note() {
  log "$*"
  printf '  %s%s%s\n' "$C_DIM" "$*" "$C_RESET"
}

ui_warn() {
  log "WARNING: $*"
  if ((PLAIN)); then
    printf 'Warning: %s\n' "$*"
  else
    printf '  %s %s%s%s\n' "$ICON_WARN" "$C_YELLOW" "$*" "$C_RESET"
  fi
}

ui_error() {
  log "ERROR: $*"
  if ((UI_READY && !PLAIN)); then
    printf '  %s %s%s%s\n' "$ICON_FAIL" "$C_RED" "$*" "$C_RESET" >&2
  else
    printf 'Error: %s\n' "$*" >&2
  fi
}

# Draw a box. Usage: ui_box <color> <title> <row>...
# Each row is "label<TAB>value"; a row without a tab is printed as is, and an
# empty row is a blank line.
ui_box() {
  local color=$1 title=$2
  shift 2
  local -a rows=("$@")
  local lw=0 w=${#title} row label value text
  local -a texts=()

  for row in "${rows[@]}"; do
    if [[ $row == *$'\t'* ]]; then
      label=${row%%$'\t'*}
      ((${#label} > lw)) && lw=${#label}
    fi
  done
  for row in "${rows[@]}"; do
    if [[ $row == *$'\t'* ]]; then
      label=${row%%$'\t'*} value=${row#*$'\t'}
      printf -v text '%-*s   %s' "$lw" "$label" "$value"
    else
      text=$row
    fi
    texts+=("$text")
    ((${#text} > w)) && w=${#text}
  done
  w=$((w + 4))
  # Keep the box inside the terminal; a longer row runs past the right edge.
  ((w > COLS - 4)) && w=$((COLS - 4))
  ((w < ${#title} + 6)) && w=$((${#title} + 6))

  local h v tl tr bl br
  if ((PLAIN)); then
    h='-' v='|' tl='+' tr='+' bl='+' br='+'
  else
    h='─' v='│' tl='╭' tr='╮' bl='╰' br='╯'
  fi

  local fill
  repeat "$h" $((w - ${#title} - 3))
  fill=$REPLY
  printf '\n  %s%s%s %s%s%s %s%s%s\n' "$color" "$tl" "$h" "$C_BOLD" "$title" "$C_RESET" "$color" "$fill$tr" "$C_RESET"
  printf '  %s%s%s%*s%s%s%s\n' "$color" "$v" "$C_RESET" "$w" '' "$color" "$v" "$C_RESET"
  for text in "${texts[@]}"; do
    local pad=$((w - ${#text} - 2))
    if ((pad < 0)); then
      printf '  %s%s%s  %s\n' "$color" "$v" "$C_RESET" "$text"
    else
      printf '  %s%s%s  %s%*s%s%s%s\n' "$color" "$v" "$C_RESET" "$text" "$pad" '' "$color" "$v" "$C_RESET"
    fi
  done
  printf '  %s%s%s%*s%s%s%s\n' "$color" "$v" "$C_RESET" "$w" '' "$color" "$v" "$C_RESET"
  repeat "$h" "$w"
  printf '  %s%s%s%s%s\n' "$color" "$bl" "$REPLY" "$br" "$C_RESET"

  log "[$title]"
  for text in "${texts[@]}"; do
    # The setup token is shown on screen only.
    [[ -n $SETUP_TOKEN ]] && text=${text//"$SETUP_TOKEN"/(shown on screen, not logged)}
    log "  $text"
  done
}

# ---------------------------------------------------------------------------
# Steps
# ---------------------------------------------------------------------------

# Build the step line, in REPLY. Usage: step_line <icon> <spinner> <elapsed> [title color]
step_line() {
  local icon=$1 spin=$2 el=$3 tcolor=${4:-}
  local tw=$((COLS - 24))
  ((tw > 44)) && tw=44
  ((tw < 12)) && tw=12
  local t=$STEP_TITLE
  ((${#t} > tw)) && t="${t:0:tw-3}..."
  printf -v REPLY '  %s  %s%*d/%d%s  %s%-*s%s %s %s%7s%s' \
    "$icon" "$C_DIM" "${#STEP_TOTAL}" "$STEP_N" "$STEP_TOTAL" "$C_RESET" \
    "$tcolor" "$tw" "$t" "$C_RESET" "$spin" "$C_DIM" "$el" "$C_RESET"
}

SPIN_FRAMES='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏'

spinner_start() {
  (
    trap 'exit 0' TERM
    local i=0
    while :; do
      now_us
      fmt_duration $((NOW_US - STEP_START))
      step_line "$ICON_RUN" "${C_CYAN}${SPIN_FRAMES:i:1}${C_RESET}" "$REPLY" "$C_BOLD"
      printf '\r%s%s' "$REPLY" "$EL" >&3
      i=$(((i + 1) % 10))
      sleep 0.1
    done
  ) &
  SPINNER_PID=$!
}

# Record a warning for the current step. The step still counts as done.
step_warn() {
  STEP_WARNINGS+=("$*")
  ALL_WARNINGS+=("$*")
  log "WARNING: $*"
}

# Usage: run_step [--progress] <title> <command> [args...]
# The command runs in this shell (so it can set variables for later steps)
# with stdin from /dev/null and stdout/stderr going to the log. With
# --progress, the command draws its own progress bar through progress_tick.
run_step() {
  STEP_MODE="spin"
  if [[ $1 == --progress ]]; then
    STEP_MODE="progress"
    shift
  fi
  STEP_TITLE=$1
  shift
  STEP_N=$((STEP_N + 1))
  STEP_WARNINGS=()
  STEP_ERROR=""
  STEP_ACTIVE=1
  STEP_LOG_MARK=$(stat -c %s "$LOG_FILE" 2>/dev/null || echo 0)
  now_us
  STEP_START=$NOW_US
  log "---- [$STEP_N/$STEP_TOTAL] $STEP_TITLE"

  if ((PLAIN)); then
    printf '[%d/%d] %s ... ' "$STEP_N" "$STEP_TOTAL" "$STEP_TITLE" >&3
  else
    printf '%s' "$CUR_HIDE" >&3
    [[ $STEP_MODE == spin ]] && spinner_start
  fi

  "$@" </dev/null >>"$LOG_FILE" 2>&1
  local rc=$?

  if ((rc != 0)); then
    [[ -n $STEP_ERROR ]] || STEP_ERROR="Step failed (exit code $rc)"
    step_finish fail
    return "$rc"
  fi
  if ((${#STEP_WARNINGS[@]})); then
    step_finish warn
  else
    step_finish ok
  fi
}

# Print the final line of the current step. Usage: step_finish ok|warn|fail
step_finish() {
  local status=$1
  stop_pid "$SPINNER_PID"
  SPINNER_PID=""
  STEP_ACTIVE=0
  now_us
  fmt_duration $((NOW_US - STEP_START))
  local el=$REPLY w line
  local -a tail_lines=()

  # Grab this step's own log output before the result line is appended.
  if [[ $status == fail && $STEP_ERROR != Interrupted && -n $LOG_FILE ]]; then
    mapfile -t tail_lines < <(tail -c +"$((STEP_LOG_MARK + 1))" "$LOG_FILE" | grep -v -- '---- \[' | tail -n 6)
  fi

  case $status in
    ok) log "     done ($el)" ;;
    warn) log "     done with warnings ($el)" ;;
    fail) log "     FAILED ($el): $STEP_ERROR" ;;
  esac

  if ((PLAIN)); then
    case $status in
      ok) printf 'done (%s)\n' "$el" >&3 ;;
      warn) printf 'done, with warnings (%s)\n' "$el" >&3 ;;
      fail) printf 'FAILED (%s)\n' "$el" >&3 ;;
    esac
    for w in "${STEP_WARNINGS[@]}"; do printf '    warning: %s\n' "$w" >&3; done
    [[ $status == fail ]] && printf '    error: %s\n' "$STEP_ERROR" >&3
  else
    case $status in
      ok) step_line "$ICON_OK" " " "$el" ;;
      warn) step_line "$ICON_WARN" " " "$el" "$C_YELLOW" ;;
      fail) step_line "$ICON_FAIL" " " "$el" "$C_BOLD$C_RED" ;;
    esac
    # Rewrite the step line and clear the progress line below it, if any.
    printf '\r%s%s\n%s' "$REPLY" "$EL" "$EL" >&3
    for w in "${STEP_WARNINGS[@]}"; do
      printf '        %s↳ %s%s\n' "$C_YELLOW" "$w" "$C_RESET" >&3
    done
    [[ $status == fail ]] && printf '        %s↳ %s%s\n' "$C_RED" "$STEP_ERROR" "$C_RESET" >&3
  fi

  if ((${#tail_lines[@]})); then
    printf '        %sLast log lines:%s\n' "$C_DIM" "$C_RESET" >&3
    for line in "${tail_lines[@]}"; do
      printf '        %s%s%s\n' "$C_DIM" "${line:0:COLS-10}" "$C_RESET" >&3
    done
  fi
  ((PLAIN)) || printf '%s' "$CUR_SHOW" >&3
}

# ---------------------------------------------------------------------------
# Progress bar
# ---------------------------------------------------------------------------

P_LAST_T=0 P_LAST_B=0 P_SPEED=0 P_MARK=0 P_FRAME=0

progress_reset() { P_LAST_T=0 P_LAST_B=0 P_SPEED=0 P_MARK=0 P_FRAME=0; }

# Report progress. Usage: progress_tick <bytes received> <total bytes or 0>
progress_tick() {
  local got=$1 total=$2
  now_us
  if ((P_LAST_T == 0)); then
    P_LAST_T=$NOW_US P_LAST_B=$got
  elif ((NOW_US - P_LAST_T >= 400000)); then
    local inst=$(((got - P_LAST_B) * 1000000 / (NOW_US - P_LAST_T)))
    if ((P_SPEED == 0)); then
      P_SPEED=$inst
    else
      P_SPEED=$(((P_SPEED * 6 + inst * 4) / 10))
    fi
    P_LAST_T=$NOW_US P_LAST_B=$got
  fi

  if ((PLAIN)); then
    # No animation in plain mode: print a mark at every quarter.
    if ((total > 0)); then
      local pct=$((got * 100 / total))
      while ((P_MARK < 4 && pct >= (P_MARK + 1) * 25)); do
        P_MARK=$((P_MARK + 1))
        printf '%d%% ' $((P_MARK * 25)) >&3
      done
    fi
    return
  fi

  progress_draw "$got" "$total"
}

progress_draw() {
  local got=$1 total=$2
  local frame=${SPIN_FRAMES:P_FRAME:1}
  P_FRAME=$(((P_FRAME + 1) % 10))

  fmt_duration $((NOW_US - STEP_START))
  step_line "$ICON_RUN" "${C_CYAN}${frame}${C_RESET}" "$REPLY" "$C_BOLD"
  local line=$REPLY

  local bw=$((COLS - 56))
  ((bw > 36)) && bw=36
  ((bw < 10)) && bw=10

  local bar pct_s sizes speed eta=""
  if ((total > 0)); then
    ((got > total)) && got=$total
    local pct=$((got * 100 / total)) fill=$((got * bw / total))
    repeat '━' "$fill"
    bar="${C_CYAN}${REPLY}${C_RESET}"
    repeat '─' $((bw - fill))
    bar+="${C_DIM}${REPLY}${C_RESET}"
    printf -v pct_s '%3d%%' "$pct"
    fmt_bytes "$got"
    sizes=$REPLY
    fmt_bytes "$total"
    sizes+=" / $REPLY"
    if ((P_SPEED > 0)); then
      local left=$(((total - got) / P_SPEED))
      printf -v eta 'ETA %d:%02d' $((left / 60)) $((left % 60))
    fi
  else
    # Unknown size: a block bouncing along the track.
    local pos=$((P_FRAME * (bw - 3) / 9))
    repeat '─' "$pos"
    bar="${C_DIM}${REPLY}${C_RESET}${C_CYAN}━━━${C_RESET}"
    repeat '─' $((bw - 3 - pos))
    bar+="${C_DIM}${REPLY}${C_RESET}"
    pct_s="  ? "
    fmt_bytes "$got"
    sizes=$REPLY
  fi
  if ((P_SPEED > 0)); then
    fmt_bytes "$P_SPEED"
    speed="$REPLY/s  "
  else
    speed=""
  fi

  printf '\r%s%s\n        %s %s%s%s  %s  %s%s%s%s%s\r%s' \
    "$line" "$EL" "$bar" "$C_BOLD" "$pct_s" "$C_RESET" "$sizes" \
    "$C_DIM" "$speed" "$eta" "$C_RESET" "$EL" "$CUU1" >&3
}

# Last Content-Length in a curl header dump (the final response after
# redirects), in REPLY. 0 when unknown.
read_content_length() {
  local line len=0
  [[ -f $1 ]] || { REPLY=0; return; }
  while IFS= read -r line; do
    line=${line%$'\r'}
    case ${line,,} in
      http/*) len=0 ;;
      content-length:*)
        len=${line#*:}
        len=${len//[!0-9]/}
        ;;
    esac
  done <"$1"
  REPLY=${len:-0}
}

# Download a URL with a live progress bar. Usage: download <url> <dest>
# curl writes the response headers as it receives them (-D), which gives the
# total size; the bytes received are read from the growing output file.
download() {
  local url=$1 dest=$2 hdr="$WORKDIR/headers.$STEP_N"
  : >"$hdr"
  log "GET $url"
  curl -fL --retry 3 --retry-delay 2 --connect-timeout 20 -sS \
    -D "$hdr" -o "$dest" "$url" &
  BG_PID=$!
  progress_reset

  local got total
  while kill -0 "$BG_PID" 2>/dev/null; do
    read_content_length "$hdr"
    total=$REPLY
    got=$(stat -c %s "$dest" 2>/dev/null || echo 0)
    progress_tick "$got" "$total"
    sleep 0.15
  done
  wait "$BG_PID"
  local rc=$?
  BG_PID=""
  if ((rc != 0)); then
    STEP_ERROR="Download failed (curl exit code $rc): $url"
    return "$rc"
  fi
  got=$(stat -c %s "$dest" 2>/dev/null || echo 0)
  progress_tick "$got" "$got"
  fmt_bytes "$got"
  log "Saved $dest ($REPLY)"
}

# ---------------------------------------------------------------------------
# Prompts (always on /dev/tty, so they work under curl | bash)
# ---------------------------------------------------------------------------

prompt_label() {
  if ((PLAIN)); then
    REPLY="$1: "
  else
    REPLY="  ${C_CYAN}?${C_RESET} ${C_BOLD}$1${C_RESET} "
  fi
}

# Read one line from the terminal, in REPLY. Usage: prompt_line <label> [default]
prompt_line() {
  local label=$1 def=${2:-} answer=""
  [[ -n $def ]] && label+=" ${C_DIM}[$def]${C_RESET}"
  prompt_label "$label"
  printf '%s' "$REPLY" >/dev/tty
  IFS= read -r answer </dev/tty || answer=""
  REPLY=${answer:-$def}
}

# The admin account is created in the Reeframe app, with the one-time setup
# token the summary prints. For unattended installs REEFRAME_ADMIN_USER and
# REEFRAME_ADMIN_PASSWORD make the installer create it with that token
# instead. Sets ADMIN_USER and ADMIN_PASSWORD (empty when the app does it).
ask_admin() {
  ui_section "Administrator account"

  if [[ -n ${REEFRAME_ADMIN_PASSWORD:-} ]]; then
    ADMIN_USER=${REEFRAME_ADMIN_USER:-admin}
    local bytes
    bytes=$(LC_ALL=C; printf '%s' "${#REEFRAME_ADMIN_PASSWORD}")
    if ((${#REEFRAME_ADMIN_PASSWORD} < 8 || bytes > 72)); then
      ui_error "REEFRAME_ADMIN_PASSWORD must be at least 8 characters and at most 72 bytes."
      exit 1
    fi
    ADMIN_PASSWORD=$REEFRAME_ADMIN_PASSWORD
    ui_note "Using the account from REEFRAME_ADMIN_USER / REEFRAME_ADMIN_PASSWORD ($ADMIN_USER)."
    return
  fi
  ADMIN_USER="" ADMIN_PASSWORD=""
  ui_note "You create the admin account in the Reeframe app. The summary at the end shows the one-time setup token it asks for."
}

# ---------------------------------------------------------------------------
# Demo steps: they only sleep and write to the log.
# ---------------------------------------------------------------------------

# Usage: demo_work <seconds> <log line>...
demo_work() {
  local secs=$1
  shift
  local msg
  for msg in "$@"; do echo "$msg"; done
  if ((DEMO_FAIL == STEP_N)); then
    sleep "$secs"
    echo "E: simulated error in step $STEP_N"
    echo "E: this is what a failing step looks like (--demo-fail $DEMO_FAIL)"
    STEP_ERROR="Simulated failure (--demo-fail $DEMO_FAIL)"
    return 1
  fi
  sleep "$secs"
}

DETECTED_OS="unknown"
DETECTED_ARCH="unknown"

demo_check_system() {
  local id="" version="" pretty=""
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    id=$(. /etc/os-release && echo "${ID:-}")
    # shellcheck disable=SC1091
    version=$(. /etc/os-release && echo "${VERSION_ID:-}")
    # shellcheck disable=SC1091
    pretty=$(. /etc/os-release && echo "${PRETTY_NAME:-}")
  fi
  DETECTED_OS=${pretty:-unknown}
  DETECTED_ARCH=$(uname -m)
  echo "OS: $DETECTED_OS ($id $version), arch: $DETECTED_ARCH"
  demo_work 0.8 || return
  case "$id:$version:$DETECTED_ARCH" in
    ubuntu:24.04:x86_64 | debian:12:x86_64) ;;
    *) step_warn "Found $DETECTED_OS on $DETECTED_ARCH; the installer supports Ubuntu 24.04 and Debian 12 (with --docker) on x86_64" ;;
  esac
}

demo_download() {
  # REEFRAME_DEMO_URL makes the first download real, into a temp dir that is
  # deleted on exit, to try the progress bar against a real server.
  if [[ -n ${REEFRAME_DEMO_URL:-} && $STEP_N -eq 3 ]]; then
    download "$REEFRAME_DEMO_URL" "$WORKDIR/demo-download"
    return
  fi
  local file=$1 total=$2 mib_per_s=$3 got=0 chunk
  local rate=$((mib_per_s * 1048576 + RANDOM * 100))
  echo "GET $file from GitHub Releases (simulated)"
  progress_reset
  if ((DEMO_FAIL == STEP_N)); then
    total=$((total / 3))
  fi
  while ((got < total)); do
    sleep 0.1
    chunk=$((rate * (60 + RANDOM % 80) / 1000))
    got=$((got + chunk))
    ((got > total)) && got=$total
    progress_tick "$got" "$2"
  done
  if ((DEMO_FAIL == STEP_N)); then
    echo "curl: (56) Recv failure: Connection reset by peer (simulated)"
    STEP_ERROR="Download failed (simulated, --demo-fail $DEMO_FAIL)"
    return 56
  fi
  fmt_bytes "$total"
  echo "Saved $file ($REPLY) (simulated)"
}

demo_main() {
  local backend_pkg="reeframe-backend_${BACKEND_VERSION}_ubuntu24.04_amd64.deb"
  local frontend_pkg="reeframe-frontend_${FRONTEND_VERSION}_amd64.deb"

  ask_admin

  ui_section "Installing"
  STEP_TOTAL=11
  run_step "Checking the system" demo_check_system || return
  run_step "Checking required tools" demo_work 0.6 "curl, sha256sum, systemctl: found" || return
  run_step --progress "Downloading backend $BACKEND_VERSION" demo_download "$backend_pkg" $((38 * 1048576 + 734003)) 9 || return
  run_step --progress "Downloading desktop app $FRONTEND_VERSION" demo_download "$frontend_pkg" $((91 * 1048576 + 209715)) 21 || return
  run_step "Verifying checksums" demo_work 1.1 "$backend_pkg: OK" "$frontend_pkg: OK" || return
  run_step "Installing backend package" demo_work 2.4 "dpkg -i $backend_pkg (simulated)" || return
  run_step "Generating secrets" demo_work 0.5 "/etc/reeframe/env: kept existing secrets (simulated)" || return
  run_step "Starting reeframe.service" demo_start_service || return
  run_step "Reading the certificate fingerprint and setup token" demo_first_run || return
  run_step "Writing desktop app defaults" demo_work 0.4 "/etc/reeframe/frontend-defaults.json (simulated)" || return
  run_step "Installing desktop app" demo_work 2.0 "dpkg -i $frontend_pkg (simulated)" || return
}

# Made-up values, so the summary looks like a real one.
demo_first_run() {
  demo_work 0.8 "$DAEMON_BIN ${FINGERPRINT_ARGS[*]} (simulated)" "cat $SETUP_TOKEN_FILE (simulated)" || return
  CERT_FINGERPRINT="3F:A2:9C:41:D0:7B:E5:18:6A:C3:F4:92:0E:B7:5D:26:81:CC:4A:F0:39:DE:72:15:A8:6E:B1:04:97:2C:5F:E3"
  SETUP_TOKEN="demo-7Kq2-Xv9P-mR4t"
}

demo_start_service() {
  demo_work 1.8 "systemctl enable --now reeframe.service (simulated)" \
    "waiting for $API_URL/health" || return
  step_warn "The backend listens on all interfaces, so other computers on your network can reach it"
}

# ---------------------------------------------------------------------------
# Root access and logging
# ---------------------------------------------------------------------------

# Run a command as root: directly when the installer runs as root, otherwise
# through sudo (already authorised by get_root, so it never prompts here).
as_root() {
  if ((EUID == 0)); then
    "$@"
  else
    sudo -n "$@"
  fi
}

get_root() {
  ((EUID == 0)) && return 0
  if ! command -v sudo >/dev/null 2>&1; then
    ui_error "Installing needs root. Run this installer as root, or install sudo first."
    exit 1
  fi
  ui_section "Administrator rights"
  ui_note "Changing system packages and files under $ETC_DIR needs administrator rights."
  if sudo -n true 2>/dev/null; then
    ui_note "sudo is already authorised for this session."
  else
    if ! have_tty; then
      ui_error "sudo needs a password and there is no terminal to ask on. Run as root or with passwordless sudo."
      exit 1
    fi
    ui_note "sudo asks for your password once. The installer does not see or keep it."
    # shellcheck disable=SC2024 # sudo reads the password from the terminal
    if ! sudo -v </dev/tty; then
      ui_error "sudo did not grant administrator rights."
      exit 1
    fi
  fi
  log "sudo authorised"
  # Keep the sudo timestamp fresh while slow steps run.
  (
    trap 'kill "$s" 2>/dev/null; exit 0' TERM
    while :; do
      sleep 50 &
      s=$!
      wait "$s"
      sudo -n -v 2>/dev/null || exit 0
    done
  ) &
  SUDO_KEEPALIVE_PID=$!
  LOG_DEST=$INSTALL_LOG
}

# The real installer logs to INSTALL_LOG. As root it writes there directly;
# otherwise it logs to a private temp file and appends that to INSTALL_LOG
# when it ends.
init_log() {
  if [[ -n ${REEFRAME_LOG:-} ]]; then
    LOG_FILE=$REEFRAME_LOG
  elif ((!DEMO && EUID == 0)); then
    LOG_FILE=$INSTALL_LOG
  else
    LOG_FILE="${TMPDIR:-/tmp}/reeframe-install-$(date +%Y%m%d-%H%M%S).log"
    ((DEMO)) || LOG_COPY_PENDING=1
  fi
  if ! (umask 077 && : >>"$LOG_FILE") 2>/dev/null; then
    echo "Cannot write the log file $LOG_FILE" >&2
    exit 1
  fi
  LOG_DEST=$LOG_FILE
  log "Reeframe installer $INSTALLER_VERSION, Reeframe $REEFRAME_VERSION"
  log "Args: mode=$MODE docker=$USE_DOCKER no_desktop=$NO_DESKTOP demo=$DEMO plain=$PLAIN demo_fail=$DEMO_FAIL"
  log "Host: $(uname -srm), user id $EUID"
  log "Terminal: TERM=${TERM:-unset} stdout_tty=$([[ -t 1 ]] && echo yes || echo no)"
  [[ -n ${REEFRAME_PACKAGES_DIR:-} ]] && log "Packages from local folder: $REEFRAME_PACKAGES_DIR"
  [[ -n ${REEFRAME_DOCKER_IMAGE:-} ]] && log "Docker image override: $REEFRAME_DOCKER_IMAGE"
  return 0
}

finalize_log() {
  ((LOG_COPY_PENDING)) || return 0
  LOG_COPY_PENDING=0
  [[ $LOG_DEST == "$INSTALL_LOG" ]] || return 0
  if as_root sh -c 'cat >>"$1" && chmod 0644 "$1"' sh "$INSTALL_LOG" <"$LOG_FILE" 2>/dev/null; then
    rm -f -- "$LOG_FILE"
  else
    LOG_DEST=$LOG_FILE
  fi
}

# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------

read_os_release() {
  local line key value
  [[ -r /etc/os-release ]] || return 0
  while IFS= read -r line; do
    key=${line%%=*}
    value=${line#*=}
    value=${value#\"}
    value=${value%\"}
    case $key in
      ID) OS_ID=$value ;;
      VERSION_ID) OS_VERSION=$value ;;
      PRETTY_NAME) OS_PRETTY=$value ;;
    esac
  done </etc/os-release
}

check_system() {
  read_os_release
  OS_ARCH=$(uname -m)
  echo "OS: ${OS_PRETTY:-unknown} (ID=$OS_ID VERSION_ID=$OS_VERSION), arch: $OS_ARCH"
  case "$OS_ID:$OS_VERSION" in
    ubuntu:24.04) OS_TAG="ubuntu24.04" ;;
    debian:12)
      if ((!USE_DOCKER)); then
        STEP_ERROR="The backend package needs glibc 2.38, which Debian 12 lacks. Use --docker on Debian 12"
        return 1
      fi
      OS_TAG="debian12"
      ;;
    *)
      STEP_ERROR="Reeframe supports Ubuntu 24.04 and Debian 12 (Debian 12 only with --docker); this computer runs ${OS_PRETTY:-an unknown system}"
      return 1
      ;;
  esac
  if [[ $OS_ARCH != x86_64 ]]; then
    STEP_ERROR="Reeframe supports x86_64 (amd64) only; this computer is $OS_ARCH"
    return 1
  fi
  if ((!USE_DOCKER)) && [[ ! -d /run/systemd/system ]]; then
    STEP_ERROR="systemd is not running here, and the backend runs as a systemd service. Try --docker"
    return 1
  fi
  BACKEND_PKG="reeframe-backend_${BACKEND_VERSION}_${OS_TAG}_amd64.deb"
  FRONTEND_PKG="reeframe-frontend_${FRONTEND_VERSION}_amd64.deb"
}

check_tools() {
  local t missing=()
  if ((USE_DOCKER)) && ! command -v docker >/dev/null 2>&1; then
    STEP_ERROR="Docker is not installed. Install it first: $DOCKER_DOCS"
    return 1
  fi
  for t in curl sha256sum apt-get dpkg-query; do
    command -v "$t" >/dev/null 2>&1 || missing+=("$t")
  done
  if ((${#missing[@]})); then
    STEP_ERROR="Missing required tools: ${missing[*]}"
    return 1
  fi
  if [[ -n ${REEFRAME_PACKAGES_DIR:-} && ! -d $REEFRAME_PACKAGES_DIR ]]; then
    STEP_ERROR="REEFRAME_PACKAGES_DIR is not a folder: $REEFRAME_PACKAGES_DIR"
    return 1
  fi
  command -v openssl >/dev/null 2>&1 || echo "openssl not found; secrets will come from /dev/urandom"
  echo "Tools found: curl sha256sum apt-get dpkg-query"
}

# Installed version of a package, in REPLY (empty when not installed).
installed_version() {
  REPLY=$(dpkg-query -W -f='${db:Status-Status} ${Version}' "$1" 2>/dev/null) || REPLY=""
  if [[ $REPLY == installed\ * ]]; then
    REPLY=${REPLY#installed }
  else
    REPLY=""
  fi
}

# 0 when our container exists, 1 when no container has that name, 2 when a
# container of that name exists that this installer did not create.
our_container() {
  local label
  label=$(as_root docker inspect -f "{{ index .Config.Labels \"$DOCKER_LABEL\" }}" "$DOCKER_CONTAINER" 2>/dev/null) || return 1
  [[ $label == 1 ]] && return 0
  return 2
}

check_current() {
  installed_version reeframe-backend
  BACKEND_OLD=$REPLY
  installed_version reeframe-frontend
  FRONTEND_OLD=$REPLY
  echo "Installed: backend=${BACKEND_OLD:-none} frontend=${FRONTEND_OLD:-none}"

  local rc=1
  if command -v docker >/dev/null 2>&1; then
    our_container
    rc=$?
  fi
  if ((USE_DOCKER)); then
    if [[ -n $BACKEND_OLD ]]; then
      STEP_ERROR="The backend is installed as a package (reeframe.service). Remove it with --uninstall, then run --docker again"
      return 1
    fi
    if ((rc == 2)); then
      STEP_ERROR="A container named '$DOCKER_CONTAINER' exists that this installer did not create. Rename or remove it first"
      return 1
    fi
  elif ((rc == 0)); then
    STEP_ERROR="The backend runs in Docker (container '$DOCKER_CONTAINER'). Run the installer with --docker, or --uninstall first"
    return 1
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Downloads and checksums
# ---------------------------------------------------------------------------

release_url() { # repo version file
  REPLY="https://github.com/$1/releases/download/v$2/$3"
}

# Fetch a package and its SHA256SUMS into WORKDIR/<kind>/. With
# REEFRAME_PACKAGES_DIR set, both come from that folder instead of GitHub.
# Usage: fetch_package <kind> <repo> <version> <file>
fetch_package() {
  local repo=$2 version=$3 file=$4 dir="$WORKDIR/$1"
  mkdir -p "$dir"
  chmod 0755 "$dir"
  if [[ -n ${REEFRAME_PACKAGES_DIR:-} ]]; then
    local src="$REEFRAME_PACKAGES_DIR/$file"
    if [[ ! -f $src ]]; then
      STEP_ERROR="$file is not in REEFRAME_PACKAGES_DIR ($REEFRAME_PACKAGES_DIR)"
      return 1
    fi
    download "file://$(realpath "$src")" "$dir/$file" || return
    # Every SHA256SUMS* file in the folder counts, so backend and frontend
    # sums can sit side by side (for example SHA256SUMS and SHA256SUMS.frontend).
    cat "$REEFRAME_PACKAGES_DIR"/SHA256SUMS* >"$dir/SHA256SUMS" 2>/dev/null
  else
    release_url "$repo" "$version" "$file"
    download "$REPLY" "$dir/$file" || return
    release_url "$repo" "$version" SHA256SUMS
    if ! curl -fsSL --retry 3 -o "$dir/SHA256SUMS" "$REPLY"; then
      STEP_ERROR="Could not download SHA256SUMS: $REPLY"
      return 1
    fi
  fi
  chmod 0644 "$dir/$file"
}

verify_package() { # kind file
  local dir="$WORKDIR/$1" file=$2 line
  line=$(awk -v f="$file" '$2 == f || $2 == "*" f { print $1 "  " f; exit }' "$dir/SHA256SUMS" 2>/dev/null)
  if [[ -z $line ]]; then
    STEP_ERROR="SHA256SUMS has no entry for $file"
    return 1
  fi
  if ! (cd "$dir" && printf '%s\n' "$line" | sha256sum -c -); then
    STEP_ERROR="Checksum mismatch for $file. The download is damaged or was changed"
    return 1
  fi
}

verify_packages() {
  if ((!USE_DOCKER)); then
    verify_package backend "$BACKEND_PKG" || return
  fi
  ((NO_DESKTOP)) && return 0
  verify_package frontend "$FRONTEND_PKG"
}

# ---------------------------------------------------------------------------
# Install steps
# ---------------------------------------------------------------------------

apt_get() {
  as_root env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1 \
    apt-get -y -o DPkg::Lock::Timeout=300 \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "$@"
}

update_package_lists() {
  if ! apt_get update; then
    step_warn "apt-get update reported errors; continuing with the current package lists"
  fi
}

# Write the two secrets to ENV_FILE (root, 0600) unless they already have a
# value. The values are generated inside the root shell, so they never show
# up in a command line.
write_secrets() {
  as_root bash -s -- "$ENV_FILE" <<'EOF'
set -eu
f=$1
umask 077
install -d -m 0755 "$(dirname "$f")"
[ -f "$f" ] || : >"$f"
if [ -s "$f" ] && [ -n "$(tail -c 1 "$f")" ]; then echo >>"$f"; fi
gen() {
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -base64 32
  else
    head -c 32 /dev/urandom | base64
  fi
}
for key in VMS_ENCRYPTION_KEY VMS_AUTH__JWT_SECRET; do
  if grep -Eq "^[[:space:]]*${key}=[^[:space:]]" "$f"; then
    echo "$key: kept the existing value"
  else
    printf '%s=%s\n' "$key" "$(gen)" >>"$f"
    echo "$key: generated"
  fi
done
chown root:root "$f"
chmod 0600 "$f"
EOF
}

install_backend() {
  if [[ -n $BACKEND_OLD ]] && dpkg --compare-versions "$BACKEND_OLD" gt "$BACKEND_VERSION"; then
    step_warn "Backend $BACKEND_OLD is newer than $BACKEND_VERSION; left as it is"
    return 0
  fi
  if [[ $BACKEND_OLD == "$BACKEND_VERSION" ]]; then
    echo "Backend $BACKEND_VERSION is already installed"
    return 0
  fi
  apt_get install "$WORKDIR/backend/$BACKEND_PKG"
}

# Find the scheme the local backend answers on and set API_URL to it. Only
# the local connection skips certificate checks (-k); the summary shows the
# fingerprint for the app to compare.
find_api_url() {
  local scheme
  for scheme in https http; do
    if curl -fsS -k -m 3 -o /dev/null "$scheme://localhost:$BACKEND_PORT/health" 2>/dev/null; then
      API_URL="$scheme://localhost:$BACKEND_PORT"
      return 0
    fi
  done
  return 1
}

# curl against the local backend: -k, as in find_api_url.
api_curl() { curl -k "$@"; }

wait_for_backend() { # hint for the error message
  local hint=$1 waited=0 state
  while ((waited < HEALTH_TIMEOUT)); do
    if find_api_url; then
      echo "Backend answered on $API_URL/health after ${waited}s"
      return 0
    fi
    if ((!USE_DOCKER)); then
      state=$(systemctl is-active reeframe.service 2>/dev/null)
      if [[ $state == failed ]]; then
        as_root journalctl -u reeframe.service -n 30 --no-pager 2>&1
        STEP_ERROR="reeframe.service failed to start. See: $hint"
        return 1
      fi
    fi
    sleep 2
    waited=$((waited + 2))
  done
  if ((USE_DOCKER)); then
    as_root docker logs --tail 30 "$DOCKER_CONTAINER" 2>&1
  else
    as_root journalctl -u reeframe.service -n 30 --no-pager 2>&1
  fi
  STEP_ERROR="The backend did not answer on https://localhost:$BACKEND_PORT/health within ${HEALTH_TIMEOUT}s. See: $hint"
  return 1
}

lan_warning() {
  step_warn "The backend listens on all interfaces, so other computers on your network can reach it"
}

start_service() {
  as_root systemctl daemon-reload
  as_root systemctl enable reeframe.service || {
    STEP_ERROR="Could not enable reeframe.service"
    return 1
  }
  if ! as_root systemctl start reeframe.service; then
    as_root journalctl -u reeframe.service -n 30 --no-pager 2>&1
    STEP_ERROR="reeframe.service did not start. See: journalctl -u reeframe"
    return 1
  fi
  wait_for_backend "journalctl -u reeframe" || return
  lan_warning
}

docker_image() { REPLY=${REEFRAME_DOCKER_IMAGE:-$DOCKER_IMAGE}; }

pull_image() {
  docker_image
  local image=$REPLY
  if as_root docker image inspect "$image" >/dev/null 2>&1; then
    echo "Image $image is already present"
    return 0
  fi
  if ! as_root docker pull "$image"; then
    STEP_ERROR="Could not pull $image"
    return 1
  fi
}

start_container() {
  docker_image
  local image=$REPLY uid gid current running logs
  if ! uid=$(as_root docker run --rm --entrypoint id "$image" -u) ||
    ! gid=$(as_root docker run --rm --entrypoint id "$image" -g); then
    STEP_ERROR="Could not read the service user from $image"
    return 1
  fi
  echo "Image user: $uid:$gid"
  as_root install -d -m 0750 "$DATA_DIR"
  if [[ $(as_root stat -c '%u:%g' "$DATA_DIR") != "$uid:$gid" ]]; then
    as_root chown -R "$uid:$gid" "$DATA_DIR"
  fi

  if our_container; then
    current=$(as_root docker inspect -f '{{.Config.Image}}' "$DOCKER_CONTAINER")
    running=$(as_root docker inspect -f '{{.State.Running}}' "$DOCKER_CONTAINER")
    logs=$(as_root docker inspect -f '{{.HostConfig.LogConfig.Type}} max-size={{index .HostConfig.LogConfig.Config "max-size"}} max-file={{index .HostConfig.LogConfig.Config "max-file"}}' "$DOCKER_CONTAINER")
    if [[ $current == "$image" && $logs == "$DOCKER_LOG_CONFIG" ]]; then
      echo "Container already uses $image (running=$running)"
      [[ $running == true ]] || as_root docker start "$DOCKER_CONTAINER"
      wait_for_backend "docker logs $DOCKER_CONTAINER" || return
      lan_warning
      return 0
    fi
    echo "Replacing container ($current, log: $logs) with $image (log: $DOCKER_LOG_CONFIG)"
    as_root docker rm -f "$DOCKER_CONTAINER"
  fi

  if ! as_root docker run -d --name "$DOCKER_CONTAINER" --label "$DOCKER_LABEL=1" \
    --restart unless-stopped --network host --env-file "$ENV_FILE" "${DOCKER_LOG_OPTS[@]}" \
    -v "$DATA_DIR:/var/lib/reeframe" "$image"; then
    STEP_ERROR="Could not start the backend container"
    return 1
  fi
  wait_for_backend "docker logs $DOCKER_CONTAINER" || return
  lan_warning
}

json_escape() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  REPLY=$s
}

# Ask the backend whether an admin exists without creating one: /auth/setup
# answers 409 once any user exists, and rejects an empty body otherwise.
# Returns 0 when an admin exists, 1 when not, 2 when the backend is down.
admin_probe() {
  local code
  find_api_url || return 2
  code=$(printf '{"username":"","password":""}' | api_curl -s -m 5 -o /dev/null -w '%{http_code}' \
    -X POST -H 'content-type: application/json' --data-binary @- "$API_URL/auth/setup" 2>/dev/null)
  case $code in
    409) return 0 ;;
    000 | "") return 2 ;;
    *) return 1 ;;
  esac
}

# curl arguments that pin the backend's public key, in REPLY_ARGS, so the
# password only goes to the certificate whose fingerprint the summary shows.
# Needs openssl; without it the local connection stays plain -k.
REPLY_ARGS=()
pin_args() {
  REPLY_ARGS=()
  if [[ -z $CERT_FINGERPRINT ]] || ! command -v openssl >/dev/null 2>&1; then
    echo "Not pinning the certificate (no fingerprint or no openssl); localhost with -k"
    return 0
  fi
  local pem fp key
  pem=$(openssl s_client -connect "127.0.0.1:$BACKEND_PORT" -servername localhost </dev/null 2>/dev/null |
    openssl x509 2>/dev/null)
  fp=$(openssl x509 -noout -fingerprint -sha256 <<<"$pem" 2>/dev/null)
  fp=${fp#*=}
  if [[ ${fp^^} != "$CERT_FINGERPRINT" ]]; then
    STEP_ERROR="The backend on port $BACKEND_PORT serves a certificate with another fingerprint than $DAEMON_BIN ${FINGERPRINT_ARGS[*]} prints"
    return 1
  fi
  key=$(openssl x509 -noout -pubkey <<<"$pem" | openssl pkey -pubin -outform der 2>/dev/null |
    openssl dgst -sha256 -binary | base64)
  [[ -n $key ]] || return 0
  REPLY_ARGS=(--pinnedpubkey "sha256//$key")
  echo "Pinned the certificate's public key for the setup request"
}

# Only for REEFRAME_ADMIN_USER / REEFRAME_ADMIN_PASSWORD: create the admin
# with the setup token, which uses it up.
create_admin() {
  if ((ADMIN_SKIP)); then
    echo "An admin already exists; not creating one"
    ADMIN_RESULT="existing"
    return 0
  fi
  local user pass token code out="$WORKDIR/setup.json" msg
  local -a pin=()
  if [[ $API_URL == https://* ]]; then
    pin_args || return
    pin=("${REPLY_ARGS[@]}")
  fi
  json_escape "$ADMIN_USER"
  user=$REPLY
  json_escape "$ADMIN_PASSWORD"
  pass=$REPLY
  json_escape "$SETUP_TOKEN"
  token=$REPLY
  code=$(printf '{"username":"%s","password":"%s","setup_token":"%s"}' "$user" "$pass" "$token" |
    api_curl "${pin[@]}" -sS -m 30 -o "$out" -w '%{http_code}' -X POST \
      -H 'content-type: application/json' --data-binary @- "$API_URL/auth/setup")
  case $code in
    200 | 201)
      echo "Created admin '$ADMIN_USER' with the setup token"
      ADMIN_RESULT="created"
      SETUP_TOKEN=""
      ;;
    409)
      echo "Users already exist, so no admin was created"
      ADMIN_RESULT="existing"
      ;;
    401 | 403)
      msg=$(head -c 300 "$out" 2>/dev/null)
      echo "POST /auth/setup answered HTTP $code: $msg"
      if [[ -z $SETUP_TOKEN ]]; then
        STEP_ERROR="Creating the admin needs the setup token, which was not in $SETUP_TOKEN_FILE (HTTP $code)"
      else
        STEP_ERROR="The backend refused the setup token from $SETUP_TOKEN_FILE (HTTP $code)"
      fi
      rm -f -- "$out"
      return 1
      ;;
    *)
      msg=$(head -c 300 "$out" 2>/dev/null)
      echo "POST /auth/setup answered HTTP $code: $msg"
      STEP_ERROR="Creating the admin failed (HTTP $code): $msg"
      rm -f -- "$out"
      return 1
      ;;
  esac
  # The response carries access tokens; do not keep it.
  rm -f -- "$out"
}

# The certificate fingerprint in CERT_FINGERPRINT: from the daemon's CLI,
# else from the certificate the local backend serves (needs openssl).
read_fingerprint() {
  local out="" re='([0-9A-F]{2}:){31}[0-9A-F]{2}'
  CERT_FINGERPRINT=""
  if ((USE_DOCKER)); then
    out=$(as_root timeout 20 docker exec "$DOCKER_CONTAINER" "$DAEMON_BIN" "${FINGERPRINT_ARGS[@]}" 2>&1)
  elif command -v runuser >/dev/null 2>&1; then
    # Same settings as reeframe.service: the env file, the data dir as the
    # working directory (data_dir defaults to it), as the service user.
    out=$(as_root bash -c 'cd "$2" || exit 1; set -a; [ -r "$1" ] && . "$1"; set +a; shift 2
      exec timeout 20 runuser -u reeframe -- "$@"' \
      sh "$ENV_FILE" "$DATA_DIR" "$DAEMON_BIN" "${FINGERPRINT_ARGS[@]}" 2>&1)
  fi
  [[ $out =~ $re ]] && CERT_FINGERPRINT=${BASH_REMATCH[0]}
  if [[ -n $CERT_FINGERPRINT ]]; then
    echo "Fingerprint from $DAEMON_BIN ${FINGERPRINT_ARGS[*]}: $CERT_FINGERPRINT"
    return 0
  fi
  echo "$DAEMON_BIN ${FINGERPRINT_ARGS[*]} gave no fingerprint: $(head -c 300 <<<"$out")"
  command -v openssl >/dev/null 2>&1 || return 1
  out=$(openssl s_client -connect "127.0.0.1:$BACKEND_PORT" -servername localhost </dev/null 2>/dev/null |
    openssl x509 -noout -fingerprint -sha256 2>/dev/null)
  out=${out^^}
  [[ $out =~ $re ]] || return 1
  CERT_FINGERPRINT=${BASH_REMATCH[0]}
  echo "Fingerprint of the served certificate: $CERT_FINGERPRINT"
}

# The log ends up world readable, so make sure the setup token is not in it.
# Backend 0.4.0 prints only the token's path, but a backend or a unit that
# prints the token itself would put it in apt's or the daemon's output here.
redact_log() {
  [[ -n $SETUP_TOKEN && -n $LOG_FILE && -w $LOG_FILE ]] || return 0
  local tmp
  tmp=$(mktemp "$WORKDIR/log.XXXXXX") || return 0
  awk -v t="$SETUP_TOKEN" '{
    while ((i = index($0, t)) > 0) $0 = substr($0, 1, i - 1) "(setup token, not logged)" substr($0, i + length(t))
    print
  }' "$LOG_FILE" >"$tmp" && cat "$tmp" >"$LOG_FILE"
  rm -f -- "$tmp"
}

# Wait for the setup token the backend writes on its first start, into
# SETUP_TOKEN. The token is never written to the log.
read_setup_token() {
  local waited=0 token
  SETUP_TOKEN=""
  while ((waited < SETUP_TOKEN_WAIT)); do
    token=$(as_root cat -- "$SETUP_TOKEN_FILE" 2>/dev/null) || token=""
    token=${token//[[:space:]]/}
    if [[ $token =~ ^[A-Za-z0-9._~+/=-]{8,512}$ ]]; then
      SETUP_TOKEN=$token
      redact_log
      echo "Read the setup token from $SETUP_TOKEN_FILE (${#token} characters, not logged)"
      return 0
    fi
    # The admin may have been created meanwhile, which deletes the token.
    admin_probe && return 2
    sleep 1
    waited=$((waited + 1))
  done
  return 1
}

# What the summary needs for the first sign-in: the certificate fingerprint
# and, while no admin exists, the setup token.
read_first_run() {
  if [[ $API_URL != https://* ]]; then
    echo "The backend answers on $API_URL; this version has no built-in HTTPS or setup token"
    return 0
  fi
  read_fingerprint ||
    step_warn "Could not read the certificate fingerprint. Show it with: $DAEMON_BIN ${FINGERPRINT_ARGS[*]}"
  if ((ADMIN_SKIP)); then
    echo "An admin already exists, so there is no setup token"
    return 0
  fi
  read_setup_token
  case $? in
    0) ;;
    2)
      echo "An admin was created meanwhile; no setup token is left"
      ADMIN_SKIP=1
      ;;
    *) step_warn "No setup token in $SETUP_TOKEN_FILE after ${SETUP_TOKEN_WAIT}s. Read it later with: sudo cat $SETUP_TOKEN_FILE" ;;
  esac
  return 0
}

write_frontend_defaults() {
  printf '{"sites":[{"name":"This computer","url":"%s"}]}' "$API_URL" |
    as_root sh -c 'umask 022; install -d -m 0755 "$1" && cat >"$2.tmp" && chmod 0644 "$2.tmp" && mv -f "$2.tmp" "$2"' \
      sh "$ETC_DIR" "$FRONTEND_DEFAULTS" || {
    STEP_ERROR="Could not write $FRONTEND_DEFAULTS"
    return 1
  }
  echo "Wrote $FRONTEND_DEFAULTS"
}

install_frontend() {
  if [[ -n $FRONTEND_OLD ]] && dpkg --compare-versions "$FRONTEND_OLD" gt "$FRONTEND_VERSION"; then
    step_warn "Desktop app $FRONTEND_OLD is newer than $FRONTEND_VERSION; left as it is"
  elif [[ $FRONTEND_OLD == "$FRONTEND_VERSION" ]]; then
    echo "Desktop app $FRONTEND_VERSION is already installed"
  else
    apt_get install "$WORKDIR/frontend/$FRONTEND_PKG" || return
  fi
  if ! command -v reeframe >/dev/null 2>&1; then
    STEP_ERROR="The desktop app installed, but the 'reeframe' command is missing"
    return 1
  fi
  local bin=/opt/reeframe/bin/reeframe-fe missing
  if [[ -x $bin ]] && command -v ldd >/dev/null 2>&1; then
    missing=$(ldd "$bin" 2>/dev/null | awk '/not found/ { print $1 }' | tr '\n' ' ')
    if [[ -n $missing ]]; then
      echo "Unresolved libraries: $missing"
      step_warn "The desktop app is missing libraries: $missing"
    fi
  fi
}

install_main() {
  local backend_title="Installing backend $BACKEND_VERSION"

  ui_section "Checking"
  if ((USE_DOCKER)); then STEP_TOTAL=12; else STEP_TOTAL=13; fi
  # --no-desktop drops the desktop download, defaults and install steps.
  ((NO_DESKTOP)) && STEP_TOTAL=$((STEP_TOTAL - 3))
  run_step "Checking the system" check_system || return
  run_step "Checking required tools" check_tools || return

  if admin_probe; then
    ADMIN_SKIP=1
    ADMIN_USER="(existing)"
    ui_section "Administrator account"
    ui_note "The backend already has an admin account, so none is created."
  else
    ask_admin
  fi
  # The installer creates the admin only with REEFRAME_ADMIN_PASSWORD.
  local admin_step=0
  ((!ADMIN_SKIP)) && [[ -n $ADMIN_PASSWORD ]] && admin_step=1 STEP_TOTAL=$((STEP_TOTAL + 1))
  get_root

  ui_section "Installing"
  run_step "Checking the current installation" check_current || return
  if ((USE_DOCKER)); then
    docker_image
    run_step "Downloading backend image" pull_image || return
  else
    run_step --progress "Downloading backend $BACKEND_VERSION" \
      fetch_package backend "$BACKEND_REPO" "$BACKEND_VERSION" "$BACKEND_PKG" || return
  fi
  if ((!NO_DESKTOP)); then
    run_step --progress "Downloading desktop app $FRONTEND_VERSION" \
      fetch_package frontend "$FRONTEND_REPO" "$FRONTEND_VERSION" "$FRONTEND_PKG" || return
  fi
  run_step "Verifying checksums" verify_packages || return
  run_step "Updating package lists" update_package_lists || return
  run_step "Writing secrets to $ENV_FILE" write_secrets || return
  if ((USE_DOCKER)); then
    run_step "Starting the backend container" start_container || return
  else
    if [[ $BACKEND_OLD == "$BACKEND_VERSION" ]]; then
      backend_title="Backend $BACKEND_VERSION is already installed"
    elif [[ -n $BACKEND_OLD ]]; then
      backend_title="Upgrading backend $BACKEND_OLD to $BACKEND_VERSION"
    fi
    run_step "$backend_title" install_backend || return
    run_step "Starting reeframe.service" start_service || return
  fi
  run_step "Reading the certificate fingerprint and setup token" read_first_run || return
  if ((admin_step)); then
    run_step "Creating admin account" create_admin || return
  fi
  if ((NO_DESKTOP)); then
    log "--no-desktop: skipping the desktop app${FRONTEND_OLD:+ (installed $FRONTEND_OLD is left as it is)}"
    return 0
  fi
  run_step "Writing desktop app defaults" write_frontend_defaults || return
  local frontend_title="Installing desktop app $FRONTEND_VERSION"
  if [[ $FRONTEND_OLD == "$FRONTEND_VERSION" ]]; then
    frontend_title="Desktop app $FRONTEND_VERSION is already installed"
  elif [[ -n $FRONTEND_OLD ]]; then
    frontend_title="Upgrading desktop app $FRONTEND_OLD to $FRONTEND_VERSION"
  fi
  run_step "$frontend_title" install_frontend || return
}

# ---------------------------------------------------------------------------
# Uninstall and purge
# ---------------------------------------------------------------------------

confirm_purge() {
  ui_section "Delete all data"
  ui_warn "--purge deletes $DATA_DIR (database and recordings) and $ETC_DIR (secrets and settings)."
  if [[ ${REEFRAME_CONFIRM_PURGE:-} == yes ]]; then
    ui_note "Confirmed by REEFRAME_CONFIRM_PURGE=yes."
    return 0
  fi
  if ! have_tty; then
    ui_error "No terminal to confirm on. Set REEFRAME_CONFIRM_PURGE=yes to purge without asking."
    exit 1
  fi
  prompt_line "Type 'delete' to confirm"
  if [[ $REPLY != delete ]]; then
    ui_note "Not confirmed. Nothing was changed."
    exit 1
  fi
  log "Purge confirmed"
}

remove_container() {
  if ! command -v docker >/dev/null 2>&1; then
    echo "Docker is not installed; no container to remove"
    return 0
  fi
  our_container
  case $? in
    0)
      as_root docker rm -f "$DOCKER_CONTAINER" || {
        STEP_ERROR="Could not remove the container '$DOCKER_CONTAINER'"
        return 1
      }
      echo "Removed container $DOCKER_CONTAINER"
      REMOVED+=("backend container")
      ;;
    2) step_warn "Left the container '$DOCKER_CONTAINER' alone; this installer did not create it" ;;
    *) echo "No backend container" ;;
  esac
}

remove_packages() {
  local -a pkgs=()
  installed_version reeframe-backend
  [[ -n $REPLY ]] && pkgs+=(reeframe-backend)
  installed_version reeframe-frontend
  [[ -n $REPLY ]] && pkgs+=(reeframe-frontend)
  if ((${#pkgs[@]} == 0)); then
    echo "No Reeframe packages installed"
    return 0
  fi
  # remove, not purge: the backend's purge script would delete the data.
  apt_get remove "${pkgs[@]}" || {
    STEP_ERROR="apt-get remove ${pkgs[*]} failed"
    return 1
  }
  local p
  for p in "${pkgs[@]}"; do
    case $p in
      reeframe-backend) REMOVED+=("backend package") ;;
      reeframe-frontend) REMOVED+=("desktop app") ;;
    esac
  done
}

delete_data() {
  local -a rc=()
  local p
  for p in reeframe-backend reeframe-frontend; do
    if [[ $(dpkg-query -W -f='${db:Status-Status}' "$p" 2>/dev/null) == config-files ]]; then
      rc+=("$p")
    fi
  done
  ((${#rc[@]})) && apt_get purge "${rc[@]}"
  as_root rm -rf -- "$DATA_DIR" "$ETC_DIR" || {
    STEP_ERROR="Could not delete $DATA_DIR and $ETC_DIR"
    return 1
  }
  REMOVED+=("$DATA_DIR" "$ETC_DIR")
  echo "Deleted $DATA_DIR and $ETC_DIR"
}

uninstall_main() {
  if [[ $MODE == purge ]]; then STEP_TOTAL=3; else STEP_TOTAL=2; fi
  [[ $MODE == purge ]] && confirm_purge
  get_root
  ui_section "Removing"
  run_step "Removing the backend container" remove_container || return
  run_step "Removing packages" remove_packages || return
  if [[ $MODE == purge ]]; then
    run_step "Deleting data and settings" delete_data || return
  fi
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

local_ip() {
  REPLY=""
  local ips=""
  if command -v hostname >/dev/null 2>&1; then
    ips=$(hostname -I 2>/dev/null) || ips=""
  fi
  if [[ -z ${ips// /} ]] && command -v ip >/dev/null 2>&1; then
    ips=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{ for (i = 1; i < NF; i++) if ($i == "src") print $(i + 1) }')
  fi
  ips=${ips# }
  REPLY=${ips%% *}
}

show_summary() {
  now_us
  fmt_duration $((NOW_US - RUN_START))
  local took=$REPLY title color=$C_GREEN
  local -a rows=()

  if [[ $MODE != install ]]; then
    local removed="nothing; Reeframe was not installed"
    if ((${#REMOVED[@]})); then
      printf -v removed '%s, ' "${REMOVED[@]}"
      removed=${removed%, }
    fi
    if [[ $MODE == purge ]]; then
      title="Reeframe is removed, data deleted"
      rows+=($'Removed\t'"$removed")
    else
      title="Reeframe is removed"
      rows+=($'Removed\t'"$removed")
      rows+=($'Kept\t'"$DATA_DIR (database, recordings)")
      rows+=($'\t'"$ETC_DIR (secrets, settings)")
      rows+=($'\t'"Delete them with: bash install.sh --purge")
    fi
    rows+=($'Log file\t'"$LOG_DEST")
    ((${#ALL_WARNINGS[@]})) && color=$C_YELLOW
    ui_box "$color" "$title" "${rows[@]}"
    printf '\n'
    return
  fi

  local scheme=${API_URL%%://*}
  rows+=($'Address\t'"$API_URL")
  local_ip
  local lan_url="$scheme://<this machine's address>:$BACKEND_PORT"
  if [[ -n $REPLY ]]; then
    lan_url="$scheme://$REPLY:$BACKEND_PORT"
    rows+=($'\t'"$lan_url (local network)")
  fi
  if [[ -n $CERT_FINGERPRINT ]]; then
    # 95 characters: two rows of 16 pairs keep the box narrow.
    rows+=($'Fingerprint\t'"${CERT_FINGERPRINT:0:47}")
    rows+=($'\t'"${CERT_FINGERPRINT:48}")
  fi
  [[ -n $SETUP_TOKEN ]] && rows+=($'Setup token\t'"$SETUP_TOKEN")
  case $ADMIN_RESULT in
    created) rows+=($'Admin\t'"$ADMIN_USER") ;;
    existing) rows+=($'Admin\t'"an admin already existed; sign in with it") ;;
    *)
      if ((ADMIN_SKIP)); then
        rows+=($'Admin\t'"an admin already exists; sign in with it")
      elif [[ -n $SETUP_TOKEN ]]; then
        rows+=($'Admin\t'"create it in the app with the setup token")
      else
        rows+=($'Admin\t'"create it in the app when it first connects")
      fi
      ;;
  esac
  if ((NO_DESKTOP)); then
    rows+=($'Connect\t'"From another PC, open the Reeframe app and")
    rows+=($'\t'"add this site: $lan_url")
  else
    rows+=($'Open app\t'"Start \"Reeframe\" from your applications menu,")
    rows+=($'\t'"or run: reeframe")
  fi
  if ((DEMO)); then
    rows+=($'Service\t'"systemctl status reeframe")
  elif ((USE_DOCKER)); then
    rows+=($'Service\t'"docker logs $DOCKER_CONTAINER")
  else
    rows+=($'Service\t'"systemctl status reeframe")
  fi
  rows+=($'Secrets\t'"$ENV_FILE (keep a backup)")
  rows+=($'Log file\t'"$LOG_DEST")
  rows+=($'Took\t'"$took")

  title="Reeframe $REEFRAME_VERSION is ready"
  if ((${#ALL_WARNINGS[@]})); then
    title+=", with warnings"
    color=$C_YELLOW
  fi
  ui_box "$color" "$title" "${rows[@]}"
  if [[ -n $CERT_FINGERPRINT || -n $SETUP_TOKEN ]]; then
    printf '\n'
    [[ -n $CERT_FINGERPRINT ]] &&
      ui_note "Compare this fingerprint with the one the Reeframe app shows when it first connects to this site. Accept only if they match."
    [[ -n $SETUP_TOKEN ]] &&
      ui_note "The app's first-run page asks for the setup token. It works once, to create the admin account."
  fi
  if ((DEMO)); then
    printf '\n  %sThis was a demo. Nothing was downloaded, installed or changed.%s\n\n' "$C_YELLOW" "$C_RESET"
  else
    printf '\n'
  fi
}

show_failure() {
  local -a rows=()
  rows+=($'Failed at\t'"step $STEP_N of $STEP_TOTAL: $STEP_TITLE")
  rows+=($'Reason\t'"$STEP_ERROR")
  rows+=($'Log file\t'"$LOG_DEST")
  rows+=("")
  rows+=("Fix the problem above and run the installer again.")
  ui_box "$C_RED" "Installation failed" "${rows[@]}"
  ((DEMO)) && printf '\n  %sThis was a demo. Nothing was changed.%s\n' "$C_YELLOW" "$C_RESET"
  printf '\n'
}

# ---------------------------------------------------------------------------
# Command line
# ---------------------------------------------------------------------------

# True when version $1 is lower than version $2.
# --docker is available once DOCKER_PUBLISHED is 1.
# REEFRAME_TEST_ALLOW_DOCKER=1 skips this check, for the end-to-end tests.
docker_gate() {
  ((USE_DOCKER)) && [[ $MODE == install ]] && ((!DEMO)) || return 0
  [[ ${REEFRAME_TEST_ALLOW_DOCKER:-} == 1 ]] && {
    log "REEFRAME_TEST_ALLOW_DOCKER=1: Docker version check skipped"
    return 0
  }
  ((DOCKER_PUBLISHED)) && return 0
  log "--docker refused: no Docker image is published for backend $BACKEND_VERSION"
  ui_error "The Docker install is not available yet: there is no Docker image for backend $BACKEND_VERSION."
  if is_debian12; then
    ui_note "Debian 12 can only use the Docker install. Until the image is published, use Ubuntu 24.04 for this release."
  else
    ui_note "For now, install the packages: run the installer without --docker."
  fi
  exit 2
}

is_debian12() {
  read_os_release
  [[ ${OS_ID:-}:${OS_VERSION:-} == debian:12 ]]
}

# The backend package needs glibc 2.38 (from the reeflow SDK), and Debian 12
# has 2.36, so Debian 12 gets the backend only through --docker.
debian12_gate() {
  ((!USE_DOCKER)) && [[ $MODE == install ]] && ((!DEMO)) || return 0
  is_debian12 || return 0
  log "native install refused on Debian 12: the backend package needs glibc 2.38"
  ui_error "The Reeframe backend package needs glibc 2.38 or newer. Debian 12 has glibc 2.36, so the package cannot run here."
  if ((DOCKER_PUBLISHED)); then
    ui_note "On Debian 12, run the backend in Docker instead: install.sh --docker"
  else
    ui_note "On Debian 12, run the backend in Docker instead: install.sh --docker (once its Docker image is published)."
  fi
  ui_note "curl -fsSL $INSTALL_URL | bash -s -- --docker"
  ui_note "Ubuntu 24.04 runs the package directly."
  exit 2
}

usage() {
  local docker_note="(the backend $BACKEND_VERSION image)"
  ((DOCKER_PUBLISHED)) || docker_note="(not available until the
                    backend $BACKEND_VERSION image is published)"
  cat <<EOF
Reeframe installer $INSTALLER_VERSION (Reeframe $REEFRAME_VERSION)

Usage:
  curl -fsSL $INSTALL_URL | bash
  curl -fsSL .../install.sh | bash -s -- [options]
  bash install.sh [options]

This is the installer of Reeframe $REEFRAME_VERSION. The address above always
gives the latest release; to install this one again later, use
$RELEASE_URL/download/v$REEFRAME_VERSION/install.sh

Installs or upgrades the backend (reeframe.service) and the desktop app.
Supported: Ubuntu 24.04 on x86_64, and Debian 12 on x86_64 with --docker
(the backend package needs glibc 2.38). Run it again to upgrade; secrets
and data are kept.

Options:
  --docker          Run the backend in Docker $docker_note
  --no-desktop      Install only the backend, without the desktop app
  --uninstall       Remove the backend and the desktop app, keep data
  --purge           Also delete $DATA_DIR and $ETC_DIR (asks first)
  --plain           No colours, animation or cursor movement
  --demo            Walk through the installer without changing anything
  --demo-fail N     With --demo, make step N fail to show the error view
  -h, --help        Show this help
  --version         Show the installer version

Environment:
  REEFRAME_ADMIN_USER, REEFRAME_ADMIN_PASSWORD
                    Create this admin account with the setup token,
                    instead of leaving it to the app
  REEFRAME_CONFIRM_PURGE=yes
                    Confirm --purge without asking
  NO_COLOR          Same as --plain when set
  REEFRAME_LOG      Log file path (default $INSTALL_LOG)

Testing:
  REEFRAME_PACKAGES_DIR
                    Take the .deb files and SHA256SUMS* from this folder
                    instead of GitHub Releases
  REEFRAME_TEST_ALLOW_DOCKER=1
                    Allow --docker before its image is published
  REEFRAME_DOCKER_IMAGE
                    Use this image with --docker instead of the pinned one
  REEFRAME_DEMO_URL With --demo, really download this URL in the first
                    download step (to a temp dir, deleted on exit)
EOF
}

parse_args() {
  while (($#)); do
    case $1 in
      --docker) USE_DOCKER=1 ;;
      --no-desktop) NO_DESKTOP=1 ;;
      --uninstall) MODE="uninstall" ;;
      --purge) MODE="purge" ;;
      --demo) DEMO=1 ;;
      --plain) PLAIN=1 ;;
      --demo-fail)
        [[ ${2:-} =~ ^[0-9]+$ ]] || { echo "--demo-fail needs a step number" >&2; exit 2; }
        DEMO_FAIL=$2
        shift
        ;;
      --demo-fail=*)
        DEMO_FAIL=${1#*=}
        [[ $DEMO_FAIL =~ ^[0-9]+$ ]] || { echo "--demo-fail needs a step number" >&2; exit 2; }
        ;;
      -h | --help) usage; exit 0 ;;
      --version) echo "$INSTALLER_VERSION"; exit 0 ;;
      *) echo "Unknown option: $1 (see --help)" >&2; exit 2 ;;
    esac
    shift
  done
  if ((DEMO)) && [[ $MODE != install ]]; then
    echo "--demo only shows the install." >&2
    exit 2
  fi
}

main() {
  if ((BASH_VERSINFO[0] < 5)); then
    echo "This installer needs bash 5 or newer (found $BASH_VERSION)." >&2
    exit 1
  fi
  parse_args "$@"

  ui_init
  init_log
  WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/reeframe-install.XXXXXX") || exit 1
  trap cleanup EXIT
  trap 'on_signal INT 130' INT
  trap 'on_signal TERM 143' TERM
  trap 'on_signal HUP 129' HUP

  now_us
  RUN_START=$NOW_US
  ui_banner
  docker_gate
  debian12_gate
  if ((DEMO)); then
    if ((PLAIN)); then
      printf 'Log file: %s\n' "$LOG_FILE"
    else
      printf '    %sLog file: %s%s\n' "$C_DIM" "$LOG_FILE" "$C_RESET"
    fi
  fi

  local ok=0
  if ((DEMO)); then
    demo_main && ok=1
  elif [[ $MODE == install ]]; then
    install_main && ok=1
  else
    uninstall_main && ok=1
  fi
  if ((!ok)); then
    show_failure
    exit 1
  fi
  show_summary
}

main "$@"
