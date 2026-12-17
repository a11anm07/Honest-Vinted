<div align="center">

<p>
  <img src="docs/media/logo.png" width="128" height="128" alt="Honest Vinted logo" />
</p>

<h1>Honest Vinted</h1>

<p><strong>True checkout prices, ad and tracker blocking, liquid-glass redesign and much more for the Vinted iOS app.</strong></p>

<p>An injected Objective-C library that can display the total price of an item including its cheapest shipping option before checking out, block ads & trackers, force the liquid-glass redesign and more!</p>

<p>
  <a href="https://github.com/Dan-Banfield/Honest-Vinted/actions/workflows/build.yml"><img src="https://github.com/Dan-Banfield/Honest-Vinted/actions/workflows/build.yml/badge.svg" alt="Build dylib" /></a>
  <img src="https://img.shields.io/badge/iOS-15.0%2B-007782" alt="iOS 15.0+" />
  <img src="https://img.shields.io/badge/arch-arm64-2C4A52" alt="arm64" />
  <img src="https://img.shields.io/badge/language-Objective--C-1C1C1E" alt="Objective-C" />
  <img src="https://img.shields.io/badge/runtime-no%20Substrate%20%2F%20ElleKit-1E7A4B" alt="No Substrate or ElleKit" />
</p>

<p>
  <img src="docs/media/menu-1.png" width="29%" alt="Honest Vinted settings menu showing the Prices switches" />
  &nbsp;&nbsp;
  <img src="docs/media/menu-2.png" width="29%" alt="Honest Vinted settings menu showing Feed, Privacy, and Liquid Glass switches" />
  &nbsp;&nbsp;
  <img src="docs/media/menu-3.png" width="29%" alt="Honest Vinted settings menu showing Sideloading fixes and Diagnostics controls" />
</p>

<p><sub>In-app settings screen on iOS 27.2 (hold the Home tab to open).</sub></p>

</div>

## Download dylib

