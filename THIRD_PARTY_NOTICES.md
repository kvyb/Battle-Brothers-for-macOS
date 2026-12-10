# Third-party notices

This repository does not contain Battle Brothers, its executable, or its data archives.

The CLI downloads these checksum-pinned components from their linked release pages:

| Component | Version | Source | License |
|---|---:|---|---|
| Sikarugir wrapper template | 1.0.30 | [Sikarugir-App/Template](https://github.com/Sikarugir-App/Template/releases/tag/v1.0) | Publisher terms and bundled component licenses |
| Sikarugir Wine engine | WS12WineSikarugir10.0_6 | [Sikarugir-App/Engines](https://github.com/Sikarugir-App/Engines/releases/tag/v1.0) | Wine and bundled component licenses |
| 7-Zip | 26.02 | [ip7z/7zip](https://github.com/ip7z/7zip/releases/tag/26.02) | LGPL-2.1-or-later with unRAR restriction; BSD portions |
| Valve Steam installer | 2026-08-19 snapshot | [Valve](https://cdn.cloudflare.steamstatic.com/client/installer/SteamSetup.exe) | Valve/Steam terms |

The test fixture contains an unmodified `winemac.so` from the open-source Sikarugir Wine 10 engine. The builder applies the same patch to the downloaded engine at build time. Wine source is available from [Sikarugir-App/wine](https://github.com/Sikarugir-App/wine).

The compatibility facade and patching code are MIT licensed as part of this repository. The Battle Brothers icon is used only to identify the locally generated app; Battle Brothers and its branding belong to Overhype Studios.

Exact download URLs and SHA-256 values are recorded in [`Dependencies.lock.json`](Dependencies.lock.json).

Steam mode downloads Valve's installer directly on first launch, verifies its pinned SHA-256, and then runs it inside the app's private Wine prefix. The installer is never committed to this repository or included in the CLI release.
