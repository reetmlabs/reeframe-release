#!/usr/bin/env bash
# End-to-end release check for install.sh.
#
# Starts disposable systemd containers (Ubuntu 24.04 and Debian 12), runs the
# installer in each as a normal user with sudo, and checks: the service is
# active, login works, a test camera's video arrives through the API and the
# RTSP restream, the desktop app and its libraries resolve, a re-run keeps the
# secrets, then --uninstall and --purge. With --docker-image it also tests
# --docker in the Ubuntu container.
#
# Usage:
#   tests/e2e/run.sh [--packages DIR] [--docker-image IMAGE] [--keep]
#
#   --packages DIR       Use the .deb files and SHA256SUMS* in DIR
#                        (REEFRAME_PACKAGES_DIR). Without it the installer
#                        downloads the pinned release from GitHub.
#   --docker-image IMAGE Also test --docker with IMAGE. A local image is
#                        copied into the test container; use the pinned
#                        ghcr.io image to test the published one.
#   --keep               Leave the containers running for a closer look.
#
# Needs Docker on the host and runs privileged containers (systemd inside).
# Everything it creates is named rfr-e2e-*, and it removes only those.
# It stops when less than E2E_MIN_FREE_GB (default 30) is free.
# Most functions here run through check(), which shellcheck can't follow.
# shellcheck disable=SC2317
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
packages=""
docker_image=""
keep=0
user="admin"
password="e2e-pass-$RANDOM-$RANDOM"
results=()
failed=0

while (($#)); do
  case $1 in
    --packages) packages=$(cd "$2" && pwd); shift ;;
    --docker-image) docker_image=$2; shift ;;
    --keep) keep=1 ;;
    -h | --help) sed -n '2,25p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

avail_gb=$(df -P --block-size=1G /var/lib/docker 2>/dev/null | awk 'NR == 2 { print $4 }')
[[ -n $avail_gb ]] || avail_gb=$(df -P --block-size=1G / | awk 'NR == 2 { print $4 }')
min_gb=${E2E_MIN_FREE_GB:-30}
if ((avail_gb < min_gb)); then
  echo "Only ${avail_gb} GB free; this check needs at least ${min_gb} GB." >&2
  exit 1
fi

record() { # status name
  results+=("$1  $2")
  [[ $1 == PASS ]] || failed=1
  echo "== $1: $2"
}

check() { # name command...
  local name=$1
  shift
  if "$@"; then record PASS "$name"; else record FAIL "$name"; fi
}

in_c() { docker exec "$@"; }

cleanup() {
  ((keep)) && { echo "Kept containers: rfr-e2e-run-u rfr-e2e-run-d"; return; }
  local c
  for c in rfr-e2e-run-u rfr-e2e-run-d; do
    docker rm -f "$c" >/dev/null 2>&1
    docker volume rm "$c-docker" >/dev/null 2>&1
  done
}
trap cleanup EXIT

build_image() { # base tag
  docker build -q -t "$2" --build-arg BASE="$1" - >/dev/null <<'EOF'
ARG BASE
FROM ${BASE}
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
      systemd systemd-sysv dbus sudo curl ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && useradd -m -s /bin/bash tester \
 && echo 'tester ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/tester
STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
EOF
}

start_container() { # name image
  local -a mounts=(-v "$1-docker:/var/lib/docker")
  [[ -n $packages ]] && mounts+=(-v "$packages:/pkgs:ro")
  docker rm -f "$1" >/dev/null 2>&1
  docker run -d --name "$1" --hostname "$1" --privileged --cgroupns=private \
    --tmpfs /run --tmpfs /run/lock "${mounts[@]}" "$2" >/dev/null || return 1
  for _ in $(seq 1 30); do
    [[ $(docker exec "$1" systemctl is-system-running 2>/dev/null) =~ running|degraded ]] && break
    sleep 1
  done
  docker cp "$repo/install.sh" "$1:/home/tester/install.sh"
  docker cp "$here/check_video.sh" "$1:/root/check_video.sh"
  docker cp "$here/rtsp_test_server.py" "$1:/root/rtsp_test_server.py"
}

