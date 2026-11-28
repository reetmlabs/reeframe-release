#!/usr/bin/env bash
#
# Reeframe installer: backend service and desktop app.
#
#   curl -fsSL https://raw.githubusercontent.com/reetmlabs/reeframe-release/main/install.sh | bash
#
# Run with --help for options. This build contains the installer interface
# only; use --demo to see it without changing anything on the system.

# Stop early with a clear message when started by sh/dash instead of bash.
if [ -z "${BASH_VERSION:-}" ]; then
  echo "This installer needs bash. Run it as: curl -fsSL <url> | bash" >&2
  exit 1
fi

set -uo pipefail

# ---------------------------------------------------------------------------
# Pinned versions
# ---------------------------------------------------------------------------
INSTALLER_VERSION="0.1.0"
REEFRAME_VERSION="0.1.0"
BACKEND_VERSION="$REEFRAME_VERSION"
FRONTEND_VERSION="$REEFRAME_VERSION"
BACKEND_PORT=8080

# ---------------------------------------------------------------------------
# Runtime state
# ---------------------------------------------------------------------------
DEMO=0
PLAIN=0
DEMO_FAIL=0
LOG_FILE=""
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

C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW="" C_BLUE="" C_CYAN=""
CUR_HIDE="" CUR_SHOW="" EL="" CUU1=""
GRADIENT=()
ICON_RUN="" ICON_OK="" ICON_WARN="" ICON_FAIL=""
MASK="*"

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
  MASK="•"

  if tput sgr0 >/dev/null 2>&1; then
    C_RESET=$(tput sgr0)
    C_BOLD=$(tput bold)
    C_DIM=$(tput dim 2>/dev/null || true)
    C_RED=$(tput setaf 1)
    C_GREEN=$(tput setaf 2)
    C_YELLOW=$(tput setaf 3)
    C_BLUE=$(tput setaf 4)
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
    C_RED=$'\e[31m' C_GREEN=$'\e[32m' C_YELLOW=$'\e[33m' C_BLUE=$'\e[34m' C_CYAN=$'\e[36m'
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
    [[ -n $LOG_FILE ]] && printf '  Log file: %s\n\n' "$LOG_FILE" >&3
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
  for text in "${texts[@]}"; do log "  $text"; done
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

# Read a secret, echoing a mask character per key, in REPLY.
prompt_masked() {
  local c s=""
  prompt_label "$1"
  printf '%s' "$REPLY" >/dev/tty
  TTY_SAVED=$(stty -g </dev/tty 2>/dev/null || true)
  stty -echo -icanon min 1 time 0 </dev/tty 2>/dev/null
  while IFS= read -r -n 1 c </dev/tty; do
    case $c in
      '') break ;;
      $'\x7f' | $'\b')
        if [[ -n $s ]]; then
          s=${s%?}
          printf '\b \b' >/dev/tty
        fi
        ;;
      $'\e') read -r -n 2 -t 0.01 _ </dev/tty ;;
      [[:cntrl:]]) ;;
      *)
        s+=$c
        printf '%s' "$MASK" >/dev/tty
        ;;
    esac
  done
  if [[ -n $TTY_SAVED ]]; then
    stty "$TTY_SAVED" </dev/tty 2>/dev/null
    TTY_SAVED=""
  fi
  printf '\n' >/dev/tty
  REPLY=$s
}

