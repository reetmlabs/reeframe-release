#!/usr/bin/env bash
# End-to-end release check for install.sh.
#
# Starts disposable systemd containers (Ubuntu 24.04 and Debian 12) and runs
# the installer in each as a normal user with sudo.
#
# On Ubuntu it checks: the service is active, login works, a test camera's
# video arrives through the API and the RTSP restream, the desktop app and its
# libraries resolve, a re-run keeps the secrets, then --uninstall and --purge,
# an upgrade from the published backend 0.2.0 .deb, an upgrade from the
# previous installer release, and --no-desktop.
#
# The backend package needs glibc 2.38, so on Debian 12 (glibc 2.36) it checks
# that the package install is refused and points to --docker.
#
# With --docker-image it also tests --docker in both containers. It sets
# REEFRAME_TEST_ALLOW_DOCKER=1, so --docker is tested even while the pinned
# image is not published (DOCKER_PUBLISHED=0). The upgrade from the previous
# installer release is tested there too, and so is the container log limit,
# including a re-run over a container created without it.
#
# The previous installer release is install.sh from the newest commit whose
# REEFRAME_VERSION differs from the current one, so this needs the git
# history. It installs the backend and app it pins, from GitHub.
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
# shellcheck disable=SC2317,SC2329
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

# Upgrade test: the published 0.2.0 backend. Its release has no SHA256SUMS,
# so the checksum (from the GitHub release asset digest) is pinned here.
old_deb="reeframe-backend_0.2.0_amd64.deb"
old_url="https://github.com/reetmlabs/reeframe-backend/releases/download/v0.2.0/$old_deb"
old_sha256="01dd2951aef8f2e8552a5a9c619a317b9ed2827cbab5abc40946c7a9a4cccc52"
old_user="olduser"
old_password="old-pass-$RANDOM-$RANDOM"

pin() { sed -n "s/^$1=\"\(.*\)\"$/\1/p" "${2:-$repo/install.sh}"; }
backend_version=$(pin BACKEND_VERSION)
prev_installer=""
prev_version=""

while (($#)); do
  case $1 in
    --packages) packages=$(cd "$2" && pwd); shift ;;
    --docker-image) docker_image=$2; shift ;;
    --keep) keep=1 ;;
    -h | --help) sed -n '2,33p' "$0"; exit 0 ;;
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
  [[ $1 == PASS || $1 == SKIP ]] || failed=1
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
  [[ -n $docker_image ]] && env+=(-e REEFRAME_DOCKER_IMAGE="$docker_image" -e REEFRAME_TEST_ALLOW_DOCKER=1)
  docker exec -u tester -w /home/tester "${env[@]}" -e REEFRAME_CONFIRM_PURGE=yes \
    "$c" bash "${installer:-install.sh}" --plain "$@" >"$(install_log "$c" "$@")" 2>&1
}

# The container the installer creates keeps at most 5 log files of 10 MB
# (Docker's local log driver).
log_limit_ok() {
  [[ $(in_c "$1" docker inspect -f '{{.HostConfig.LogConfig.Type}} {{index .HostConfig.LogConfig.Config "max-size"}} {{index .HostConfig.LogConfig.Config "max-file"}}' reeframe 2>/dev/null) == "local 10m 5" ]]
}

# Recreate the container as an installer from before the log options would:
# the same installer with the options taken out and an expected log config
# no container has, so it replaces the container.
recreate_without_log_limit() {
  sed -e 's/ "\${DOCKER_LOG_OPTS\[@\]}"//' -e 's/^DOCKER_LOG_CONFIG=.*/DOCKER_LOG_CONFIG=none/' \
    "$repo/install.sh" >"$logdir/install-nolog.sh" &&
    grep -qx 'DOCKER_LOG_CONFIG=none' "$logdir/install-nolog.sh" &&
    ! grep -q 'DOCKER_LOG_OPTS\[@\]' "$logdir/install-nolog.sh" &&
    docker cp "$logdir/install-nolog.sh" "$1:/home/tester/install-nolog.sh" &&
    installer=install-nolog.sh run_installer "$1" --docker &&
    [[ $(in_c "$1" docker inspect -f '{{.HostConfig.LogConfig.Config}}' reeframe) != *max-size* ]]
}

