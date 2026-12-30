# Local test stack

`stack.sh` builds the backend, the Coordinator and the desktop app from your
source checkouts and runs them on this machine as your own user, so you can
test them together with real cameras. It installs nothing and never uses
sudo. It has four setups:

| Setup | What runs |
| --- | --- |
| A | one backend + the desktop app |
| B | one backend + one Coordinator + the desktop app |
| C | two backends (or three) + one Coordinator + the desktop app |
| W | the browser web app: one backend with a test camera + one Coordinator + a TURN relay + Traefik, see [Setup W](#setup-w-the-web-app-with-the-coordinator-and-the-relay) |

```sh
local-stack/stack.sh up a          # or: up b, up c, up c 3, up w
local-stack/stack.sh status        # what runs, URLs, ports, PIDs, log files
local-stack/stack.sh down          # stop everything it started
```

`up` stops the previous setup first, so you can go from one setup to the next
without `down`. The data stays: backend 1 keeps its cameras and recordings
across setups, and the Coordinator keeps its users and sites from B to C.

## Commands

| Command | What it does |
| --- | --- |
| `up a\|b\|c [2\|3]\|w` | Build what is needed, start the setup, create the admin users, register and enroll the backends, start the app (W: the relay, the test camera and Traefik instead of the app) |
| `up ... --no-build` | Skip the builds and use the binaries already there |
| `up ... --no-app` | Start everything but the desktop app |
| `status` | State, PID, address and log of every process, backend health, and the sites the Coordinator sees |
| `down` | Stop what the script started. It signals only the process groups it recorded, and checks each PID's start time first. |
| `stop-backend N` / `start-backend N` | Take one backend offline and bring it back |
| `add-user NAME ROLE` | Add a test user with a random password: on backend 1 in setup A, on the Coordinator with that role on every site in B, C and W. Roles: `admin`, `auditor`, `operator`, `viewer`. |
| `check-relay` | Setup W: sign in through Traefik, fetch the ICE servers of site 1 and try each one (see below) |
| `reset` | Delete the data dir after you type `delete`. Run `down` first. |

## Where things are

Everything lives in `~/.local/share/reeframe-stack` (set
`REEFRAME_STACK_DIR` to move it):

| Path | Content |
| --- | --- |
| `passwords` | Every sign-in the script created: name, URL, user, password. Mode 600. `status` prints the path, never a password. |
| `backend-N/` | `reeframe.toml`, `env` (the backend's `VMS_ENCRYPTION_KEY` and `VMS_AUTH__JWT_SECRET`, mode 600, created once), database, `recordings/`, the API certificate in `tls/`, the setup token until the admin exists, and after enrollment `site_identity.json` |
| `coordinator/` | The Coordinator's database and its two key files (mode 600, created by the Coordinator) |
| `tls/` | A test CA and a certificate for `localhost`, used by the TLS proxy in front of the Coordinator; in setup W also `web.pem` for `app.reeframe.localhost`, `coordinator.reeframe.localhost` and `turn.localhost` |
| `turn-secret` | Setup W: the secret the relay and the Coordinator share (mode 600, created once, never printed) |
| `web/config.json` | Setup W: the web app's `/config.json` |
| `traefik/`, `camera/` | Setup W: Traefik's routes and the test camera's config, written on every `up w` |
| `desktop/` | The app's `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_CACHE_HOME` and `XDG_STATE_HOME`, so your normal app settings stay untouched |
| `logs/` | One log per process, plus one per build |
| `run/` | PID files, container IDs and the current setup; in setup W also `camera-id` and the last `ice-servers.json` |

The source checkouts default to folders next to this repository. Set these to
use others:

| Variable | Default |
| --- | --- |
| `REEFRAME_BACKEND_DIR` | `../ReeframeBackend-reeflow` (the public `../ReeframeBackend` works too) |
| `REEFRAME_COORDINATOR_DIR` | `../ReeframeCoordinator` |
| `REEFRAME_FRONTEND_DIR` | `../ReeframeDesign/frontend-redesign` |
| `REEFRAME_FRONTEND_BUILD` | `build-redesign` inside the app checkout |
| `REEFRAME_RELAY_DIR` | `../ReeframeRelay` (setup W builds the relay image from it) |
| `REEFRAME_WEB_DIR` | `../ReeframeWeb/build`, the web app's static build (setup W) |
| `REEFRAME_WEB_CSP` | `container/csp.txt` next to the web app's build, the Content Security Policy its container sends (setup W) |
| `REEFRAME_STACK_PORT_OFFSET` | `0`: added to every port (the relay's port range moves by 50 per step), to run a second stack with its own `REEFRAME_STACK_DIR` next to the first. Container names get the offset as a suffix. |
| `REEFRAME_STACK_HTTPS_PORT` | `443`: Traefik's port in setup W. Another port shows up in every URL, for example `https://app.reeframe.localhost:8443`. |
| `QT_PREFIX` | Qt to configure the app with, when its build dir is not configured yet |
| `REEFRAME_STACK_MIN_FREE_GB` | `30`: `up` stops when a disk it uses has less free space |

The backend is built with `cargo build --release -p vms-daemon` in its checkout
(the reeflow SDK is fetched with `dist/sdk/fetch-sdk.sh` if it is missing), the
Coordinator with `cargo build --release -p coordinator-daemon`, and the app
with `cmake --build build-redesign --target reeframe-fe`.

## Ports

| Process | Address |
| --- | --- |
| backend 1, 2, 3 | API `https://127.0.0.1:8090`, `8091`, `8092`; RTSP restream 8590, 8591, 8592; WebRTC UDP 8690, 8691, 8692 |
| Coordinator | API `http://127.0.0.1:8443` (plain HTTP) |
| TLS proxy | `https://localhost:8444`, in front of the Coordinator |
| Traefik (W) | `127.0.0.1:443` for `app.reeframe.localhost`, `coordinator.reeframe.localhost` and TURNS on `turn.localhost`; TURN over TCP on 3478 |
| relay (W) | TURN on UDP 3478, PROXY protocol port 8447 for Traefik, relay ports 49400 to 49449 |
| web app files (W) | `http://127.0.0.1:8446`, behind Traefik |
| test camera (W) | `rtsp://127.0.0.1:8448/test`, RTSP over TCP |

Everything listens on 127.0.0.1 only. Port 8080 is left alone.

The backends serve HTTPS with the self-signed certificate each one creates on
its first start. When a backend is up, the script records its certificate
fingerprint and public key in `run/`, prints the fingerprint (`up` and
`status`), and from then on talks to that backend only if the key still
matches. Each backend's `data_dir` is its own folder, so the certificate is in
`backend-N/tls/` and the one-time setup token in `backend-N/setup-token`. The
script creates the first admin with that token. A backend from
before built-in HTTPS answers on plain `http://`; the script detects that and
uses it without a token.

The backend only accepts a Coordinator URL that starts with `https://`, so the
backends enroll and keep their control channel through the TLS proxy, and
trust its test CA through `[coordinator] ca_file`. The control channel is the
WebSocket at `/control/ws`. The Coordinator's QUIC listener stays off, and the
backends point their QUIC attempt at the unused port 8445, so each one falls
back to the WebSocket a few seconds after it starts. The desktop app talks to
the Coordinator's plain HTTP API directly.

A backend copies some settings into its database on its first start, and from
then on the stored value wins over `reeframe.toml`. Older backends stored
`auth.mode` too, which differs between setup A (local sign-in) and B, C and W
(Coordinator sign-in). When a stored value does not match the setup, `up`
changes it through `PATCH /system/settings` and restarts the backend once. It
only sends keys the backend reports; 0.4 stores just the recording folder.

## Real cameras

The backends reach your cameras over the network like an installed backend.
Add a camera in the app with its RTSP URL, for example
`rtsp://user:pass@192.168.1.64:554/Streaming/Channels/101`. Without a camera
at hand, `tests/e2e/rtsp_test_server.py` serves a test pattern at
`rtsp://127.0.0.1:8556/test`.

H.264 encoding (for `transcode`, watermarks and clip merging) needs Cisco's
OpenH264. The backends look for it at
`~/.local/share/reeframe-stack/openh264/libopenh264.so`; to put it there, run
the backend checkout's `dist/fetch-openh264.sh` with that path. Recording and
live view work without it.

## Test checklists

### Setup A: one backend + the desktop app

```sh
local-stack/stack.sh up a
```

In the app, add the site `https://127.0.0.1:8090` and sign in as `admin` with
the `backend-1` password from the `passwords` file.

- [ ] The app shows the certificate fingerprint on the first connect, and it
      matches the one `up` printed. After accepting, the next connect does not
      ask again.
- [ ] After `stack.sh down`, deleting `backend-1/tls/` and `up a --no-build`,
      the backend has a new certificate and the app refuses the site with a
      warning.
- [ ] Sign in works; a wrong password is refused.
- [ ] Add a real RTSP camera; it shows as online.
- [ ] Live view plays; switching the grid layout keeps playing.
- [ ] Turn on recording; after a few minutes, playback with the new timeline
      shows the recorded ranges, and seeking and scrubbing work.
- [ ] Events: unplug the camera or cover it; `camera_offline` (after 30 s) and
      `camera_online` appear in the events list and on the timeline.
- [ ] Audit log lists the sign-in, the camera you added and the recording
      change.
- [ ] Roles: `stack.sh add-user op1 operator` and
      `stack.sh add-user view1 viewer`, then sign in as each (passwords in the
      file). The Operator can view and control recording but not manage users
      or settings; the Viewer can only watch live and playback.
- [ ] System health shows the disk, the camera and the backend version.

### Setup B: one backend + Coordinator + the desktop app

```sh
local-stack/stack.sh up b
```

In the app, add the Coordinator `http://127.0.0.1:8443` and sign in as
`admin` with the `coordinator` password.

- [ ] Sign in through the Coordinator works; `Site 1` appears in the site
      list and is online (`stack.sh status` shows it online too).
- [ ] Repeat the checks from setup A on Site 1: camera, live view, recording
      and timeline playback, events, audit log, system health.
- [ ] Roles: `stack.sh add-user op1 operator` and
      `stack.sh add-user view1 viewer` create Coordinator users with that role
      on every site; sign in as each through the Coordinator and compare what
      they can do.
- [ ] `stack.sh stop-backend 1`: the site shows as offline in the app;
      `stack.sh start-backend 1`: it comes back without signing in again.

### Setup C: several backends + Coordinator + the desktop app

```sh
local-stack/stack.sh up c      # two backends
local-stack/stack.sh up c 3    # three, to see the Community limit
```

Sign in to the Coordinator as in B.

- [ ] Both sites are listed and online; the site switcher moves between them.
- [ ] Set up a different grid profile on each site, switch back and forth, and
      restart the app (`stack.sh down` then `up c --no-build`): each site
      restores its own last grid profile.
- [ ] With `up c 3`: the Coordinator refuses the third site with
      `Community supports up to 2 sites (pro_required)`. `up` prints this, and
      `status` shows it. Backend 3 still runs on its own at
      `https://127.0.0.1:8092`, so you can add it in the app directly with its
      `backend-3` password. Check how the app shows the Pro message.
- [ ] `stack.sh stop-backend 2`: Site 2 goes offline in the app while Site 1
      keeps playing; `stack.sh start-backend 2`: it comes back online.
- [ ] Repeat the role checks from B: the Operator and Viewer see both sites
      with their role.

### Setup W: the web app with the Coordinator and the relay

```sh
local-stack/stack.sh up w
```

Setup W is for the browser web app ([reeframe-web](https://github.com/reetmlabs/reeframe-web)).
It needs Docker (your user in the `docker` group) besides the tools of setup B,
and a checkout of [reeframe-relay](https://github.com/reetmlabs/reeframe-relay).
The desktop app is not started.

| Part | How it runs |
| --- | --- |
| backend 1 | as in B, enrolled with the Coordinator, with the camera `Test pattern` |
| Coordinator | as in B, plus the relay settings below |
| relay | coturn from the image built from reeframe-relay's `Dockerfile` (its `turnserver.conf` and `entrypoint.sh`), container `reeframe-stack-relay`, running as your user |
| Traefik | container `reeframe-stack-traefik`, terminates TLS with the stack's test CA |
| test camera | container `reeframe-stack-camera`: mediamtx with ffmpeg looping a 1280x720 H.264 test pattern at `rtsp://127.0.0.1:8448/test` |
| web app files | `static_server.py`, serving `REEFRAME_WEB_DIR` |

All containers use the host network and listen on 127.0.0.1. They carry the
label `io.reeframe.local-stack` with the stack's data dir, their IDs are kept in
`run/`, and `down` saves their output to `logs/` and removes them. `up w`
refuses to start when a container with one of these names exists that the
stack did not start.

Traefik routes:

| URL | Goes to |
| --- | --- |
| `https://app.reeframe.localhost` | the web app's files. `/config.json` is `{"coordinator_url":"https://coordinator.reeframe.localhost"}` from `web/config.json`, never written into the web app's build. Paths that are not files get the build's `200.html` or `index.html`, so client side routes load; a missing file under `/_app/` or `/fonts/` is a 404. Without a build every page is a placeholder that says where the build is expected. Every answer has the headers of the web app's container (below). |
| `https://coordinator.reeframe.localhost` | the Coordinator, which has `COORDINATOR_WEB_ORIGINS=https://app.reeframe.localhost` and answers the web app's CORS requests itself. That needs a Coordinator with `COORDINATOR_WEB_ORIGINS` (reeframe-coordinator #50 or later); an older one gives the web app no CORS headers. |
| `turns:turn.localhost:443` | coturn's PROXY protocol port (TLS 1.3 only), as in reeframe-relay's `examples/traefik` |
| TCP 3478 | coturn's PROXY protocol port, for `turn:` over TCP |

The web app and the Coordinator share the site `reeframe.localhost`. Browsers
treat every `name.localhost` as a site of its own, so with `app.localhost` and
`coordinator.localhost` they would not send the Coordinator's `SameSite=Strict`
refresh cookie with the web app's requests, and sign-in would not survive a
reload.

`*.localhost` names resolve to the loopback address in browsers, in curl and
through glibc on most Linux systems, so no hosts file entries are needed.
Browsers do not trust the stack's CA: import `tls/ca.pem` into the browser
profile, or ignore certificate errors in tests (see below). A data dir from
before these names gets a new `tls/web.pem` at the next `up w`.

The web app's files come with the headers of its container
(reeframe-web `container/nginx.conf`), so its security policy tests run
against setup W too:

| Header | Value |
| --- | --- |
| `Content-Security-Policy` | the web app's `container/csp.txt` (`REEFRAME_WEB_CSP`) with `COORDINATOR_ORIGIN` replaced by `https://coordinator.reeframe.localhost`. Without that file: `default-src 'none'; connect-src 'self' <Coordinator>; base-uri 'none'; form-action 'none'; frame-ancestors 'none'` |
| `X-Content-Type-Options` | `nosniff` |
| `Referrer-Policy` | `no-referrer` |
| `Permissions-Policy` | `camera=(), microphone=(), geolocation=(), payment=(), usb=()` |
| `Cross-Origin-Opener-Policy` | `same-origin` |
| `Cache-Control` | `no-store`, unlike the container, so a new build shows up on reload |

The file server reads the policy when it starts; after changing `csp.txt`,
run `stack.sh down` and `up w` again.

The Coordinator gets these relay settings:

| Variable | Value |
| --- | --- |
| `COORDINATOR_STUN_URLS` | `stun:127.0.0.1:3478` |
| `COORDINATOR_RELAYS` | `turn:127.0.0.1:3478?transport=udp`, `turn:127.0.0.1:3478?transport=tcp`, `turns:turn.localhost:443?transport=tcp` |
| `COORDINATOR_TURN_SECRET` | the contents of `turn-secret`, also the relay's `TURN_SECRET_FILE` |
| `COORDINATOR_TURN_CREDENTIAL_TTL_SECS` | `3600` |

The relay hands out relayed addresses on 127.0.0.1, and the backend's WebRTC
socket is on 127.0.0.1 too. reeframe-relay denies loopback peers, so the stack
starts coturn with `--allow-loopback-peers` and allows only the peer
127.0.0.1, as reeframe-relay's own integration test does. Every other private
range stays denied. Never use that in production.

At the end of `up w`, and whenever you run `stack.sh check-relay`, the script
signs in as `admin` through `https://coordinator.reeframe.localhost`, fetches
`GET /me/sites/{be_id}/ice-servers` for site 1, and tries every URL with the
credentials it got: a STUN Binding for `stun:`, and a TURN Allocate for each
`turn:` and `turns:` URL (TLS checked against the test CA). It uses the STUN
code of reeframe-relay's `test/turns_probe.py` (`turn_probe.py` here), and
fails when an allocation fails or the relayed address is not 127.0.0.1.

Checks:

- [ ] `https://app.reeframe.localhost` loads the web app (or the placeholder) and
      `/config.json` names `https://coordinator.reeframe.localhost`.
- [ ] Sign in as `admin` and as `viewer`; `Site 1` is listed and online.
- [ ] Live view of `Test pattern` plays, with every relay transport.
- [ ] `stack.sh stop-backend 1`: the site goes offline in the web app;
      `stack.sh start-backend 1`: it comes back.
- [ ] `stack.sh check-relay` passes.

#### Playwright

| Setting | Value |
| --- | --- |
| Base URL | `https://app.reeframe.localhost` (with `REEFRAME_STACK_HTTPS_PORT`, add the port) |
| Certificates | `ignoreHTTPSErrors: true` for pages and `fetch`. For `turns:` Chrome checks the relay's certificate itself, so also launch Chromium with `--ignore-certificate-errors-spki-list=<SPKI>` (below), or trust `tls/ca.pem` in the profile. |
| Users | `admin` and `viewer` from the `passwords` file in the data dir, lines `coordinator https://coordinator.reeframe.localhost <user> <password>`; `stack.sh add-user NAME ROLE` adds more |
| Camera | ID in `run/camera-id`. A WebRTC client asks for it on the session's `ctl` DataChannel: `{"id":1,"type":"live.start","v":1,"camera":"<id>","mid":"<video transceiver mid>"}` |

```sh
DATA=${REEFRAME_STACK_DIR:-$HOME/.local/share/reeframe-stack}
# SPKI hash for --ignore-certificate-errors-spki-list
openssl x509 -in "$DATA/tls/web.pem" -pubkey -noout | openssl pkey -pubin -outform der |
  openssl dgst -sha256 -binary | base64
# viewer password
awk '$1 == "coordinator" && $3 == "viewer" { print $4 }' "$DATA/passwords"
```

Read the file in the test setup rather than copying passwords into the test
code; it is mode 600 and changes after `stack.sh reset`.

To force the relay path, set `iceTransportPolicy: "relay"` on the
`RTCPeerConnection`, and keep only the `ice-servers` URLs of one transport to
test UDP, TCP and TURNS one at a time. Then assert in `getStats()` that the
selected candidate pair's local candidate has `candidateType` `relay` and the
expected `relayProtocol` (`udp`, `tcp` or `tls`). The script cannot block
direct UDP between the browser and the backend without root, and both run on
loopback, so the backend's candidate stays reachable directly; the policy
makes sure the browser's side goes through the relay. To block UDP for real,
use the nftables table in the Coordinator's `scripts/e2e-webrtc.sh`. It
needs sudo once, and while it exists every program of your user loses UDP
except DNS.

When you are done, `stack.sh down`. `stack.sh reset` starts from scratch.
