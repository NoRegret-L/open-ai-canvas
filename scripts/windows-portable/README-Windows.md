# Yingce Windows x64 Portable

This package runs Yingce locally on 64-bit Windows. Docker, WSL, Go, Bun, and a system-wide Node.js installation are not required.

## Install with Scoop

After installing [Scoop](https://scoop.sh/), install Yingce directly from its manifest URL. Scoop installs the smaller application archive and automatically installs FFmpeg from the default Scoop Main bucket:

```powershell
scoop install https://raw.githubusercontent.com/NoRegret-L/open-ai-canvas/feat/windows-portable-ci/bucket/yingce.json
```

Then use these commands:

```powershell
yingce          # Start Yingce and open the browser
yingce-stop     # Stop Yingce
scoop update yingce
```

No separate bucket repository is required. Scoop automatically installs the `ffmpeg-essentials` dependency from the default Scoop Main bucket; this keeps FFmpeg out of the Yingce application archive. Scoop re-reads the manifest URL when updating. The manifest stops a running instance before an update or uninstall. User data remains under `%LOCALAPPDATA%/Yingce/data`, including after `scoop uninstall yingce`.
## Start

1. Extract the ZIP to a writable folder.
2. Double-click start.bat.
3. Wait for the browser to open at http://127.0.0.1:3000.

The first startup initializes the local SQLite database and may take a few minutes.

## Stop

Double-click stop.bat. Do not stop the application while a generation or file-writing task is active.

## Persistent data and logs

Application data is stored outside the extracted program folder:

- Database and user files: %LOCALAPPDATA%/Yingce/data
- Logs: %LOCALAPPDATA%/Yingce/data/logs

Updating or replacing the extracted program folder does not delete this data. To back it up, stop Yingce and copy the data folder.

## Included components

- Windows x64 Go backend with SQLite CGO support
- Production Vite frontend and matching offline inspiration content
- Node.js runtime and Pi Agent dependencies
- Caddy local web server and API reverse proxy
- FFmpeg and FFprobe (bundled in the standalone ZIP; installed as a Scoop dependency for Scoop users)
- Official protocol plugin packages, including Windows x64 payment providers

## Network and security

The web server and backend bind to loopback only. They are not exposed to other devices on your LAN. The application still needs network access to the model providers and external services you configure.

The default local setup uses SQLite and does not start PostgreSQL, Redis, or a separate remote Agent service. This is a single-machine portable deployment, not a multi-node production topology.

## Updating

For Scoop installations, run `scoop update yingce`; Scoop manages the application and FFmpeg dependency separately. For the standalone ZIP, download and extract the newer full portable release, then keep using the existing %LOCALAPPDATA%/Yingce/data directory. Back up that directory before major upgrades.

This portable package does not include the Docker Host Updater or automatic container updates.

## Troubleshooting

- If port 3000 or 8080 is already occupied, stop the conflicting application and retry.
- Backend and web-server logs are under %LOCALAPPDATA%/Yingce/data/logs.
- If Windows SmartScreen warns about the unsigned ZIP or executables, verify the release SHA-256 before running it.
- Do not delete the data folder when replacing the application files.