# Ask for the admin account, or take it from REEFRAME_ADMIN_USER and
# REEFRAME_ADMIN_PASSWORD. Sets ADMIN_USER and ADMIN_PASSWORD.
ask_admin() {
  ui_section "Administrator account"

  if [[ -n ${REEFRAME_ADMIN_PASSWORD:-} ]]; then
    ADMIN_USER=${REEFRAME_ADMIN_USER:-admin}
    if ((${#REEFRAME_ADMIN_PASSWORD} < 8)); then
      ui_error "REEFRAME_ADMIN_PASSWORD must be at least 8 characters."
      exit 1
    fi
    ADMIN_PASSWORD=$REEFRAME_ADMIN_PASSWORD
    ui_note "Using the account from REEFRAME_ADMIN_USER / REEFRAME_ADMIN_PASSWORD ($ADMIN_USER)."
    return
  fi

  if ! have_tty; then
    if ((DEMO)); then
      ADMIN_USER=${REEFRAME_ADMIN_USER:-admin}
      ADMIN_PASSWORD="demo-password"
      ui_note "No terminal to ask on; the demo continues with user '$ADMIN_USER'."
      return
    fi
    ui_error "No terminal to ask for the admin password. Set REEFRAME_ADMIN_USER and REEFRAME_ADMIN_PASSWORD."
    exit 1
  fi

  ui_note "This account signs in to Reeframe. The password needs at least 8 characters."
  printf '\n' >/dev/tty

  while :; do
    prompt_line "Username" "${REEFRAME_ADMIN_USER:-admin}"
    if [[ $REPLY =~ ^[A-Za-z0-9._@-]{1,64}$ ]]; then
      ADMIN_USER=$REPLY
      break
    fi
    ui_warn "Use 1 to 64 letters, digits, dots, dashes, underscores or @." >/dev/tty
  done

  local tries=0 first
  while ((tries < 3)); do
    tries=$((tries + 1))
    prompt_masked "Password"
    first=$REPLY
    if ((${#first} < 8)); then
      ui_warn "Too short: ${#first} characters, at least 8 needed." >/dev/tty
      continue
    fi
    prompt_masked "Repeat password"
    if [[ $REPLY != "$first" ]]; then
      ui_warn "The passwords do not match. Try again." >/dev/tty
      continue
    fi
    ADMIN_PASSWORD=$first
    log "Admin user: $ADMIN_USER (password not logged)"
    return
  done
  ui_error "No valid password after 3 attempts."
  exit 1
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
    *) step_warn "Found $DETECTED_OS on $DETECTED_ARCH; the installer supports Ubuntu 24.04 and Debian 12 on x86_64" ;;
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
    chunk=$((rate / 10 * (60 + RANDOM % 80) / 100))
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
  run_step "Creating admin account" demo_work 0.8 "POST http://localhost:$BACKEND_PORT/auth/setup user=$ADMIN_USER (simulated)" || return
  run_step "Installing desktop app" demo_work 2.0 "dpkg -i $frontend_pkg (simulated)" || return
  run_step "Writing desktop app defaults" demo_work 0.4 "/etc/reeframe/frontend-defaults.json (simulated)" || return
}

demo_start_service() {
  demo_work 1.8 "systemctl enable --now reeframe.service (simulated)" \
    "waiting for http://localhost:$BACKEND_PORT/health" || return
  step_warn "The backend listens on all interfaces, so other computers on your network can reach it"
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

local_ip() {
  REPLY=""
  command -v hostname >/dev/null 2>&1 || return 0
  local ips
  ips=$(hostname -I 2>/dev/null) || return 0
  REPLY=${ips%% *}
}

show_summary() {
  now_us
  fmt_duration $((NOW_US - RUN_START))
  local took=$REPLY
  local -a rows=()
  rows+=($'Address\t'"http://localhost:$BACKEND_PORT")
  local_ip
  [[ -n $REPLY ]] && rows+=($'\t'"http://$REPLY:$BACKEND_PORT (local network)")
  rows+=($'Admin\t'"$ADMIN_USER")
  rows+=($'Open app\t'"Start \"Reeframe\" from your applications menu")
  rows+=($'Service\t'"systemctl status reeframe")
  rows+=($'Log file\t'"$LOG_FILE")
  rows+=($'Took\t'"$took")

  if ((${#ALL_WARNINGS[@]})); then
    ui_box "$C_YELLOW" "Reeframe is ready, with warnings" "${rows[@]}"
  else
    ui_box "$C_GREEN" "Reeframe is ready" "${rows[@]}"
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
  rows+=($'Log file\t'"$LOG_FILE")
  rows+=("")
  rows+=("Fix the problem above and run the installer again.")
  ui_box "$C_RED" "Installation failed" "${rows[@]}"
  ((DEMO)) && printf '\n  %sThis was a demo. Nothing was changed.%s\n' "$C_YELLOW" "$C_RESET"
  printf '\n'
}

# ---------------------------------------------------------------------------
# Command line
# ---------------------------------------------------------------------------

usage() {
  cat <<EOF
Reeframe installer $INSTALLER_VERSION (Reeframe $REEFRAME_VERSION)

Usage:
  curl -fsSL https://raw.githubusercontent.com/reetmlabs/reeframe-release/main/install.sh | bash
  bash install.sh [options]

Options:
  --demo            Walk through the installer without changing anything
  --demo-fail N     With --demo, make step N fail to show the error view
  --plain           No colours, animation or cursor movement
  -h, --help        Show this help
  --version         Show the installer version

Environment:
  REEFRAME_ADMIN_USER, REEFRAME_ADMIN_PASSWORD
                    Admin account to create, instead of asking
  NO_COLOR          Same as --plain when set
  REEFRAME_LOG      Log file path
  REEFRAME_DEMO_URL With --demo, really download this URL in the first
                    download step (to a temp dir, deleted on exit)
EOF
}

parse_args() {
  while (($#)); do
    case $1 in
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
}

init_log() {
  if [[ -n ${REEFRAME_LOG:-} ]]; then
    LOG_FILE=$REEFRAME_LOG
  else
    LOG_FILE="${TMPDIR:-/tmp}/reeframe-install-$(date +%Y%m%d-%H%M%S).log"
  fi
  if ! : >>"$LOG_FILE" 2>/dev/null; then
    echo "Cannot write the log file $LOG_FILE" >&2
    exit 1
  fi
  log "Reeframe installer $INSTALLER_VERSION, Reeframe $REEFRAME_VERSION"
  log "Args: demo=$DEMO plain=$PLAIN demo_fail=$DEMO_FAIL"
  log "Host: $(uname -srm)"
  log "Terminal: TERM=${TERM:-unset} stdout_tty=$([[ -t 1 ]] && echo yes || echo no)"
}

main() {
  if ((BASH_VERSINFO[0] < 5)); then
    echo "This installer needs bash 5 or newer (found $BASH_VERSION)." >&2
    exit 1
  fi
  parse_args "$@"

  if ((!DEMO)); then
    echo "This build only contains the installer preview. Run it with --demo:" >&2
    echo "  bash install.sh --demo" >&2
    exit 2
  fi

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
  if ((PLAIN)); then
    printf 'Log file: %s\n' "$LOG_FILE"
  else
    printf '    %sLog file: %s%s\n' "$C_DIM" "$LOG_FILE" "$C_RESET"
  fi

  if ! demo_main; then
    show_failure
    exit 1
  fi
  show_summary
}

main "$@"
