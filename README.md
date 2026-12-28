# Telemetry

A minimal, ultra-lightweight macOS menu bar system monitor written in [Blood](https://github.com/anomalyco/blood).

Lives only in the menu bar as a monochrome ECG icon (no Dock icon, adapts to Light and Dark Mode). Tracks CPU, GPU, memory pressure, internet speed, battery drain/ETA, uptime, and Mac specs.

## Download

Get the latest Apple Silicon (`M1`–`M4`, macOS 15+) build from **[Releases](https://github.com/RajatheBeast/telemetry/releases/latest)**:

- **`Telemetry-1.1-macos-arm64.pkg`** (`112 KB`) — Double-click to install to Applications
- **`Telemetry-1.1-macos-arm64.dmg`** (`131 KB`) — Open and drag **Telemetry.app** to Applications

**Left-click** the ECG icon for live stats (click **⚙** for Mac specs, Launch at Login, and refresh rate). **Right-click** to quit.

## Footprint

Built with Blood (`--release --opt z --lto full`) directly to native `arm64` machine code — no garbage collector, no runtime VM, and zero background helper processes.

| Binary | `.app` Bundle | `.pkg` Installer | Idle CPU |
|---|---|---|---|
| `176 KB` | `220 KB` | `112 KB` | `0.0%` |

## Build from Source

Requires macOS 15+ (Apple Silicon) and the [Blood toolchain](https://github.com/anomalyco/blood):

```sh
sh build_app.sh            # test, lint, and build Telemetry.app
sh build_app.sh --release  # also build .pkg, .dmg, and .zip in ./dist/
```
