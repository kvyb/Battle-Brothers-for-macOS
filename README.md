# Battle Brothers for macOS

Build a macOS app for your **Steam or Windows copy** of Battle Brothers.

No game files, Steam installer, or Steam credentials are included or uploaded.

## You need

- Apple Silicon Mac
- macOS 13 or newer
- Rosetta 2
- Xcode Command Line Tools
- Internet for the first build
- Either a Steam account that owns Battle Brothers or your Windows game files

## 1. Download

Get `Battle-Brothers-for-macOS.zip` from [Releases](../../releases/latest), unzip it, then open Terminal:

```bash
cd ~/Downloads/Battle-Brothers-for-macOS
```

## 2. Pick one

### Steam

```bash
./battle-brothers-macos steam
```

Then:

1. Open the DMG created on your Desktop.
2. Drag `Battle Brothers.app` to Applications.
3. Open the app. It downloads and verifies Valve's official Steam installer.
4. Sign in, install Battle Brothers, then open the app again to play.

Your password and Steam Guard stay inside Valve's Steam client.

### Local Windows copy

```bash
./battle-brothers-macos build
```

Pick your RAR, ZIP, 7Z, extracted game folder, or `BattleBrothers.exe`.

You can also give the path directly:

```bash
./battle-brothers-macos build "/Users/me/Downloads/Battle Brothers"
```

## Output

```text
Desktop/Battle Brothers macOS/
├── Battle Brothers.app
├── Battle-Brothers-Steam-macOS.dmg  # Steam mode
├── Battle-Brothers-macOS.dmg        # Local-copy mode
└── BUILD-REPORT.txt
```

## First launch

If macOS blocks it:

1. Right-click `Battle Brothers.app`.
2. Click **Open**.
3. Click **Open** again.

## Updating

Steam, the game, and saves live inside the generated app. Back up this folder before replacing it:

`Contents/SharedSupport/prefix/drive_c/users/<your user>/AppData/Roaming/Battle Brothers/`

## Stuck?

```bash
./battle-brothers-macos doctor
./battle-brothers-macos steam --verbose
./battle-brothers-macos build "/path/to/game.rar" --verbose
```

Launcher logs are inside the generated app at:

`Contents/SharedSupport/prefix/drive_c/users/<your user>/AppData/Roaming/Battle Brothers/macOS-wrapper/launcher.log`

## Important

- Tested with Battle Brothers `1.5.2.3` on Apple Silicon.
- Steam mode uses app ID `365360` and downloads the game from the user's Steam account.
- Local mode does not support Windows installers. Supply an installed or portable game folder.
- The builder downloads checksum-verified Wine, Sikarugir, and 7-Zip components.
- The Steam wrapper downloads Valve's installer and rejects it if its SHA-256 changes.
- The OpenGL workaround installs a matching facade at `/Users/Shared/rgtc_gl.dylib` when the generated app launches.
- The Wine crash debugger is removed. Crash output goes to `launcher.log` instead of opening `winedbg`.
- Do not redistribute a generated local-copy app or DMG because it contains your game files.
- This is an unofficial compatibility project. It is not affiliated with Valve or Overhype Studios.

## Build from source

```bash
swift test
swift build -c release
```

Own code is MIT licensed. Downloaded components keep their original licenses. See [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
