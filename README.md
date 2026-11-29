# Z-Browser

> Z-Browser is a personal fork of [Z-Sync](https://github.com/Kjell6/Z-Sync) by Kjell Behrends. It is not affiliated with, endorsed by, or an official product of Zen Browser, Z-Sync, Proton or Raindrop.io.

Z-Browser is a private iOS browser that stays in sync with [Zen Browser](https://zen-browser.app). It keeps Z-Sync's Firefox Sync core (your Zen spaces, tabs and essentials on the phone) and grows the quick browser into a full browser.

There is no App Store build. CI builds an **unsigned `.ipa`** on every push, and you sign and sideload it yourself. See [Installing](#installing).

## What it does that most browsers don't

**Privacy and blocking**
- **Browser-only VPN.** Only the browser's traffic goes through your WireGuard servers (Proton VPN configs, added from Files, the clipboard or a QR code). The rest of the phone stays on your normal connection. Servers are grouped in profiles, each with automatic fallbacks, and you switch profiles from the page menu. If no server answers, the VPN turns off and tells you, instead of letting traffic out unprotected.
- **uBlock Origin-grade ad blocking on WebKit.** It uses uBlock Origin's own lists, EasyList, EasyPrivacy, Peter Lowe's and HaGeZi's lists, all converted to WebKit content rules. Hiding rules and uBO's scriptlets run through [Brave's adblock-rust](https://github.com/brave/adblock-rust). The lists update daily in the background.
- **Popup and redirect blocking.** It blocks windows and redirects that a page opens without a tap, ad popups matched by the lists, and app links that would open another app without asking. Those ask first, in a small notice that's easy to ignore.
- **Per-site switches** for ads, trackers and cookie banners, and a count of what was blocked on the page.
- **Private tabs** with their own section, separate website data for each tab, and an optional Face ID lock.

**Your Zen, on the phone**
- **Firefox Sync** for Zen spaces, tabs and essentials, inherited from Z-Sync.
- **Send to Device.** Send a page to Firefox or Zen on your computer, and receive tabs sent from them.
- **Share into Z-Browser** from any app.

**Browsing**
- **Essentials:** the browser's own pinned sites, in a bar at the top of the tab overview. A tile opens its page, ⟳ puts it back to its saved address, and they reset when the app quits. Up to 20, paging row by row.
- **Safari-style tab overview** that you can rearrange by dragging, with live animations that follow the display's refresh rate.
- **Add to Home Screen** as a fullscreen web app, without Apple's browser entitlement, through a Web Clip profile.
- **Fullscreen mode**, and on iPad desktop sites by default, keyboard shortcuts and pointer hover.
- **iPhone Duo compatible.** Layouts follow the window, and on iOS 27.1 the tab grid lays its columns out around the fold. This is built from Apple's iOS 27.1 layout APIs but hasn't been tried on a real iPhone Duo: there was no device to test it on, so how it behaves around the fold is untested. The rest of the app runs the same on any iPhone.
- **Translate pages** with Apple's on-device translation, **dark mode for websites** with Dark Reader, a reader view, page zoom and history.
- **Raindrop.io:** one-tap bookmark into a chosen collection, and your Raindrop bookmarks inside the browser.
- **Downloads panel**, with a default save folder you choose in Files.
- **Backups:** export, import, and automatic daily, weekly or monthly backups to a folder. With a password, a backup also includes sign-ins, VPN configs, cookies, history and private tabs, encrypted with AES-GCM.

## Installing

1. Open the latest successful run of **iOS unsigned IPA** in [Actions](../../actions) and download `ZenCompanion-unsigned-<sha>.ipa`.
2. Sign and install it with a sideloading signer.
3. If your signer offers an option like *Fix Files import (App ID)*, turn it on. Without it, iOS won't let the app open files or folders you pick in Files, so custom download folders and adding VPN configs from Files won't work.

The app needs iOS 17 or later. CI builds with Xcode 27.1.

## Repo

| Path | What |
| --- | --- |
| `ios/` | The SwiftUI app (`ios/project.yml` → XcodeGen). |
| `rust/zb-adblock/` | A small C interface to Brave's adblock-rust, built by CI as a static library. |
| `go/zbwg/` | wireguard-go in user space behind a local SOCKS5 proxy (the browser VPN), built by CI as a static library. |
| `scripts/` | Build helpers, such as converting uBlock Origin's scriptlets for adblock-rust. |
| `shared/contract/` | The sync spec and its golden JSON, from Z-Sync. |
| `android/`, `docs/`, `store-listings/` | Z-Sync's Android app, website and store listings, left as they were. Z-Browser's changes are iOS only. |

Dependencies are pinned and updated on purpose: uBlock Origin, adblock-rust, Dark Reader, wireguard-go, and the Xcode version used by CI.

## License

Z-Browser keeps Z-Sync's license: copyright (c) 2026 Kjell Behrends, [MIT License](LICENSE). Z-Browser's own changes are released under the same license.

Bundled or built-in third-party parts:
- [adblock-rust](https://github.com/brave/adblock-rust) by Brave: [MPL 2.0](https://www.mozilla.org/MPL/2.0/).
- [uBlock Origin](https://github.com/gorhill/uBlock) scriptlets and filter lists: [GPLv3](https://www.gnu.org/licenses/gpl-3.0.html). CI converts them from a pinned release.
- [EasyList](https://easylist.to) and EasyPrivacy: GPLv3 and [CC BY-SA 3.0](https://creativecommons.org/licenses/by-sa/3.0/).
- [HaGeZi's DNS blocklists](https://github.com/hagezi/dns-blocklists): GPLv3.
- [Peter Lowe's list](https://pgl.yoyo.org/adservers/), under its own terms.
- [Dark Reader](https://github.com/darkreader/darkreader): MIT.
- [wireguard-go](https://git.zx2c4.com/wireguard-go): MIT. Its gVisor network stack is Apache 2.0.
- DuckDuckGo's [autoconsent](https://github.com/duckduckgo/autoconsent) for cookie banners: MPL 2.0.
- Icons from Zen Browser: MPL 2.0.

[Privacy](docs/privacy.md)
