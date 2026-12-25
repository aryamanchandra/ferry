# Ferry

Browse an Android phone from your Mac over USB and drag files both ways. There's nothing to install on the phone.

[Download for macOS 15 or later](https://apps.aryamanchandra.com/ferry), for Apple silicon and Intel.

1. Connect the phone with a USB cable and unlock it.
2. Tap its "Charging this device via USB" notification and choose **File transfer**.
3. Drag files between Ferry and Finder.

## How it works

- **Files over 4 GB copy in full,** and you can keep browsing while files are saved to the Mac.
- **Nothing half-finished looks finished.** A download keeps a temporary name until all of it has arrived.
- **Replacing is safe.** The new file is sent to the phone before the old one is deleted.
- **It takes the phone back from macOS.** The camera services `ptpcamerad` and `mscamerad-xpc` hold any Android phone they see. Ferry ends one only if it is holding your phone, and macOS starts it again when needed. If another app has the phone, Ferry tells you which one.

## Privacy

Ferry has no network code. Files only move between your phone and your Mac.

## Limits

- It's new, and so far only tested with a Nothing phone on macOS 27. If yours misbehaves, please open an issue with the phone's model.
- The cable has to carry data. Some only charge.
- You can't open other folders while a file is being sent to the phone.
- Android hides some folders, such as other apps' data in `Android/data`.
- Quit Android File Transfer if you have it. Only one app can use the phone at a time.

## Build

Needs Xcode. There are no dependencies.

```bash
./build.sh install   # build, copy to /Applications and open
./build.sh           # build only
swift test           # uses a simulated phone
FERRY_LIVE=1 swift test --filter LiveTests     # uses the connected phone, in a temporary folder. FERRY_LIVE=big adds a 4 GB file
./build.sh debug && open build/Ferry.app --args --demo   # try the app without a phone
```

`./release.sh` makes the installer. `./release.sh --notarize` makes the one to share, using the developer account you're signed in to in Xcode.

`Sources/MTPKit` has the MTP protocol, USB access and copying. `Sources/Ferry` is the app. `SimulatedPhone.swift` follows the packet rules in Android's own `MtpServer.cpp` and `MtpFfsHandle.cpp`.

## Licence

[MIT](LICENSE)