run_installer() { # container args...
  local c=$1
  shift
  local -a env=(-e REEFRAME_ADMIN_USER="$user" -e REEFRAME_ADMIN_PASSWORD="$password")
  [[ -n $packages ]] && env+=(-e REEFRAME_PACKAGES_DIR=/pkgs)
  [[ -n $docker_image ]] && env+=(-e REEFRAME_DOCKER_IMAGE="$docker_image")
  docker exec -u tester -w /home/tester "${env[@]}" -e REEFRAME_CONFIRM_PURGE=yes \
    "$c" bash install.sh --plain "$@" >"$logdir/$c-install$(printf '%s' "$@" | tr -c '[:lower:]' '-').log" 2>&1
}

install_test_tools() { # container
  # Test camera (openh264enc, no GPL plugins) and the client that checks it.
  in_c "$1" bash -c 'DEBIAN_FRONTEND=noninteractive apt-get install -y -q \
    python3-gi gir1.2-gst-rtsp-server-1.0 gstreamer1.0-plugins-base \
    gstreamer1.0-plugins-good gstreamer1.0-plugins-bad \
    gstreamer1.0-libav gstreamer1.0-tools jq >/tmp/test-tools.log 2>&1' &&
    in_c -d "$1" bash -c 'python3 /root/rtsp_test_server.py >/root/rtsp.log 2>&1' &&
    sleep 3
}

service_ok() {
  in_c "$1" bash -c '[ "$(stat -c %a:%U /etc/reeframe/env)" = 600:root ] &&
    grep -q "^VMS_ENCRYPTION_KEY=." /etc/reeframe/env &&
    grep -q "^VMS_AUTH__JWT_SECRET=." /etc/reeframe/env &&
    [ "$(cat /etc/reeframe/frontend-defaults.json)" = "{\"sites\":[{\"name\":\"This computer\",\"url\":\"http://localhost:8080\"}]}" ] &&
    curl -fsS localhost:8080/health/ready >/dev/null'
}

frontend_ok() {
  in_c "$1" bash -c 'command -v reeframe >/dev/null &&
    ! { for f in $(find /opt/reeframe -name "*.so*" -type f) /opt/reeframe/bin/reeframe-fe; do
          LD_LIBRARY_PATH=/opt/reeframe/lib ldd "$f"; done | grep "not found"; } &&
    { QT_QPA_PLATFORM=offscreen timeout 8 reeframe >/dev/null 2>&1; [ $? -eq 124 ]; }'
}

package_paths_ok() {
  in_c "$1" bash -c 'files=$(dpkg -L reeframe-backend) &&
    grep -qx /usr/bin/vms-daemon <<<"$files" &&
    grep -qx /usr/lib/systemd/system/reeframe.service <<<"$files"'
}

backend_only_ok() { # container log-suffix
  in_c "$1" bash -c '! dpkg -l reeframe-frontend 2>/dev/null | grep -q "^ii" &&
    [ ! -e /etc/reeframe/frontend-defaults.json ] && ! command -v reeframe >/dev/null' &&
    grep -q 'add this site: http://' "$logdir/$1-install$2.log"
}

env_hash() { in_c "$1" sha256sum /etc/reeframe/env | cut -d' ' -f1; }

gone() { in_c "$1" bash -c '[ ! -e /etc/reeframe ] && [ ! -e /var/lib/reeframe ] && ! dpkg -l | grep -q reeframe'; }

logdir=$(mktemp -d "${TMPDIR:-/tmp}/rfr-e2e-logs.XXXXXX")
echo "Logs: $logdir"

check "build test images" build_image ubuntu:24.04 rfr-e2e/ubuntu2404
check "build test images (debian)" build_image debian:12 rfr-e2e/debian12