[Download `HonestVinted.dylib` (GitHub Actions artifact)](https://github.com/Dan-Banfield/Honest-Vinted/actions/runs/48595139097/artifacts/16426654294)

Unzip the archive to get `HonestVinted.dylib` (arm64, iOS 15.0+, ad-hoc signed, built from commit `96beb5a`). GitHub requires signing in to download workflow artifacts, and this artifact expires on 10 March 2027. For a newer build, or the `HonestVinted-debug-dylib` build with diagnostic features, download from the latest [Build dylib](https://github.com/Dan-Banfield/Honest-Vinted/actions/workflows/build.yml) run.

## App tweaks
1. Checkout totals on listing cards
2. Quieter feeds, blocked SDKs, and Liquid Glass
3. In-app menu, sideload fixes, and diagnostics

## Hold the Home tab for half a second to open the full-screen tweak menu.
Price and feed changes take effect the next time you pull to refresh. Turning Liquid Glass or "Stay signed in" on or off applies after restarting Vinted. Pickup and drop-off QR codes are cached locally on disk so reopening them loads straight away. The Diagnostics section lets you show the floating `HV` counter badge in release builds as well as debug builds, copy a plain-text report to the clipboard, or clear the stored postage or QR code caches.
The iCloud crash guard stays active even when price rewriting is turned off. Keychain and app-group redirection stays on by default so you only need to sign in once after installing a re-signed build.

## Why I built Honest Vinted

Scrolling through Vinted makes cheap listings look far better than they are at checkout. An item tagged at £3 routinely comes to £6.50 once Buyer Protection and the lowest delivery fee get added, so comparing listings means tapping into each one individually and doing mental arithmetic.

Honest Vinted injects directly into the iOS app as a single dynamic library (`HonestVinted.dylib`). Before a feed page reaches the screen, it takes the seller's price (or your accepted offer when lower), adds Buyer Protection and the cheapest postage returned for your account and delivery address, and updates the card in place. When Vinted omits postage from the feed payload, the library fetches it using Vinted's own pricing service and saves the result locally for six hours. If postage cannot be confirmed for an item, that card is left alone so you never see an incomplete figure pretending to be a total.

Re-signing Vinted with a personal Apple ID also triggers two failures that have nothing to do with pricing. The app crashes immediately on launch without iCloud entitlements, and it signs you out on every restart because iOS blocks access to Vinted's original keychain group. Both fixes live inside the same library, with no dependency on Substrate or ElleKit, so it works with Sideloadly, Feather, eSign, TrollFools, or a jailbreak loader. On top of that, I added switches to hide promoted items, block ad and tracking networks, and turn on Vinted's iOS 26 Liquid Glass design.

## Under the hood

<p align="center">
  <img src="docs/media/architecture.png" width="100%" alt="Honest Vinted runtime architecture showing URLSession interception, ad/tracker blocking, bounded postage lookup, in-place JSON rewriting, launch sideload hooks, UIKit menu, diagnostics, and UILabel relabelling" />
</p>

## Quick start

Building locally requires macOS with Xcode and the iPhoneOS SDK installed:

```sh
git clone https://github.com/Dan-Banfield/Honest-Vinted.git
cd Honest-Vinted
make test && make dylib
```

This writes an ad-hoc signed `arm64` library targeting iOS 15.0+ to `build/HonestVinted.dylib`.

To install on a device:

1. Grab `HonestVinted.dylib` from the [Download dylib](#download-dylib) section (unzipped) or from your local `build/` folder.
2. Inject the dylib into your own decrypted Vinted IPA using Sideloadly (Advanced options, Inject dylibs), Feather, eSign, or TrollFools, then re-sign and install.
3. Sign in once after installing so tokens are stored under your app's keychain group.

## Commands

| Command | Output / effect |
| --- | --- |
| `make dylib` | Default target; builds ad-hoc signed `build/HonestVinted.dylib` (`-DHV_BADGE=0`) |
| `make dylib-debug` | Builds ad-hoc signed `build/HonestVinted-debug.dylib` (`-DHV_BADGE=1`) |
| `make test` | Compiles and runs `build/rewriter-tests` on macOS against `HVRewriter.m`, `HVQRCache.m`, and `HVBlocker.m` |
| `make clean` | Removes `build/` |

CI builds both dylib targets on every push and pull request via [.github/workflows/build.yml](.github/workflows/build.yml). Pushing a `v*` tag attaches `build/HonestVinted.dylib` to a GitHub release using the built-in `GITHUB_TOKEN`; no extra repository secrets or environment variables are needed.

Standalone Python 3 scripts for inspecting an `arm64` thin Mach-O binary (Swift `__swift5_fieldmd` layouts, ObjC selector cross-references, indirect stubs, Swift small strings, chained-fixup rebase pointers, and `cryptid` checks) live under `tools/re/`. Run them with `python3 -I tools/re/<script>.py ...`; see [tools/re/README.md](tools/re/README.md) for per-script arguments.

## Configuration

Every switch in the in-app menu reads and writes `NSUserDefaults` under Vinted's bundle domain (`lt.manodrabuziai.fr`). You can also toggle them externally, for example:

```sh
defaults write lt.manodrabuziai.fr HonestVintedDisabled -bool YES
```

| Key | Type | Default | Effect when changed |
| --- | --- | --- | --- |
| `HonestVintedDisabled` | `BOOL` | `NO` | Disables price rewriting and `total` relabelling (the CloudKit fix stays on) |
| `HonestVintedTotalEverywhere` | `BOOL` | `NO` | Places the checkout total on both the grey item line and the blue line |
| `HonestVintedKeepInclLabel` | `BOOL` | `NO` | Keeps `incl.` instead of relabelling rewritten totals to `total` |
| `HonestVintedNoLookup` | `BOOL` | `NO` | Turns off on-demand postage lookups; uses inline and cached postage only |
| `HonestVintedMode` | `NSInteger` | `0` | Rewrite mode: `0` minimal, `1` price only, `2` full |
| `HonestVintedShowPromoted` | `BOOL` | `NO` | Keeps promoted feed cards and the promoted wardrobes row |
| `HonestVintedNoQRCache` | `BOOL` | `NO` | Stops caching pickup and drop-off QR code responses and images |
| `HonestVintedAllowAds` | `BOOL` | `NO` | Allows requests to blocked ad-network hosts |
| `HonestVintedAllowTrackers` | `BOOL` | `NO` | Allows requests to blocked analytics and tracking hosts |
| `HonestVintedNoLiquidGlass` | `BOOL` | `NO` | Stops forcing `ios_liquid_glass_design_prod` to `YES` at launch (restart required) |
| `HonestVintedNoKeychainFix` | `BOOL` | `NO` | Disables keychain pointer rebinding and app-group fallback (restart required) |
| `HonestVintedShowBadge` | `BOOL` | `NO` | Shows the floating `HV` badge in release builds (`HV_BADGE=0`) |
| `HonestVintedHideBadge` | `BOOL` | `NO` | Hides the floating `HV` badge in debug builds (`HV_BADGE=1`) |

## Repository tree

```text
.
├── .github/workflows/build.yml   # macOS CI: host tests, release/debug arm64 builds, tag releases
├── Makefile                      # arm64 iOS dylib and macOS host test targets
├── docs/media/
│   ├── logo.png                  # Project icon
│   ├── architecture.png          # Runtime pipeline and hook overview
│   ├── menu-1.png                # Settings menu: Prices
│   ├── menu-2.png                # Settings menu: Feed, Privacy, Appearance
│   └── menu-3.png                # Settings menu: Sideloading fixes, Diagnostics
├── src/
│   ├── Tweak.m                   # Constructor entry point, URLSession hooks, lookup scheduler
│   ├── HVRewriter.h              # Public interface for JSON rewriting and postage cache
│   ├── HVRewriter.m              # Card matching, decimal totals, offer handling, promoted filter
│   ├── HVQRCache.h               # Public interface for pickup/drop-off QR & PDF cache
│   ├── HVQRCache.m               # Pure-Foundation disk/memory cache and mutation invalidation
│   ├── HVBlocker.h               # Host-classification declaration
│   ├── HVBlocker.m               # Ad/tracker suffix lists and allowlist
│   ├── HVLabels.m                # UILabel setText: / setAttributedText: relabelling
│   ├── HVMenu.m                  # Long-press Home tab UIKit settings screen
│   ├── HVDiagnostics.h           # Diagnostics counters and overlay declarations
│   ├── HVDiagnostics.m           # Floating passive-window pill and sanitised report builder
│   ├── KeychainFix.m             # App-bundle Mach-O SecItem* rebinding and app-group fallback
│   └── SideloadFixes.m           # Entitlement check and HVStubCKContainer launch guard
├── tests/
│   └── RewriterTests.m           # macOS unit tests for HVRewriter, HVQRCache, and HVBlocker
└── tools/re/                     # 10 stdlib-only Python 3 Mach-O inspection scripts + README
```

## Credits

Built by [Dan Banfield](https://github.com/Dan-Banfield).
