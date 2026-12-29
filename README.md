# Hvrizxn

Meet Hvrizxn: a semi-jailbreak, trying to maximize as much as possible. Hvrizxn is NOT a full traditional jailbreak; think of it as a semi-jailbreak but taken seriously. It is based on the recent Terminus exploit by the Terminus team (0xjohnny, @ecc521, forcequit, htrowii, weezerOSINT, and contributors), primarily being tested on iPhone 13 Pro on iOS 27.0.1. An iPhone 15-family port for 24A446 (iPhone15,4 / 15,5 / 16,1 / 16,2) has been added in source form only - see PORT_NOTES.md - and is not yet device-tested, so I still can't say it definitely works on an iPhone 15. Terminus supports all devices running iOS 27.0.1–27.2.1. However supported doesn't mean it will work. Basically, download the .ipa in the releases and enjoy.

## What it is

- **Terminus KRW only** — no ucred, SPTM, launchd or root-daemon tampering.
- Targets **mobile processes only** (SpringBoard, Preferences, apps, extensions).
- **TweakCore** replaces Cyanide-style RemoteCall with a KRW-backed executor and injection layer.
- **Fakeroot + `/var/jb` path-redirection shim** so traditional rootless `.deb` tweaks can be installed into `/var/mobile/TweakCore`.
- **Package manager** with preinstalled repositories; sharing a `.deb` into Hvrizxn opens its metadata page for installation.
- **Native vs rootless translation** — TweakCore-native packages skip translation; standard rootless packages are translated into the virtual `/var/jb` layout.
- **Watcher daemon** owns the Terminus KRW session, tries to run detached from the UI, and persists across SpringBoard restarts/crashes without rerunning the exploit.
- **Compatibility shims** for PreferenceLoader-style bundle filters, RocketBootstrap pass-through, libSandy, Safe Mode, and `DYLD_INSERT_LIBRARIES` SpringBoard `posix_spawn` injection.
- **Simulated resprings** kill and relaunch SpringBoard while keeping the TweakCore watcher/KRW session alive.

## Build

Requires Xcode and [xcodegen](https://github.com/yonaskolb/XcodeGen).

```sh
xcodegen generate
xcodebuild -project Hvrizxn.xcodeproj -scheme Hvrizxn \
  -configuration Release -sdk iphoneos -arch arm64e \
  -destination 'generic/platform=iOS' \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO build
```

The unsigned IPA is assembled by CI as `build/hvrizxn-version-1.ipa`.

## Credits

Terminus exploit and kernel primitive: Revealer-team/Terminus — 0xjohnny, @ecc521, forcequit, htrowii, weezerOSINT, and contributors. Additional Terminus credits: libgrabkernel2 by Alfie CG, XPF by opa334, darksword-kexploit-fun by wh1te4ever, Dopamine by opa334, libkrw by Siguza. Hvrizxn is separate from Cyanide and is licensed GPLv3 to match the vendored Terminus sources.
