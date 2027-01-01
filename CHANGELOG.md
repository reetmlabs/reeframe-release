# Changelog

Each installer release pins a backend and a desktop app release. The tag
`vX.Y.Z` matches `REEFRAME_VERSION` in `install.sh`.

## [0.4.2] - 2027-01-01

Backend 0.4.3 and desktop app 0.4.1.

### Added

- Live video over WebRTC. The app opens a WebRTC live session for each tile
  and falls back to RTSP/RTSPS when WebRTC doesn't connect within 3 seconds.
  The backend's default WebRTC settings now work (UDP port 8556).
- `VMS_WEBRTC__ANNOUNCE_IP` in `/etc/reeframe/env` takes a comma separated
  list of addresses to offer WebRTC clients, for example a LAN and a VPN
  address.
- The app is fully translated to German again.

### Changed

- `--docker` caps the container log with Docker's `local` log driver at 5
  files of 10 MB (`--log-driver local --log-opt max-size=10m --log-opt
  max-file=5`). A re-run replaces a container created without that cap and
  keeps the secrets and the data.
- Backend 0.4.3 links reeflow SDK 0.7.4 and holds a viewer's bitrate cap
  more steadily.

### Fixed

- The tiles of the layout the first run builds no longer show "No live view"
  when the camera's restream isn't running yet.

### Known issues

- After the machine gets a new address from DHCP, backend 0.4.3 keeps
  offering the old address to WebRTC clients until the service restarts, so
  the app falls back to RTSP. A fixed address or a DHCP reservation avoids
  it. The fix is planned for the next backend release (reeframe-backend
  #87).