install_test_tools() { # container
  # Test camera (openh264enc, no GPL plugins) and FFmpeg, which checks the restream.
  # apt-get update first: on Debian 12 the installer never runs it, since the
  # package install is refused there.
  in_c "$1" bash -c 'apt-get update -q >/tmp/test-tools.log 2>&1 &&
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q \
    python3-gi gir1.2-gst-rtsp-server-1.0 gstreamer1.0-plugins-base \
    gstreamer1.0-plugins-good gstreamer1.0-plugins-bad \
    gstreamer1.0-libav ffmpeg jq openssl >>/tmp/test-tools.log 2>&1' &&
    in_c -d "$1" bash -c 'python3 /root/rtsp_test_server.py >/root/rtsp.log 2>&1' &&
    sleep 3
}

service_ok() {
  in_c "$1" bash -c '[ "$(stat -c %a:%U /etc/reeframe/env)" = 600:root ] &&
    grep -q "^VMS_ENCRYPTION_KEY=." /etc/reeframe/env &&
    grep -q "^VMS_AUTH__JWT_SECRET=." /etc/reeframe/env &&
    for s in https http; do curl -fsSk -o /dev/null "$s://localhost:8080/health/ready" && break; done &&
    [ "$(cat /etc/reeframe/frontend-defaults.json)" = "{\"sites\":[{\"name\":\"This computer\",\"url\":\"$s://localhost:8080\"}]}" ]'
}

# With an HTTPS backend, the fingerprint in the summary must be the one of the
# certificate the backend serves. A plain HTTP backend has none to compare.
fingerprint_ok() { # container args...
  local log printed served
  log=$(install_log "$@")
  in_c "$1" curl -fsSk -o /dev/null https://localhost:8080/health || {
    ! grep -q Fingerprint "$log"
    return
  }
  printed=$(awk '$2 == "Fingerprint" { a = $3; getline; print a ":" $2 }' "$log")
  served=$(in_c "$1" bash -c 'openssl s_client -connect 127.0.0.1:8080 </dev/null 2>/dev/null |
    openssl x509 -noout -fingerprint -sha256 | sed "s/^[^=]*=//"')
  [[ -n $printed && $printed == "$served" ]]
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
    grep -q 'add this site: https://' "$logdir/$1-install$2.log"
}

fetch_old_deb() {
  curl -fsSL -o "$logdir/$old_deb" "$old_url" &&
    echo "$old_sha256  $logdir/$old_deb" | sha256sum -c --status
}

# Install backend 0.2.0 the way its README described: secrets in the env
# file, the .deb, then the first admin through /auth/setup.
install_old_backend() { # container
  docker cp "$logdir/$old_deb" "$1:/root/$old_deb" &&
    in_c -e OLD_USER="$old_user" -e OLD_PASSWORD="$old_password" -e DEB="/root/$old_deb" "$1" bash -c '
      install -d -m 0755 /etc/reeframe
      (umask 077
        echo "VMS_ENCRYPTION_KEY=$(head -c 32 /dev/urandom | base64)" >/etc/reeframe/env
        echo "VMS_AUTH__JWT_SECRET=$(head -c 32 /dev/urandom | base64)" >>/etc/reeframe/env)
      apt-get update -q >/tmp/old-install.log 2>&1
      DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$DEB" >>/tmp/old-install.log 2>&1 || exit 1
      [ "$(dpkg-query -W -f="\${Version}" reeframe-backend)" = 0.2.0 ] || exit 1
      for _ in $(seq 1 60); do curl -fsS localhost:8080/health >/dev/null 2>&1 && break; sleep 1; done
      code=$(curl -s -o /dev/null -w "%{http_code}" -X POST localhost:8080/auth/setup \
        -H "content-type: application/json" \
        -d "{\"username\":\"$OLD_USER\",\"password\":\"$OLD_PASSWORD\"}")
      [ "$code" = 200 ]'
}

old_admin_login() {
  in_c -e OLD_USER="$old_user" -e OLD_PASSWORD="$old_password" "$1" bash -c '
    for s in https http; do curl -fsSk -o /dev/null "$s://localhost:8080/health" && break; done
    [ "$(curl -sk -o /dev/null -w "%{http_code}" -X POST "$s://localhost:8080/auth/login" \
      -H "content-type: application/json" \
      -d "{\"username\":\"$OLD_USER\",\"password\":\"$OLD_PASSWORD\"}")" = 200 ]'
}

