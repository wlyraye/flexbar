# FlexBar

A small, personal menu bar manager for macOS 26. It hides rarely used menu bar icons and expands them back into the
menu bar with one click on the FlexBar icon.

FlexBar is a personal project. It is not distributed publicly and has no accounts, analytics or ads.

## Status

Early development. This is the first FlexBar version (`v0.1.0`); the Git history starts at this snapshot and does not
include any external history. The app identity, bundle ID and signing identity are FlexBar, while some internal names
still use legacy identifiers. Those will be renamed separately once the feature work settles.

## Requirements

- macOS 26
- Xcode 26.2 (Swift 6.2.3)
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)

This fork builds and runs with Xcode 26.2 on macOS 26.2. Two small Swift 6.2 compatibility fixes are already in the
tree.

## Build and run

```sh
./scripts/create-signing-cert.sh   # once: creates and trusts "FlexBar Local Signing"
make build                         # Debug build in build/DerivedData
make test-core                     # core package tests (721 tests / 88 suites)
make lint
make verify                        # build + test-core + lint
open build/DerivedData/Build/Products/Debug/FlexBar.app
```

The app is an accessory (`LSUIElement`) app: it has no Dock icon and lives in the menu bar.

## Development handoff

`main` is the only long-lived branch. The private remote is [`origin`](https://github.com/wlyraye/flexbar); there is
no other remote. Read [HANDOFF.md](HANDOFF.md) before starting work and update it before stopping. The handoff protocol
is in [AGENTS.md](AGENTS.md); both DSH and Codex read that file.

Run `make verify` and leave `git status` clean before handing the repository to the other agent. Never run two agents
against the same checkout at the same time; use a separate `git worktree` for parallel work. Push `main` to `origin`
before stopping; tag releases as `vX.Y.Z`.

## Permissions

- **Accessibility** — optional; used by the Settings layout editor to identify and move icons.
- **Screen Recording** — optional; shows real icon images in Settings instead of app icons.

Hiding and showing icons themselves needs no permissions. Hold ⌘ and drag icons in the menu bar to move them into or
out of FlexBar; Always Hidden is arranged only in Settings.

## Identity

- App name: `FlexBar`
- Bundle ID: `com.aououou.FlexBar`
- Version: `0.1.0`
- Signing: `FlexBar Local Signing` (self-signed, local only)

## License

MIT. See [LICENSE](LICENSE).
