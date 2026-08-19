# Battle Brothers for macOS

Builds a macOS app from **your own Windows copy** of Battle Brothers.

No game files are included or uploaded.

## You need

- Apple Silicon Mac
- macOS 13 or newer
- Rosetta 2
- Xcode Command Line Tools
- Battle Brothers Windows files
- Internet for the first build

## Do this

1. Download `Battle-Brothers-for-macOS.zip` from [Releases](../../releases/latest).
2. Unzip it and open Terminal.
3. Run:

```bash
cd ~/Downloads/Battle-Brothers-for-macOS
./battle-brothers-macos build
```

4. Pick your RAR, ZIP, 7Z, extracted game folder, or `BattleBrothers.exe`.
5. Open the DMG created on your Desktop.
6. Drag `Battle Brothers.app` to Applications.

You can also give the path directly:

```bash
./battle-brothers-macos build "/Users/me/Downloads/Battle Brothers"
```

## Output

```text
Desktop/Battle Brothers macOS/
├── Battle Brothers.app
├── Battle-Brothers-macOS.dmg
└── BUILD-REPORT.txt
```

## First launch

If macOS blocks it:

1. Right-click `Battle Brothers.app`.
2. Click **Open**.
3. Click **Open** again.

## Updating

Saves live inside the generated app. Back them up before replacing it:

`Contents/SharedSupport/prefix/drive_c/users/<your user>/AppData/Roaming/Battle Brothers/`

## Stuck?

```bash
./battle-brothers-macos doctor
./battle-brothers-macos build "/path/to/game.rar" --verbose
```

Logs are inside the generated app at:

`Contents/SharedSupport/prefix/drive_c/users/<your user>/AppData/Roaming/Battle Brothers/macOS-wrapper/launcher.log`

## Important

- Tested with Battle Brothers `1.5.2.3` on Apple Silicon.
- Windows installers are not supported. Supply an installed or portable game folder instead.
- Automatic Steam-client installation is not included in this first release.
- The builder downloads checksum-verified Wine, Sikarugir, and 7-Zip components.
- The OpenGL workaround installs a matching facade at `/Users/Shared/rgtc_gl.dylib` when the generated app launches.
- Do not redistribute the generated app or DMG because it contains your game files.
- This is an unofficial compatibility project. It is not affiliated with Overhype Studios.

## Build from source

```bash
swift test
swift build -c release
```

Own code is MIT licensed. Downloaded components keep their original licenses. See [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