for pair in u:rfr-e2e/ubuntu2404 d:rfr-e2e/debian12; do
  c="rfr-e2e-run-${pair%%:*}"
  name=$([[ ${pair%%:*} == u ]] && echo "Ubuntu 24.04" || echo "Debian 12")
  start_container "$c" "${pair#*:}" || { record FAIL "$name: start container"; continue; }

  check "$name: install" run_installer "$c"
  check "$name: service active" in_c "$c" systemctl is-active --quiet reeframe.service
  check "$name: /usr/bin/vms-daemon and /usr/lib/systemd unit" package_paths_ok "$c"
  check "$name: env, defaults and health" service_ok "$c"
  check "$name: desktop app and libraries" frontend_ok "$c"
  check "$name: test tools" install_test_tools "$c"
  check "$name: login, camera, restream frames, recording" \
    in_c "$c" bash /root/check_video.sh "$user" "$password"

  before=$(env_hash "$c")
  check "$name: re-run" run_installer "$c"
  check "$name: secrets unchanged after re-run" test "$before" = "$(env_hash "$c")"
  check "$name: service active after re-run" in_c "$c" systemctl is-active --quiet reeframe.service

  check "$name: uninstall" run_installer "$c" --uninstall
  check "$name: data kept after uninstall" in_c "$c" test -f /etc/reeframe/env -a -d /var/lib/reeframe/recordings
  check "$name: purge" run_installer "$c" --purge
  check "$name: nothing left after purge" gone "$c"

  check "$name: --no-desktop install" run_installer "$c" --no-desktop
  check "$name: --no-desktop service active" in_c "$c" systemctl is-active --quiet reeframe.service
  check "$name: --no-desktop has no desktop app and shows the LAN address" backend_only_ok "$c" --no-desktop
  check "$name: --no-desktop video" in_c "$c" bash /root/check_video.sh "$user" "$password"
  check "$name: --no-desktop uninstall" run_installer "$c" --uninstall
  check "$name: --no-desktop purge" run_installer "$c" --purge
  check "$name: --no-desktop nothing left" gone "$c"

  if [[ -n $docker_image && ${pair%%:*} == u ]]; then
    in_c "$c" bash -c 'DEBIAN_FRONTEND=noninteractive apt-get install -y -q docker.io >/tmp/docker.log 2>&1 &&
      systemctl stop docker docker.socket containerd &&
      mkdir -p /var/lib/docker/.containerd-root && rm -rf /var/lib/containerd &&
      mkdir /var/lib/containerd && mount --bind /var/lib/docker/.containerd-root /var/lib/containerd &&
      systemctl start containerd docker'
    if docker image inspect "$docker_image" >/dev/null 2>&1; then
      docker save "$docker_image" | in_c -i "$c" docker load >/dev/null
    fi
    check "$name: --docker install" run_installer "$c" --docker
    check "$name: --docker container on host network" \
      in_c "$c" bash -c '[ "$(docker inspect -f "{{.HostConfig.NetworkMode}}" reeframe)" = host ]'
    check "$name: --docker video" in_c "$c" bash /root/check_video.sh "$user" "$password"
    before=$(env_hash "$c")
    check "$name: --docker re-run" run_installer "$c" --docker
    check "$name: --docker secrets unchanged" test "$before" = "$(env_hash "$c")"
    check "$name: --docker uninstall" run_installer "$c" --uninstall
    check "$name: --docker container removed" \
      in_c "$c" bash -c '! docker inspect reeframe >/dev/null 2>&1'
    check "$name: --docker purge" run_installer "$c" --purge
    check "$name: --docker nothing left" gone "$c"

    check "$name: --docker --no-desktop install" run_installer "$c" --docker --no-desktop
    check "$name: --docker --no-desktop has no desktop app and shows the LAN address" \
      backend_only_ok "$c" --docker--no-desktop
    check "$name: --docker --no-desktop video" in_c "$c" bash /root/check_video.sh "$user" "$password"
    check "$name: --docker --no-desktop purge" run_installer "$c" --purge
    check "$name: --docker --no-desktop nothing left" gone "$c"
  fi
done

echo
printf '%s\n' "${results[@]}"
echo "Logs: $logdir"
exit "$failed"
