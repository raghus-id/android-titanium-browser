# microG sync build

An optional build that gets Google account sign-in and Chrome Sync working without Google's
OAuth client, by taking accounts and tokens from a microG GMS replacement instead.

Taken from [microg-ungoogled-chromium-android](https://github.com/bearinmindcat/microg-ungoogled-chromium)
(which builds 155.0.8059.39), rebased here onto the Chromium version this repo tracks.

## Building

```shell
MICROG=1 ./build.sh
```

Or dispatch the **Build** workflow with **Build with microG sync support** checked. The result is
`<version>-microg-<abi>.apk`, installed alongside the normal build because it uses the
`io.github.jqssun.helium.microg` package name.

## What it changes

| Patch | Effect |
| --- | --- |
| `0001-microg-account-manager-delegate` | `MicroGAccountManagerDelegate`: accounts from microG's provider, tokens via `GoogleAuthUtil` |
| `0002-signin-manager-email-fallback` | matches accounts by email when the Gaia ID differs, which microG does |
| `0003-native-account-consistency` | reconciles the account cookie jar so microG accounts get a Multilogin |
| `0004-trusted-vault-backend` | trusted-vault backend that sync encryption can use, and suppresses the "verify it's you" error microG cannot satisfy |

On top of the patches, the build re-enables what Vanadium removes — the sign-in preference
defaults, the account/sync settings entries — and drops the patch that stubs out `GaiaAuthFetcher`,
because the account reconcilor reads the cookie jar through it. `patch.sh` adds the manifest
entries: the `app.revanced.android.gms` query, and the metadata naming `com.android.chrome` as this
app's identity when requesting tokens.

## Requirements

- Install [ReVanced microG](https://github.com/ReVanced/GmsCore) (`app.revanced.android.gms`).
  No root, custom ROM or signature spoofing is needed: this build talks to microG directly rather
  than impersonating Play Services at the ROM level.
- Sign in through Chrome's settings once microG holds a Google account. Tokens are issued under
  Chrome's identity, so treat this as unsupported use of Google's services.

## Not included

- The profile avatar decoder patch (`Add-native-image-decoder-for-profile-icons`), which only
  replaces the text monogram on the account chip.
- The package rename patch, handled by `chrome_public_manifest_package` in `args.gn` instead.

## Caveats

The patches are rebased by inspection against the target Chromium sources, not by a full build:
each new class was checked against the interfaces it implements, but no APK has been compiled from
this tree. microG's token plumbing also breaks periodically when Google changes its side.
