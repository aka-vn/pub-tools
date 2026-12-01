# pub-tools

Public tools made by AKA Lab.

## ZWA device installers

This repository hosts the one-command ZWA installer scripts and publishes the `zwa-deploy.zip` release asset used by them.

Bootstrap commands:

```sh
# Termux
curl -fsSL https://raw.githubusercontent.com/aka-vn/pub-tools/main/scripts/install-termux.sh | bash

# Linux / macOS
curl -fsSL https://raw.githubusercontent.com/aka-vn/pub-tools/main/scripts/install.sh | bash
```

```powershell
# Windows (PowerShell)
irm https://raw.githubusercontent.com/aka-vn/pub-tools/main/scripts/install.ps1 | iex
```

Installers fetch the latest `zwa-deploy.zip` from this repository's GitHub Releases. Set `GITHUB_REPO` (or `GITHUB_REPO_URL`) to target a different repo, and pass a release tag as the first argument to pin a version.

After installation, the installer starts one detached ZWA server, verifies `/health/live`, and creates a desktop launcher that opens the app page (starting the server again if needed). No OS service or autostart is installed.
