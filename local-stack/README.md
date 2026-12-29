# Local test stack

`stack.sh` builds the backend, the Coordinator and the desktop app from your
source checkouts and runs them on this machine as your own user, so you can
test them together with real cameras. It installs nothing and never uses
sudo. It has three setups:

| Setup | What runs |
| --- | --- |
| A | one backend + the desktop app |
| B | one backend + one Coordinator + the desktop app |
| C | two backends (or three) + one Coordinator + the desktop app |

```sh
local-stack/stack.sh up a          # or: up b, up c, up c 3
local-stack/stack.sh status        # what runs, URLs, ports, PIDs, log files
local-stack/stack.sh down          # stop everything it started
```

`up` stops the previous setup first, so you can go from one setup to the next
without `down`. The data stays: backend 1 keeps its cameras and recordings
across setups, and the Coordinator keeps its users and sites from B to C.

## Commands

| Command | What it does |
| --- | --- |
| `up a\|b\|c [2\|3]` | Build what is needed, start the setup, create the admin users, register and enroll the backends, start the app |
| `up ... --no-build` | Skip the builds and use the binaries already there |
| `up ... --no-app` | Start everything but the desktop app |
| `status` | State, PID, address and log of every process, backend health, and the sites the Coordinator sees |
| `down` | Stop what the script started. It signals only the process groups it recorded, and checks each PID's start time first. |
| `stop-backend N` / `start-backend N` | Take one backend offline and bring it back |
| `add-user NAME ROLE` | Add a test user with a random password: on backend 1 in setup A, on the Coordinator with that role on every site in B and C. Roles: `admin`, `auditor`, `operator`, `viewer`. |
| `reset` | Delete the data dir after you type `delete`. Run `down` first. |

## Where things are

Everything lives in `~/.local/share/reeframe-stack` (set
`REEFRAME_STACK_DIR` to move it):

| Path | Content |
| --- | --- |
| `passwords` | Every sign-in the script created: name, URL, user, password. Mode 600. `status` prints the path, never a password. |
| `backend-N/` | `reeframe.toml`, `env` (the backend's `VMS_ENCRYPTION_KEY` and `VMS_AUTH__JWT_SECRET`, mode 600, created once), database, `recordings/`, the API certificate in `tls/`, the setup token until the admin exists, and after enrollment `site_identity.json` |
| `coordinator/` | The Coordinator's database and its two key files (mode 600, created by the Coordinator) |
| `tls/` | A test CA and a certificate for `localhost`, used only by the TLS proxy in front of the Coordinator |
| `desktop/` | The app's `XDG_CONFIG_HOME`, `XDG_DATA_HOME`, `XDG_CACHE_HOME` and `XDG_STATE_HOME`, so your normal app settings stay untouched |
| `logs/` | One log per process, plus one per build |
| `run/` | PID files and the current setup |

The source checkouts default to folders next to this repository. Set these to
use others:

| Variable | Default |
| --- | --- |
| `REEFRAME_BACKEND_DIR` | `../ReeframeBackend-reeflow` (the public `../ReeframeBackend` works too) |
| `REEFRAME_COORDINATOR_DIR` | `../ReeframeCoordinator` |
| `REEFRAME_FRONTEND_DIR` | `../ReeframeDesign/frontend-redesign` |
| `REEFRAME_FRONTEND_BUILD` | `build-redesign` inside the app checkout |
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

A backend copies some settings, `auth.mode` among them, into its database on
its first start, and from then on the stored value wins over `reeframe.toml`.
Backend 1 runs with local sign-in in setup A and with Coordinator sign-in in B
and C, so when the stored mode does not match the setup, `up` changes it
through `PATCH /system/settings` and restarts the backend once.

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

When you are done, `stack.sh down`. `stack.sh reset` starts from scratch.
