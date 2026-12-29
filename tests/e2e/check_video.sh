#!/usr/bin/env bash
# Runs inside the test environment after install.sh: logs in, adds the RTSP
# test camera, and checks through the API and the RTSP restream that video
# frames arrive.
#
# Usage: check_video.sh <admin user> <admin password>
# Needs: curl, jq, gstreamer1.0-tools, and rtsp_test_server.py running.
set -euo pipefail

user=$1
password=$2
camera_url="rtsp://127.0.0.1:8556/test"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# HTTPS with the backend's self-signed certificate (-k on this local
# connection), or plain HTTP on backends from before built-in HTTPS.
api=""
for s in https http; do
  if curl -fsSk -o /dev/null "$s://localhost:8080/health"; then
    api="$s://localhost:8080"
    break
  fi
done
[[ -n $api ]] || fail "backend does not answer on localhost:8080"
curl() { command curl -k "$@"; }

token=$(jq -n --arg u "$user" --arg p "$password" '{username: $u, password: $p}' |
  curl -fsS -X POST "$api/auth/login" -H 'content-type: application/json' --data-binary @- |
  jq -r .access_token)
[[ -n $token && $token != null ]] || fail "login"
echo "ok: login"

auth=(-H "authorization: Bearer $token")
cam=$(jq -n --arg url "$camera_url" '{name: "E2E test camera", rtsp_url: $url, sub_rtsp_url: $url}' |
  curl -fsS -X POST "$api/cameras" "${auth[@]}" -H 'content-type: application/json' --data-binary @- |
  jq -r .id)
[[ -n $cam && $cam != null ]] || fail "create camera"
echo "ok: camera $cam created"

curl -fsS -X POST "$api/cameras/$cam/recording/start" "${auth[@]}" >/dev/null || fail "start recording"
restream=$(curl -fsS -X POST "$api/cameras/$cam/restream/start" "${auth[@]}" | jq -r .restream_url)
[[ $restream == rtsp://* || $restream == rtsps://* ]] || fail "restream url: $restream"
echo "ok: restream at $restream"

state=""
for _ in $(seq 1 30); do
  state=$(curl -fsS "$api/cameras/$cam" "${auth[@]}" | jq -c '{live, recording}')
  [[ $state == '{"live":true,"recording":true}' ]] && break
  sleep 1
done
[[ $state == '{"live":true,"recording":true}' ]] || fail "camera state $state"
echo "ok: camera live and recording"

# Decode frames from the restream. The Ubuntu package ships its own gst-libav,
# so use the same plugin path as the service.
export GST_PLUGIN_PATH=/usr/lib/reeframe/gstreamer-1.0
url=${restream/:\/\/*:8554/://127.0.0.1:8554}
# fakesink stops the pipeline (EOS) after 45 decoded frames; without
# video it never gets there and the timeout ends it.
# rtsps uses the same self-signed certificate, so skip its validation here.
tls=()
[[ $url == rtsps://* ]] && tls=(tls-validation-flags=0)
out=$(timeout 30 gst-launch-1.0 rtspsrc location="$url" protocols=tcp "${tls[@]}" \
  ! rtph264depay ! h264parse ! avdec_h264 ! fakesink num-buffers=45 2>&1) ||
  fail "no frames decoded from $url: $(tail -n 3 <<<"$out")"
grep -q 'Got EOS' <<<"$out" || fail "restream ended early: $(tail -n 3 <<<"$out")"
echo "ok: decoded 45 frames from the restream"

recordings=0
for _ in $(seq 1 40); do
  recordings=$(curl -fsS -G "$api/cameras/$cam/recordings" "${auth[@]}" \
    --data-urlencode "from=$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)" \
    --data-urlencode "to=$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)" |
    jq 'if type == "array" then length else (.items // .recordings // []) | length end')
  ((recordings > 0)) && break
  sleep 2
done
((recordings > 0)) || fail "no recordings after 80s"
echo "ok: $recordings recording(s) listed"
echo "PASS"
