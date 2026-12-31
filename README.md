<p align="center"><img src="Images/icon.png" width="128" alt=""></p>

<h1 align="center">GlassMTP</h1>

<p align="center">Your Android phone on your Mac: files, photos, messages, notifications, contacts and screen,<br>by USB cable or encrypted Wi-Fi.</p>

<p align="center"><a href="https://github.com/hazinshereef/GlassMTP/releases/latest"><b>Download the latest version</b></a></p>

![Home, with the phone's battery, storage, folders, photos, messages and notifications](Images/home.jpg)

## What it does

- **Files**: copy both ways between Mac and phone, by cable or over Wi-Fi, with folders side by side, drag and drop and search.
- **Gallery**: every photo and video by day, month or album. "Get New Photos" copies only what isn't on your Mac yet.
- **Messages**: read, search, send and delete text messages, choose the SIM, and copy login codes with one click.
- **Notifications**: reply, press their buttons, snooze or dismiss them from the Mac.
- **Phone screen**: see and control the phone with the Mac's mouse and keyboard.
- **Contacts**: add, edit and delete.
- **Several phones** at the same time, with a quick switch between them.
- **Private**: phone and Mac talk to each other directly and encrypted over Wi-Fi. There is no account and no server in between.

## Pictures

| Gallery | Files |
| --- | --- |
| ![Photos by day](Images/gallery.jpg) | ![A Mac folder beside the phone's storage](Images/files.jpg) |
| **Messages** | **Phone screen** |
| ![A conversation, with a button to copy a code](Images/messages.jpg) | ![The phone's screen beside its notifications](Images/screen.jpg) |

It comes in light and dark, with a choice of background colours:

![Home in the light theme](Images/home-light.png)

The pictures show demo mode, with made-up photos and messages.

## Installing

You need a Mac with Apple silicon and macOS 26 or later. The phone app needs Android 14 or later.

1. Download `GlassMTP.zip` from the [latest release](https://github.com/hazinshereef/GlassMTP/releases/latest), open it, and move GlassMTP to the Applications folder.
2. Open it. macOS blocks the first start because the app isn't registered with Apple. Go to System Settings, Privacy & Security, and click "Open Anyway".
3. Connect the phone with a USB cable, unlock it, tap its USB notification and choose File transfer. Files and photos work now.
4. For messages, notifications, contacts and Wi-Fi, click "Link over Wi-Fi…" in the menu beside the phone's name. It puts the phone app, GlassMTP Link, on the phone and shows a code to scan.

The phone's screen also needs USB debugging on the phone and Android's platform tools (`adb`) on the Mac.

## Home and Gallery

Home shows the phone's battery and storage, shortcuts to its folders, recent photos, unread messages and the latest notifications. Files dropped on it go to the phone's Download folder. Recent photos, the folders and the Phone Screen button can be hidden in Settings. "Get New Photos" copies what isn't on this Mac yet: it asks once from which day on, and keeps a list of copied photos in `~/Library/Application Support/GlassMTP/copied-photos.txt`.

The Gallery shows every photo and video in the phone's DCIM, Pictures and Movies folders, by day, month or album. It starts with 20 photos per album and the newest 100, and reads on while you scroll. Click a photo to open it. The round tick selects it, and from then on clicks select more, Shift-click selects everything in between and Esc clears the selection. Over Wi-Fi, the phone app describes each folder in one go. By cable, big folders are read bit by bit, and completely if the phone does not number its files by age.

## Files

A click opens a file or folder in the grid, and the round tick selects it, as in the Gallery. The list opens with a double-click. The bar at the bottom copies or deletes what is selected. "Mac Folder" in the toolbar hides the Mac side. The bar then shows where copies go.

## Look and settings

The Settings page (⌘,) has the theme (Light, Dark or Automatic), the background colour, what Home shows, copying, Mac notifications, linked phones and About. With Reduce Transparency on in macOS, plain panels replace the glass.

## Wi-Fi, messages, notifications and contacts

“USB Cable Only” on the Files and Transfers pages keeps files and photos off Wi-Fi: GlassMTP then asks for the cable, while messages, notifications, contacts and the phone's screen still work without it. Turning it on reminds you to choose File transfer on the phone, unless the cable already works.

“Turn On File Transfer” appears when the phone is locked or only charging. It switches the phone's USB mode until the cable is pulled, and needs USB debugging allowed for this Mac. A locked phone still has to be unlocked.

`Android/` is a small companion app, GlassMTP Link (Android 14 or later). GlassMTP carries its installer. With USB debugging allowed, "Install on Phone" in "Link over Wi-Fi…" or in Settings installs or updates it over the cable; without it, GlassMTP copies the installer to the phone. `build.sh` always packs the newest version. The two find each other on the same Wi-Fi, or when the Mac has joined the phone's hotspot. Connections use TLS 1.3, and both sides prove they know a secret that was exchanged with a one-time code. The Mac shows that code as a QR code for the phone app to scan, which changes every minute and stops after five, or it can be typed from the phone. The phone asks before linking a Mac, and the Mac remembers the phone's certificate, so it says nothing to other devices. The phone app only answers addresses on the local network, not over mobile data or a VPN, and only listens while a Mac is linked or a code is in use.

Messages can be searched by name, number and the newest text of each conversation, and filtered to unread ones. A login code in a message gets a button that copies it.

Picture messages and RCS chats can't be read by other apps on Android. They only show up as notifications.

Keep `Android/signing.keystore`: Android only installs updates signed with the same key. A copy and its password are in `~/Library/Application Support/GlassMTP/Signing key backup`. Back that folder up and never share it: whoever has both can make updates that phones accept.

The Mac asks the phone for its battery and storage every two minutes over Wi-Fi, so that an idle connection hardly keeps the phone awake.

## The phone's screen

The Screen page shows the phone's screen and controls it with the Mac's mouse and keyboard, over the USB cable, or over Wi-Fi when there is no cable. It needs USB debugging on the phone and Android's platform tools (`adb`) on the Mac, which Android Studio brings along. The phone's own screen goes dark once it is unlocked. The phone locks when you leave the page for half a minute, or after ten minutes without input. Apps that forbid screenshots show black.

Clicking a phone notification opens it there. GlassMTP Link 1.5 or later opens the exact page; without it, only the app opens.

Wi-Fi uses Android's Wireless debugging, which is encrypted. “Use Without Cable…” on the Screen page grants GlassMTP Link 1.6 or later the permission to change protected settings (`WRITE_SECURE_SETTINGS`); it only uses it to turn Wireless debugging on while the page is open, and off afterwards. If the phone was allowed with “Always allow from this computer” over the cable, no pairing code is needed. GlassMTP checks the phone's serial number before it shows anything, and never uses the older, unencrypted `adb tcpip`.

`Support/scrcpy-server` is the phone part of [scrcpy](https://github.com/Genymobile/scrcpy) 5.2 (Apache License 2.0, in `Support/scrcpy-LICENSE.txt`), unchanged. Its messages differ between versions, so `MirrorCodec.swift` must be updated together with it. GlassMTP puts it on the phone while mirroring and it removes itself.

## Building

    Android/build.sh    # builds the phone app with Android Studio's tools
    Android/test.sh     # prepares the phone app's server for `swift test`
    ./build.sh          # builds build/GlassMTP.app, signed with your Apple certificate if there is one
    rm -rf /Applications/GlassMTP.app && mv build/GlassMTP.app /Applications/   # installs it; quit GlassMTP first
    swift test          # runs the engine and queue against a simulated phone

Try the interface without a phone, with any folder open on the Mac side:

    ./build.sh debug && open --env GLASSMTP_DEMO="$HOME/Downloads" build/GlassMTP.app

Quit OpenMTP first: only one app can use the phone at a time.

## Updates

GlassMTP asks GitHub once a day for a newer release (can be turned off in Settings) and installs it when you click "Install and Reopen", never by itself. Each download needs a signature from a key that only the developer has, and has to be a newer GlassMTP. Otherwise nothing is replaced.

To release a version:

1. Once: put `owner/name` of the GitHub repository in `GlassMTPRepository` and the output of `swift Support/sign.swift key` in `GlassMTPUpdateKey`, both in `Support/Info.plist`. The private key is in `~/Library/Application Support/GlassMTP/Update key`. Back it up and never share it: without it, installed copies accept no more updates.
2. Raise both version numbers in `Support/Info.plist`, and in `Android/AndroidManifest.xml` if the phone app changed.
3. Run `./release.sh`, then make a GitHub release with the tag `v` and the version, and add the two files from `build/release`.

Without a Developer ID certificate from Apple, macOS blocks the first start of a downloaded copy until it is allowed in System Settings, Privacy & Security, and may ask for the keychain again after an update.

## Several phones

Link or plug in as many Android phones as you like. All of them stay connected, and copies go on in the background. With more than one, a list at the bottom of the sidebar chooses the one on screen (also Control-1, Control-2 and so on). "Add Another Phone…" is in the menu beside the phone's name. When a phone that may already be linked is plugged in for the first time, GlassMTP asks whether it is the same one.

## Managing the phone from the Mac

- Photos: select them in the Gallery and press Delete, or use the trash button there or in the viewer. They are gone for good, as with files.
- Contacts: add, edit and delete, once "Editing contacts" is on in GlassMTP Link (1.3 or newer). Changes also reach the account the contact is synced with.
- Messages: a new message suggests contacts as you type, and opens the conversation you already have with them. The trash button at the top right of a conversation deletes the messages you select, or all of it. The checklist button above the list deletes several conversations at once. Opening a conversation marks it as read on the phone. Android only lets the phone's own messages app change messages, so GlassMTP Link presses "Mark as read" on the notification, which needs Notifications to be on and the notification to still be there. To mark messages without a notification, and to delete messages, allow it once over the cable: `adb shell appops set app.glassmtp.link WRITE_SMS allow`.
- SIM cards: once "SIM cards" is on in GlassMTP Link (1.4 or newer), the sidebar shows the signal of each SIM. With two SIMs, choose beside the text field which one sends. It starts on the SIM the conversation last used.
- Notifications: reply, press their buttons, snooze, dismiss one or clear all. Buttons that would open an app on the phone are left out.

## License

Made by Hazin Shereef. MIT, see `LICENSE`. scrcpy's server and the QR code reader of [ZXing](https://github.com/zxing/zxing) 3.5.0 in the phone app are under the Apache License 2.0, whose text is in `Support/scrcpy-LICENSE.txt`.
