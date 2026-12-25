# Ferry

Browse an Android phone from your Mac and drag files both ways. Native SwiftUI, no dependencies, nothing to install on the phone.

```bash
./build.sh && open build/Ferry.app    # needs Xcode, runs on macOS 15+
```

On the phone: unlock it, tap the "Charging this device via USB" notification, choose **File transfer**.

## Development

```bash
swift test                                                # no phone needed
FERRY_LIVE=1 swift test --filter LiveTests                # real phone, works in its own temporary folder
./build.sh debug && open build/Ferry.app --args --demo    # simulated phone (add --locked for a locked one)
```

| Where | What |
| --- | --- |
| `Sources/MTPKit` | The MTP protocol, USB access, copying. No UI. |
| `Sources/Ferry` | The app. |
| `Sources/MTPKit/SimulatedPhone.swift` | A phone backed by a folder, debug builds only. Follows the packet rules in Android's `MtpServer.cpp` and `MtpFfsHandle.cpp`. |

## Why it's built this way

- **macOS takes the phone first.** `ptpcamerad` and `mscamerad-xpc` claim anything camera-like, which includes Android phones. Ferry asks the kernel who holds the interface and ends that process only if it is one of those two system daemons, checked by path. macOS restarts them on demand. Any other app is named in the error instead.
- **Downloads are chunked** with Android's `GetPartialObject64`, 4 MB at a time. That gives clean cancelling, retries after a glitch, files over 4 GB, and browsing during a download.
- **Uploads are one transaction**, so browsing waits until the current file is sent.
- **Nothing half-finished looks finished.** Downloads use a temporary name until complete. Replacing a file on the phone sends the new one before deleting the old one.
- **Names from the phone are untrusted** and can't escape the destination folder.

## Sharing it

`build.sh` signs for this Mac only. To give it to others, use a Developer ID certificate and notarize:

```bash
SIGN_IDENTITY="Developer ID Application: …" ./build.sh
ditto -c -k --keepParent build/Ferry.app Ferry.zip
xcrun notarytool submit Ferry.zip --keychain-profile <profile> --wait && xcrun stapler staple build/Ferry.app
```

The Mac App Store isn't an option: its sandbox doesn't allow ending the camera daemons.