old_paths_gone() {
  in_c "$1" bash -c '[ ! -e /usr/local/bin/vms-daemon ] && [ ! -e /etc/systemd/system/reeframe.service ]'
}

# Debian 12's systemd names /lib/systemd/system, which is /usr/lib through
# the merged-/usr link, so compare resolved paths.
unit_from_usr_lib() {
  in_c "$1" bash -c 'unit=/usr/lib/systemd/system/reeframe.service
    systemctl is-enabled --quiet reeframe.service &&
    [ "$(readlink -f "$(systemctl show -p FragmentPath --value reeframe.service)")" = "$unit" ] &&
    [ "$(readlink -f /etc/systemd/system/multi-user.target.wants/reeframe.service)" = "$unit" ]'
}

# The previous installer release: install.sh from the newest commit whose
# REEFRAME_VERSION differs from the current one.
find_previous_installer() {
  local current ref v
  current=$(pin REEFRAME_VERSION)
  for ref in $(git -C "$repo" log --format=%H -- install.sh 2>/dev/null); do
    git -C "$repo" show "$ref:install.sh" >"$logdir/install-previous.sh" 2>/dev/null || continue
    v=$(pin REEFRAME_VERSION "$logdir/install-previous.sh")
    if [[ -n $v && $v != "$current" ]]; then
      prev_installer="$logdir/install-previous.sh"
      prev_version=$v
      return 0
    fi
  done
  return 1
}

# Runs the previous installer with its own pins: no package folder and no
# image override.
run_previous_installer() { # container args...
  local c=$1
  shift
  docker cp "$prev_installer" "$c:/home/tester/install-previous.sh" &&
    docker exec -u tester -w /home/tester \
      -e REEFRAME_ADMIN_USER="$user" -e REEFRAME_ADMIN_PASSWORD="$password" \
      -e REEFRAME_TEST_ALLOW_DOCKER=1 \
      "$c" bash install-previous.sh --plain "$@" \
      >"$logdir/$c-install-previous$(printf '%s' "$@" | tr -c '[:lower:]' '-').log" 2>&1
}

backend_package_is() { # container version
  [[ $(in_c "$1" dpkg-query -W -f='${Version}' reeframe-backend 2>/dev/null) == "$2" ]]
}

container_image_is() { # container image
  [[ $(in_c "$1" docker inspect -f '{{.Config.Image}}' reeframe 2>/dev/null) == "$2" ]]
}

admin_login() {
  in_c -e U="$user" -e P="$password" "$1" bash -c '
    for s in https http; do curl -fsSk -o /dev/null "$s://localhost:8080/health" && break; done
    [ "$(curl -sk -o /dev/null -w "%{http_code}" -X POST "$s://localhost:8080/auth/login" \
      -H "content-type: application/json" \
      -d "{\"username\":\"$U\",\"password\":\"$P\"}")" = 200 ]'
}

env_hash() { in_c "$1" sha256sum /etc/reeframe/env | cut -d' ' -f1; }

install_log() { # container args...
  local c=$1
  shift
  echo "$logdir/$c-install$(printf '%s' "$@" | tr -c '[:lower:]' '-').log"
}

# Debian 12: the package install must stop with the glibc message, before
# anything is installed.
refuses_package_install() { # container args...
  local c=$1
  shift
  ! run_installer "$c" "$@" &&
    grep -q 'needs glibc 2.38' "$(install_log "$c" "$@")" &&
    grep -q 'install.sh --docker' "$(install_log "$c" "$@")" &&
    gone "$c"
}

gone() { in_c "$1" bash -c '[ ! -e /etc/reeframe ] && [ ! -e /var/lib/reeframe ] && ! dpkg -l | grep -q reeframe'; }

logdir=$(mktemp -d "${TMPDIR:-/tmp}/rfr-e2e-logs.XXXXXX")
echo "Logs: $logdir"

check "download and verify backend $old_deb" fetch_old_deb
if find_previous_installer; then
  record PASS "previous installer release: Reeframe $prev_version (backend $(pin BACKEND_VERSION "$prev_installer"))"
