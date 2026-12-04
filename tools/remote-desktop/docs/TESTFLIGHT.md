# TestFlight

The iOS app goes to the owner's devices through TestFlight. The owner decided on 2026-12-03 (M4 Q6) to set this up early so iOS changes reach the phone without a cable.

## One-time setup (owner)

1. App Store Connect → Apps → + → New App (done 2026-12-04 as **Tandem Remote Desktop**, iOS only). Platform iOS, bundle ID `com.malcomjones.remotedesktop`, SKU `remotedesktop-ios`. The name has to be unique in the store, and it can be changed later.
2. After the first upload has processed: TestFlight → Internal Testing → + → add yourself, then add the build.
3. On the iPhone and iPad: install TestFlight and accept the invite.

The bundle ID stays `com.malcomjones.remotedesktop` (owner decision, 2026-12-04). Renaming the app changes only the display name (`INFOPLIST_KEY_CFBundleDisplayName`) and the App Store Connect name.

## Uploading a build

```
scripts/testflight.sh              # archive (Release) and upload
scripts/testflight.sh --no-upload  # archive and export an .ipa only
```

- Signing is automatic. Distribution uses Xcode's cloud-managed Apple Distribution certificate, so none is installed on the Mac. The upload uses the Apple account signed in to Xcode.
- The build number is the UTC time (`yyyyMMddHHmm`); the version is `MARKETING_VERSION`.
- `ITSAppUsesNonExemptEncryption = NO`: the app uses only the system's TLS (QUIC with TLS 1.3), which is exempt. TestFlight therefore doesn't ask about export compliance for each build.
- The app icon is a placeholder until the name is settled.
