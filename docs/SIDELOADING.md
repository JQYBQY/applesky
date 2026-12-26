# Sideloading AppleSky

`build/AppleSky-<version>-<build>.ipa` (e.g. `AppleSky-0.2.0-1.ipa`) is an **unsigned** IPA.
The filename is read back out of the built binary, so it always matches what the app reports in
**Settings → About** — and the running version also appears at the bottom of the account panel.

Being unsigned is intentional: sideload tools re-sign it with *your* Apple ID on your own machine,
which is what makes it installable on your phone. You never hand your credentials to anything
else, and no paid developer account is required.

Build it yourself any time with:

```bash
./scripts/build-ipa.sh
```

Each release increments the patch version and build number in `project.yml`.
For a separate signing workflow, run `./scripts/build-ipa.sh --version-only`
once before committing the update. Build that commit with its recorded version.

To stamp a specific version on a release build:

```bash
MARKETING_VERSION=0.3.0 BUILD_NUMBER=2 ./scripts/build-ipa.sh
```

## Requirements

- **iPhone running iOS 26 or later.** AppleSky uses iOS 26 SwiftUI APIs (Liquid Glass, the new tab
  bar, scroll visibility) and will not install on earlier versions. iPhone 11 and later can run iOS 26.
- An Apple ID (free is fine).

## One caveat: the share extension

AppleSky ships a share extension so you can post a link or some images straight from another app.
It reads your signed-in account out of a **shared Keychain group**, which needs the Keychain
Sharing entitlement.

Free Apple IDs don't get that entitlement, and sideload tools strip entitlements they can't sign
for. Nothing breaks: the app installs and works exactly the same, and the share extension opens
and says it can't find an account instead of failing silently. If you sideload with a **paid**
developer account, or install a TestFlight/App Store build, sharing works.

## Option 1 — Sideloadly (simplest, needs a Mac/PC each time)

1. Install [Sideloadly](https://sideloadly.io).
2. Plug in your iPhone, open Sideloadly, drag `AppleSky.ipa` in.
3. Enter your Apple ID, click **Start**. Enter your device passcode if prompted.
4. On the iPhone: **Settings → General → VPN & Device Management** → tap your Apple ID →
   **Trust**.

## Option 2 — AltStore / SideStore (re-signs over the air)

1. Set up [AltStore](https://altstore.io) (or [SideStore](https://sidestore.io)) with AltServer.
2. Copy `AppleSky.ipa` to your iPhone (AirDrop or Files).
3. In AltStore: **My Apps → +** → pick `AppleSky.ipa`.
4. AltStore refreshes the app automatically while your computer is on the same network.

## Option 3 — Xcode direct install (no IPA needed)

If your Apple ID is signed into Xcode, this is the least fussy route for your own device:

1. `xcodegen generate && open AppleSky.xcodeproj`
2. Select the **AppleSky** target → **Signing & Capabilities** → check *Automatically manage
   signing* and pick your Personal Team. Xcode will suggest a unique bundle ID if needed.
3. Plug in the iPhone, select it as the run destination, press **⌘R**.

## The 7-day thing

Apps signed with a **free** Apple ID expire after **7 days** and you can have 3 sideloaded apps at
once. AltStore/SideStore re-sign automatically before expiry; with Sideloadly you re-install
manually. A paid developer account ($99/yr) extends this to a year.

Re-signing does **not** lose your data — but if a tool **deletes the app first** (or changes the
bundle identifier), iOS treats it as a fresh install and you sign in again. Install the new IPA
*over* the existing app (Sideloadly/AltStore update, not delete-then-install).

Sessions are stored in the Keychain **and** mirrored into an on-device vault in the app container,
so a re-sign with a different certificate can still restore your accounts as long as the app data
wasn't wiped.

## Does OAuth still work after re-signing?

Yes. Sign-in uses `ASWebAuthenticationSession` with the custom scheme `io.github.jqybqy`, which is
declared in the app's `Info.plist` and is independent of the signing identity or bundle ID. Tools
that rewrite the bundle ID leave URL schemes intact.

Your tokens and DPoP keys live in the app's Keychain entry (and the session vault). Changing the
signing team changes the keychain access group; the vault is what brings the session back.

## Verifying what you're installing

```bash
unzip -l build/AppleSky-0.2.0-1.ipa | head
lipo -info build/Payload/AppleSky.app/AppleSky   # arm64
```

The IPA contains only `Payload/AppleSky.app` — a single arm64 binary, the compiled asset catalog,
and `Info.plist`. No frameworks, no third-party code, ~1.5 MB.
