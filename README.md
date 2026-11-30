<p align="center">
  <img src="App/Resources/Assets.xcassets/AppIcon.appiconset/icon_256.png" width="128" height="128" alt="FlexBar app icon" />
</p>

<h1 align="center">FlexBar</h1>

<p align="center">
  A lightweight, native menu bar manager for macOS 26.<br />
  Hide your rarely used menu bar icons and expand them back into the menu bar inline with a single click.
</p>

<p align="center">
  <a href="https://github.com/wlyraye/flexbar/releases/latest">
    <img src="https://img.shields.io/badge/download-v0.1.1-0969da" alt="Download v0.1.1" />
  </a>
  <img src="https://img.shields.io/badge/macOS-26-000000" alt="macOS 26" />
  <a href="LICENSE">
    <img src="https://img.shields.io/badge/license-MIT-4c1" alt="MIT License" />
  </a>
</p>

## Features

- **Inline toggle** — Click the FlexBar chevron (`‹`) in the menu bar to expand or collapse Hidden icons right in place,
  with no floating panel.
- **Three sections** — Organize icons into **Visible** (always shown), **Hidden** (shown on click), and **Always Hidden**
  (arranged only in Settings → Layout).
- **Native rearrangement** — Hold `⌘` and drag icons directly in the menu bar, or arrange them visually in **Settings →
  Layout**.
- **Section memory** — Remembers each icon's section and Hidden-section order across app relaunches.
- **Lightweight & private** — Runs as a menu bar accessory (`LSUIElement`) with no Dock icon, and never captures your
  screen during normal use.

## Requirements

- **macOS 26** (Apple Silicon)

## Download & Install

1. Download the latest `FlexBar-v0.1.1.dmg` from [GitHub Releases](https://github.com/wlyraye/flexbar/releases/latest).
2. Open the disk image and drag **FlexBar.app** into your **Applications** folder.
3. Launch **FlexBar** from Applications (or Spotlight). It lives in the menu bar with no Dock icon.

> [!NOTE]
> FlexBar is currently distributed with ad-hoc signing (not Apple-notarized). On first launch, macOS Gatekeeper may warn that the developer cannot be verified. To allow it:
>
> - Open **System Settings → Privacy & Security**, scroll down, and click **Open Anyway** next to FlexBar, **or**
> - Run `xattr -cr /Applications/FlexBar.app` in Terminal and open FlexBar again.
>
> You can also [build FlexBar from source](#building-from-source) below.

## How to Use

- **Expand / collapse**: Click the FlexBar icon (`‹`) in the menu bar.
- **Move icons directly**: Hold `⌘` and drag any menu bar icon left or right across the FlexBar icon.
- **Open Settings**: Right-click the FlexBar icon and choose **Settings…** to arrange Visible, Hidden, and Always Hidden
  icons visually in **Layout**, or toggle login launch and section restoration in **Behavior**.

## Permissions

Hiding and showing menu bar icons requires **no permissions**.

- **Accessibility** *(optional)* — Used by **Settings → Layout** to identify and move icons, and to restore icons back
  to their saved sections when apps relaunch.
- **Screen Recording** *(optional)* — Used only on demand while **Settings → Layout** is open to display actual menu bar
  icons instead of generic app icons. Captured previews are cached locally for instant display and purged automatically
  if access is not granted.

---

## Development

### Prerequisites

- macOS 26
- Xcode 26.2 (Swift 6.2.3)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)

### Building from Source

```sh
git clone https://github.com/wlyraye/flexbar.git
cd flexbar

./scripts/create-signing-cert.sh   # once: creates and trusts "FlexBar Local Signing"
make build                         # Debug build in build/DerivedData
make test-core                     # Swift Testing core package tests
make lint                          # repository lint checks
make verify                        # build + test-core + lint
open build/DerivedData/Build/Products/Debug/FlexBar.app
```

### Project Structure

- `App/` — macOS app target (`FlexBar`): menu bar host, coordinator, system observers, SwiftUI Settings & onboarding UI,
  and localized resources (`App/Resources/Localizable.xcstrings`).
- `Core/` — Swift package (`FlexBarKit` & `FlexBarKitTests`):
  - `System/` — coordinate conversion, active-Space status bar scanning, Accessibility matching, synthetic `⌘`-drag
    engine, on-demand icon snapshotter, and permission checks.
  - `Engine/` — state machine, section memory & ordering, control-order guard, layout planner, and logging.
  - `Storage/` — `UserDefaults` persistence for remembered sections, Hidden order, and preferences.

### App Identity

- **App name**: `FlexBar`
- **Bundle ID**: `com.aououou.FlexBar`
- **Local signing identity**: `FlexBar Local Signing` (self-signed, local development only)

## Acknowledgments

- [Frost](https://github.com/frostbar/frost) — Referenced for macOS 26 status bar scanning, synthetic `⌘`-drag rearrangement, on-demand icon preview capture, Settings layout design, and local signing/lint scripts.
- [Ice](https://github.com/jordanbaird/Ice) — Inspired the three-section (*Visible*, *Hidden*, *Always Hidden*) menu bar organization model and open-source macOS menu bar manager concepts.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) — Used to generate the Xcode project from `project.yml`.

## License

FlexBar is released under the [MIT License](LICENSE).
