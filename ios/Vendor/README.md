# LFLiveKit (Rigatta vendor)

Pre-patched **LFLiveKit 2.6** for RTMP streaming. Replaces CocoaPods trunk `LFLiveKit ~> 2.6` and removes ~350 lines of `post_install` patching in the app `Podfile`.

## Update upstream

```bash
cd plugins/rtmp_broadcaster/ios
rm -rf Vendor/LFLiveKit
git clone --depth 1 https://github.com/LaiFengiOS/LFLiveKit.git Vendor/LFLiveKit
rm -rf Vendor/LFLiveKit/.git
ruby scripts/apply_lflive_rigatta_patches.rb Vendor/LFLiveKit/LFLiveKit
```

Commit `Vendor/LFLiveKit` in the `flutter_rtmp_broadcaster` repo, then bump the submodule pointer in `rigatta-client`.
