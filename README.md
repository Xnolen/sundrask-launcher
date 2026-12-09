# Sundrask Launcher

The launcher of [Sundrask](https://YOUR_ITCH_NAME.itch.io/sundrask), a generative grand strategy game.
Pick a version, wait a minute, press **Play**.

This repository holds the **full source code of the launcher** (the game itself is closed source)
and, under [Releases](../../releases), the builds of the game that the launcher installs.

## What it does

1. Asks GitHub for the list of releases of this repository.
2. Downloads the `.zip` of the version you pick for your system.
3. Checks its SHA-256 checksum against the one published with the release.
   If they differ, the file is deleted and nothing is installed.
4. Unpacks it into a folder of its own and starts the game.

Every version stays installed until you delete it, so an old save can always be opened
with the version it was made in.

## What it touches

| | |
|---|---|
| Network | `api.github.com` (the list of releases) and the GitHub download links of the release files. Nothing else. |
| Disk | Only its own folder: `~/.local/share/sundrask-launcher` (Linux), `%APPDATA%\sundrask-launcher` (Windows), `~/Library/Application Support/sundrask-launcher` (macOS). |
| Rights | No admin rights. No services, no autostart, nothing keeps running after you close it. |

The whole launcher is one file: [`launcher.gd`](launcher.gd), about 800 lines of GDScript.

## Pictures

The logo and the background are optional pictures in [`art/`](art/README.txt).
Without them the launcher shows the name in text on a plain dark background.

## Build it yourself

1. Install [Godot 4.4 or newer](https://godotengine.org/download).
2. Open this folder as a project.
3. *Project → Export*, add a preset for your system, export.

## Verify a download by hand

Every game build in Releases comes with a `.sha256` file:

```sh
sha256sum -c sundrask-v0.4.2-linux.zip.sha256
```

On Windows (PowerShell): `Get-FileHash sundrask-v0.4.2-windows.zip -Algorithm SHA256`

## For the publisher: how releases must look

- A game version is a release whose tag is the version, for example `v0.4.2`.
  Mark test builds as *pre-release*: the launcher hides them unless the player asks for them.
- Its files: `sundrask-<tag>-linux.zip`, `sundrask-<tag>-windows.zip`, `sundrask-<tag>-macos.zip`
  (any of them), each with a `<file>.sha256` next to it. `pack_build.sh` makes both.
- A release tagged `launcher-<version>` (for example `launcher-1.1.0`) announces a new launcher;
  the launcher then shows a link to the itch.io page.

## License

MIT, see [LICENSE](LICENSE). The license covers the launcher only, not the game.
