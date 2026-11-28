# reeframe-release

Installer for Reeframe: the backend service and the desktop app.

## Install

```sh
curl -fsSL https://raw.githubusercontent.com/reetmlabs/reeframe-release/main/install.sh | bash
```

The installer is still in preview. Right now it only has a demo mode, which
walks through every step without changing anything on your computer:

```sh
bash install.sh --demo
```

Useful options:

| Option | What it does |
| --- | --- |
| `--demo` | Run the installer without changing the system |
| `--demo-fail N` | With `--demo`, make step N fail to see the error view |
| `--plain` | No colours, animation or cursor movement |
| `--help` | List all options |

Plain output is also used when stdout is not a terminal, when `TERM=dumb`,
or when `NO_COLOR` is set. Every run writes a log file and prints its path
at the end.

To skip the password prompt, set `REEFRAME_ADMIN_USER` and
`REEFRAME_ADMIN_PASSWORD` (at least 8 characters).
