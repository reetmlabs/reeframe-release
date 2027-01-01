# reeframe-release

Installer for Reeframe: the backend service and the desktop app.

## Install

```sh
curl -fsSL https://github.com/reetmlabs/reeframe-release/releases/latest/download/install.sh | bash
```

That address always gives the installer of the latest release. Each release
pins its backend and app versions, so to install a given release, use its
own installer, for example 0.4.2:

```sh
curl -fsSL https://github.com/reetmlabs/reeframe-release/releases/download/v0.4.2/install.sh | bash
```

The releases also list a `SHA256SUMS` for `install.sh`, to check a download
before running it.

Supported: Ubuntu 24.04 on x86_64, and Debian 12 on x86_64 with `--docker`.
The installer uses the
prebuilt packages from the GitHub releases of
[reeframe-backend](https://github.com/reetmlabs/reeframe-backend) and
[reeframe-frontend](https://github.com/reetmlabs/reeframe-frontend) and checks
each download against the release's `SHA256SUMS`.

It runs as a normal user and asks for sudo once (or runs directly as root). By default it:

1. writes `/etc/reeframe/env` with `VMS_ENCRYPTION_KEY` and
   `VMS_AUTH__JWT_SECRET` (root only, generated once and never replaced),
2. installs the backend package and starts `reeframe.service`,
3. reads the backend's certificate fingerprint and its one-time setup token,
4. writes `/etc/reeframe/frontend-defaults.json`, so the desktop app lists
   this computer as a site,
5. installs the desktop app (`reeframe`, or "Reeframe" in the menu).

With `--no-desktop` it stops after step 3.

The backend listens on all interfaces, port 8080 for the API, 8554 for
RTSP and UDP 8556 for WebRTC live video, so other computers on your network
can reach it. The app plays live video over WebRTC and falls back to RTSP
when WebRTC doesn't connect.

The backend offers WebRTC clients the machine's primary LAN address (the
`--docker` container uses the host network, so it is the host's). To offer
other addresses, such as a VPN address next to the LAN one, set
`VMS_WEBRTC__ANNOUNCE_IP` in `/etc/reeframe/env` to a comma separated list,
for example `VMS_WEBRTC__ANNOUNCE_IP=192.168.1.5,100.64.0.7`, then run
`sudo systemctl restart reeframe`. With `--docker` the container reads the
file only when it is created: run `sudo docker rm -f reeframe` and the
installer with `--docker` again, which keeps the secrets and the data.

Known issue in backend 0.4.3: after the machine gets a new address from
DHCP, the backend keeps offering the old one until it restarts, so WebRTC
doesn't connect and the app falls back to RTSP. A fixed address or a DHCP
reservation avoids it.

The backend serves HTTPS on port 8080 itself. Unless you configure a
certificate, it creates a self-signed one on its first start. At the end the
installer prints:

- the site address, `https://localhost:8080` and the LAN address,
- the certificate fingerprint (SHA-256 of the certificate). The Reeframe app
  shows the fingerprint when it first connects to a site; accept only if the
  two match. The app remembers it and refuses the site if it changes later.
- the one-time setup token, while the backend has no admin yet.

The installer does not ask for an admin account. You create it in the app:
its first-run page asks for the setup token, which works once. Until then the
backend keeps the token in `/var/lib/reeframe/setup-token` (its `data_dir`,
for the package and for the Docker volume; mode 0600, service user only).
The backend does not print the token itself, only where it is. To read it
again:

```sh
sudo cat /var/lib/reeframe/setup-token
```

With `--docker`, the same file is in the volume on the host, so the command
above works too; from inside the container it is
`docker exec reeframe cat /var/lib/reeframe/setup-token`.

The fingerprint is shown again by `sudo -u reeframe sh -c 'cd /var/lib/reeframe && vms-daemon fingerprint'`
for the package, or `docker exec reeframe vms-daemon fingerprint` for `--docker`.

The token is shown on screen only; the installer removes it from the install
log. Backends from before built-in HTTPS answer on plain `http://`; the
installer detects that and leaves out the fingerprint and token.

Run the installer again to upgrade to the versions pinned in `install.sh`.
Secrets, the database and recordings are kept. The log is
`/var/log/reeframe-install.log`.

To pass options through `curl | bash`, use `bash -s --`:

```sh
curl -fsSL https://github.com/reetmlabs/reeframe-release/releases/latest/download/install.sh | bash -s -- --no-desktop
```

| Option | What it does |
| --- | --- |
| `--docker` | Run the backend in Docker (`ghcr.io/reetmlabs/reeframe-backend`, host network, data in `/var/lib/reeframe`). Docker must be installed already. Not available until the backend image is published; see below. |
| `--no-desktop` | Install only the backend (package or `--docker`), without the desktop app and its defaults file. Use this on a server and connect from the Reeframe app on another PC by adding the site `https://<this machine's LAN address>:8080`; the summary prints that address. |
| `--uninstall` | Remove whatever is installed: the backend (package or container) and the desktop app. Data and secrets stay. |
| `--purge` | Also delete `/var/lib/reeframe` and `/etc/reeframe`, after you type `delete` |
| `--plain` | No colours, animation or cursor movement |
| `--demo` | Walk through the installer without changing anything |
| `--help` | List all options |

The backend package needs glibc 2.38 or newer, which comes from the reeflow
SDK it is built on. Debian 12 has glibc 2.36, so there is no Debian 12
package: on Debian 12 the installer refuses the package install and points to
`--docker`, which runs the Ubuntu 24.04 based image. The desktop app is still
installed as a package next to it, unless you pass `--no-desktop`.

`--docker` runs `ghcr.io/reetmlabs/reeframe-backend:0.4.3`. For a backend
release without an image, `DOCKER_PUBLISHED=0` at the top of `install.sh`
makes `--docker` stop right away and point to the package install.

The container keeps its log with Docker's `local` log driver, capped at 5
files of 10 MB (`--log-driver local --log-opt max-size=10m --log-opt
max-file=5`). A re-run replaces a container created without that limit.

Plain output is also used when stdout is not a terminal, when `TERM=dumb`,
or when `NO_COLOR` is set.

For unattended installs, set `REEFRAME_ADMIN_USER` (default `admin`) and
`REEFRAME_ADMIN_PASSWORD` (8 characters to 72 bytes). The installer then
creates the admin itself: once the backend answers on
`https://localhost:8080/health`, it reads the setup token from
`/var/lib/reeframe/setup-token` and sends `POST /auth/setup` with the user,
password and token. When openssl is installed, that request is pinned to the
public key of the certificate whose fingerprint the summary shows. If users
already exist, the installer says so and goes on. The password is never
printed or logged, and the token is used up, so the summary shows no token.

```sh
REEFRAME_ADMIN_USER=admin REEFRAME_ADMIN_PASSWORD='...' bash install.sh --no-desktop
```

`REEFRAME_CONFIRM_PURGE=yes` confirms `--purge` without asking.

## Testing

These options exist for testing packages before they are released:

- `REEFRAME_PACKAGES_DIR=<dir>` takes the `.deb` files and checksums from a
  local folder instead of GitHub. Every `SHA256SUMS*` file in it is read, so
  the backend and frontend sums can sit side by side (for example
  `SHA256SUMS` and `SHA256SUMS.frontend`).
- `REEFRAME_DOCKER_IMAGE=<image>` uses another image with `--docker`.
- `REEFRAME_TEST_ALLOW_DOCKER=1` allows `--docker` while `DOCKER_PUBLISHED`
  is 0, so the Docker path can be tested before the image is published.

`tests/e2e/run.sh` is the release check. It starts disposable Ubuntu 24.04
and Debian 12 containers running systemd. On Ubuntu it installs, adds an RTSP
test camera and checks that video arrives through the API and the restream,
then tests a re-run, `--uninstall`, `--purge`, an upgrade from the published
backend 0.2.0 `.deb` and a `--no-desktop` install. On Debian 12 it checks that
the package install is refused and points to `--docker`. With
`--docker-image` it tests `--docker` in both containers, using
`REEFRAME_TEST_ALLOW_DOCKER=1`. It needs Docker on the host and at least 30 GB
free.

```sh
tests/e2e/run.sh --packages ./packages --docker-image <image>
tests/e2e/run.sh   # against the pinned GitHub releases
```

`local-stack/stack.sh` runs the backend, the Coordinator and the desktop app
from source checkouts on one machine, for manual tests with real cameras; see
[local-stack/README.md](local-stack/README.md).

### Test camera

`tests/e2e/rtsp_test_server.py` serves a moving test pattern at
`rtsp://<host>:8556/test`. It encodes with `openh264enc`, so it needs no GPL
plugins (no `gstreamer1.0-plugins-ugly`). The packages have the same names on
Ubuntu 24.04 and Debian 12:

```sh
sudo apt install python3-gi gir1.2-gst-rtsp-server-1.0 \
  gstreamer1.0-plugins-base gstreamer1.0-plugins-good gstreamer1.0-plugins-bad
python3 tests/e2e/rtsp_test_server.py
```

To see it in the desktop app, add a camera with that URL and open live view.
The end-to-end check also installs `gstreamer1.0-libav`, `gstreamer1.0-tools`
and `jq` to decode the restream and read the API.

## Releasing

1. Set `REEFRAME_VERSION`, `BACKEND_VERSION` and `FRONTEND_VERSION` in
   `install.sh` to published releases (the installer checks the packages
   against their `SHA256SUMS`) and add the notes to `CHANGELOG.md`.
2. Run `tests/e2e/run.sh --docker-image <pinned image>` and merge.
3. Tag the merge commit `v<REEFRAME_VERSION>` and push the tag. The Release
   workflow checks the tag and the pinned releases, then publishes a GitHub
   release with `install.sh` and the changelog section.