else
  record SKIP "no previous installer release in the git history"
fi
check "build test images" build_image ubuntu:24.04 rfr-e2e/ubuntu2404
check "build test images (debian)" build_image debian:12 rfr-e2e/debian12

for pair in u:rfr-e2e/ubuntu2404 d:rfr-e2e/debian12; do
  c="rfr-e2e-run-${pair%%:*}"
  name=$([[ ${pair%%:*} == u ]] && echo "Ubuntu 24.04" || echo "Debian 12")
  start_container "$c" "${pair#*:}" || { record FAIL "$name: start container"; continue; }

  if [[ ${pair%%:*} == d ]]; then
    check "$name: package install refused, points to --docker" refuses_package_install "$c"
    check "$name: --no-desktop package install refused" refuses_package_install "$c" --no-desktop
  else
    check "$name: install" run_installer "$c"
    check "$name: service active" in_c "$c" systemctl is-active --quiet reeframe.service
    check "$name: /usr/bin/vms-daemon and /usr/lib/systemd unit" package_paths_ok "$c"
    check "$name: env, defaults and health" service_ok "$c"
    check "$name: desktop app and libraries" frontend_ok "$c"
    check "$name: test tools" install_test_tools "$c"
    check "$name: summary fingerprint matches the served certificate" fingerprint_ok "$c"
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

    # Upgrade from the published 0.2.0 package.
    if install_old_backend "$c"; then
      record PASS "$name: backend 0.2.0 installed with an admin and secrets"
      before=$(env_hash "$c")
      check "$name: upgrade 0.2.0 to $(sed -n 's/^BACKEND_VERSION="\(.*\)"$/\1/p' "$repo/install.sh")" \
        run_installer "$c"
      check "$name: upgrade kept the secrets" test "$before" = "$(env_hash "$c")"
      check "$name: upgrade, old admin logs in" old_admin_login "$c"
      check "$name: upgrade removed /usr/local/bin/vms-daemon and /etc/systemd unit" old_paths_gone "$c"
      check "$name: upgrade, unit enabled from /usr/lib/systemd/system" unit_from_usr_lib "$c"
      check "$name: upgrade, service active" in_c "$c" systemctl is-active --quiet reeframe.service
      check "$name: upgrade, video" in_c "$c" bash /root/check_video.sh "$old_user" "$old_password"
    else
      record SKIP "$name: backend 0.2.0 does not install here ($(in_c "$c" tail -n 3 /tmp/old-install.log 2>/dev/null | tr '\n' ' '))"
    fi
    check "$name: purge after the upgrade test" run_installer "$c" --purge
    check "$name: nothing left after the upgrade test" gone "$c"

    # Upgrade from the previous installer release.
    if [[ -n $prev_installer ]]; then
      prev_backend=$(pin BACKEND_VERSION "$prev_installer")
      check "$name: install with the Reeframe $prev_version installer" run_previous_installer "$c"
      check "$name: Reeframe $prev_version installed backend $prev_backend" backend_package_is "$c" "$prev_backend"
      check "$name: Reeframe $prev_version video" in_c "$c" bash /root/check_video.sh "$user" "$password"
      before=$(env_hash "$c")
      check "$name: upgrade Reeframe $prev_version to $(pin REEFRAME_VERSION)" run_installer "$c"
      check "$name: upgrade installed backend $backend_version" backend_package_is "$c" "$backend_version"
      check "$name: upgrade kept the secrets" test "$before" = "$(env_hash "$c")"
      check "$name: upgrade, admin logs in" admin_login "$c"
      check "$name: upgrade, service active" in_c "$c" systemctl is-active --quiet reeframe.service
      check "$name: upgrade, desktop app and libraries" frontend_ok "$c"
      check "$name: upgrade, video" in_c "$c" bash /root/check_video.sh "$user" "$password"
      check "$name: purge after the installer upgrade test" run_installer "$c" --purge
      check "$name: nothing left after the installer upgrade test" gone "$c"
    fi

    check "$name: --no-desktop install" run_installer "$c" --no-desktop
    check "$name: --no-desktop service active" in_c "$c" systemctl is-active --quiet reeframe.service
    check "$name: --no-desktop has no desktop app and shows the LAN address" backend_only_ok "$c" --no-desktop
    check "$name: --no-desktop video" in_c "$c" bash /root/check_video.sh "$user" "$password"
    check "$name: --no-desktop uninstall" run_installer "$c" --uninstall
    check "$name: --no-desktop purge" run_installer "$c" --purge
    check "$name: --no-desktop nothing left" gone "$c"
  fi

  if [[ -n $docker_image ]]; then
    if [[ ${pair%%:*} == d ]]; then
      check "$name: test tools" install_test_tools "$c"
    fi
    in_c "$c" bash -c 'apt-get update -q >/tmp/docker.log 2>&1 &&
      DEBIAN_FRONTEND=noninteractive apt-get install -y -q docker.io >>/tmp/docker.log 2>&1 &&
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
    check "$name: --docker container log limit" log_limit_ok "$c"
    check "$name: --docker fingerprint matches the served certificate" fingerprint_ok "$c" --docker
    check "$name: --docker video" in_c "$c" bash /root/check_video.sh "$user" "$password"
    before=$(env_hash "$c")
    check "$name: --docker re-run" run_installer "$c" --docker
    check "$name: --docker secrets unchanged" test "$before" = "$(env_hash "$c")"
    check "$name: --docker log limit after re-run" log_limit_ok "$c"
    # A container from before the log limit gets it on the next run.
    check "$name: --docker container without a log limit" recreate_without_log_limit "$c"
    check "$name: --docker re-run adds the log limit" run_installer "$c" --docker
    check "$name: --docker log limit after that re-run" log_limit_ok "$c"
    check "$name: --docker secrets unchanged after the log limit re-run" test "$before" = "$(env_hash "$c")"
    check "$name: --docker video after the log limit re-run" in_c "$c" bash /root/check_video.sh "$user" "$password"
    check "$name: --docker uninstall" run_installer "$c" --uninstall
    check "$name: --docker container removed" \
      in_c "$c" bash -c '! docker inspect reeframe >/dev/null 2>&1'
    check "$name: --docker purge" run_installer "$c" --purge
    check "$name: --docker nothing left" gone "$c"

    check "$name: --docker --no-desktop install" run_installer "$c" --docker --no-desktop
    check "$name: --docker --no-desktop has no desktop app and shows the LAN address" \
      backend_only_ok "$c" --docker--no-desktop
    check "$name: --docker --no-desktop log limit" log_limit_ok "$c"
    check "$name: --docker --no-desktop video" in_c "$c" bash /root/check_video.sh "$user" "$password"
    check "$name: --docker --no-desktop purge" run_installer "$c" --purge
    check "$name: --docker --no-desktop nothing left" gone "$c"

    # Upgrade from the previous installer release, which pulls its own image.
    if [[ -n $prev_installer ]]; then
      prev_image=$(pin DOCKER_IMAGE "$prev_installer")
      prev_image=${prev_image/\$BACKEND_VERSION/$(pin BACKEND_VERSION "$prev_installer")}
      check "$name: --docker install with the Reeframe $prev_version installer" run_previous_installer "$c" --docker
      check "$name: Reeframe $prev_version runs $prev_image" container_image_is "$c" "$prev_image"
      check "$name: Reeframe $prev_version --docker video" in_c "$c" bash /root/check_video.sh "$user" "$password"
      before=$(env_hash "$c")
      check "$name: --docker upgrade Reeframe $prev_version to $(pin REEFRAME_VERSION)" run_installer "$c" --docker
      check "$name: --docker upgrade runs $docker_image" container_image_is "$c" "$docker_image"
      check "$name: --docker upgrade kept the secrets" test "$before" = "$(env_hash "$c")"
      check "$name: --docker upgrade log limit" log_limit_ok "$c"
      check "$name: --docker upgrade, admin logs in" admin_login "$c"
      check "$name: --docker upgrade, video" in_c "$c" bash /root/check_video.sh "$user" "$password"
      check "$name: --docker purge after the installer upgrade test" run_installer "$c" --purge
      check "$name: --docker nothing left after the installer upgrade test" gone "$c"
    fi
  fi
done

echo
printf '%s\n' "${results[@]}"
echo "Logs: $logdir"
exit "$failed"
