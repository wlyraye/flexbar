<p align="center">
  <img src="App/Resources/Assets.xcassets/AppIcon.appiconset/icon_256.png" width="128" height="128" alt="FlexBar app icon" />
</p>

<h1 align="center">FlexBar</h1>

<p align="center">
  A lightweight, native menu bar manager for macOS 26. It hides rarely used menu bar icons and expands them back into the menu bar inline with a single click.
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

> [!NOTE]
> Prebuilt releases are coming soon. In the meantime, you can [build FlexBar from source](#building-from-source) below.

Once releases are published:

1. Download the latest `FlexBar-vX.Y.Z.dmg` from [GitHub Releases](https://github.com/wlyraye/flexbar/releases/latest).
2. Open the disk image and drag **FlexBar.app** into your **Applications** folder.
3. Launch **FlexBar** from Applications (or Spotlight). It lives in the menu bar with no Dock icon.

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
