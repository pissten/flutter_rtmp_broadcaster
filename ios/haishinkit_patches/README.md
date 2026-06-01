# HaishinKit go2rtc patch (iOS RTMP)

go2rtc sends RTMP `onStatus` with only `code` (no `level`). Stock HaishinKit then:

1. Fails to build `RTMPStatus` → treats publish as `requestFailed`
2. Never calls `outgoing.startRunning()` → `pushV(in=0 out=0)` even after «publish ok»

## Apply before Xcode build

The vendored HaishinKit lives inside the SPM package:

`plugins/rtmp_broadcaster/ios/rtmp_broadcaster/vendor/HaishinKit.swift`

(Flutter copies this folder into `ios/Flutter/ephemeral/Packages/.packages/rtmp_broadcaster/` on build.)

```bash
ruby plugins/rtmp_broadcaster/ios/scripts/apply_haishinkit_go2rtc_patch.rb
```

Or pass explicit SPM checkout:

```bash
ruby plugins/rtmp_broadcaster/ios/scripts/apply_haishinkit_go2rtc_patch.rb \
  ~/Library/Developer/Xcode/DerivedData/Runner-*/SourcePackages/checkouts/HaishinKit.swift
```

The script patches:

- `RTMPStatus.swift` — parse `code` without `level`, unwrap AMF optionals
- `RTMPStream.swift` — `rigattaForceStartPublishing`, deferred `onMetaData`, serial A/V output, fire-and-forget FCPublish

Full write-up: rigatta-client [`docs/IOS_HAISHINKIT_GO2RTC.md`](../../../../docs/IOS_HAISHINKIT_GO2RTC.md).

Then **Product → Clean Build Folder** and **Run**.

## Expected log after patch

```
[RIGATTA-HK2] publish response code=NetStream.Publish.Start
[RIGATTA-HK2] wire video-seq pktType=0 bytes=...
[RIGATTA-HK2] wire audio-seq pktType=0 bytes=...
[RIGATTA-HK2] wire onMetaData sent (avc+aac-seq) ...
```
