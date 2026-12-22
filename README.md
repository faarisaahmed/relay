# Relay

Your WhatsApp chats on an iPhone, through a Mac that stays on. The Mac is a linked device, like WhatsApp Web. The iPhone app talks only to your Mac.

    iPhone app  <-- encrypted, on Wi-Fi or Tailscale -->  bridge on the Mac  <-->  WhatsApp

## Set up

1. **On the Mac:** run `./relay.sh setup`. It builds the bridge, keeps it running (also after a restart) and opens a page with two codes.
2. **Link WhatsApp:** in WhatsApp on your phone, open Settings > Linked Devices > Link a Device and scan the first code.
3. **Install the app** (below), open it and scan the second code.

> **Do step 2 while WhatsApp still opens on your phone.** WhatsApp also signs out linked devices when the main phone hasn't used WhatsApp for 14 days, so it has to keep opening on some phone.

`./relay.sh` lists the other commands. If WhatsApp ever refuses the bridge as outdated, run `./relay.sh update`.

## Put the app on the iPhone

Building needs a current Xcode, which doesn't run on macOS 13. Two ways:

**A. Build on GitHub, sign here.** `.github/workflows/build.yml` produces an unsigned `Relay.ipa`. Then, at developer.apple.com/account:

1. Identifiers: add an App ID with your own bundle ID and turn on Push Notifications.
2. Devices: add your iPhone's UDID.
3. Profiles: make an *iOS App Development* profile for that App ID, device and the certificate on this Mac.

Plug the phone in and run:

    brew install ideviceinstaller
    ios/install.sh Relay.ipa Relay.mobileprovision

iPhone will ask for Developer Mode (Settings > Privacy & Security). The app works until the profile expires; make a new one and run this again.

**B. On a Mac with a current Xcode.** Put your bundle ID and team in `ios/Signing.xcconfig`, open `ios/Relay.xcodeproj` and press Run.

## Make it yours

Settings > Customize in the app:

- **Look:** 11 themes, your own colors for light and dark, wallpapers (patterns or a photo), fonts, text size, bubble shape and spacing, 8 app icons. Save themes and share them as a code.
- **Chat list:** photo size, previews, filters, your own lists of chats, swipe actions.
- **Chatting and gestures:** quick reactions, double-tap, return key, buttons, tabs.
- **Privacy:** Face ID, read receipts, typing and online status.

For one chat, open its details to set a wallpaper or a name only you see.

## Away from home

Install Tailscale on the Mac and the iPhone, then run `./relay.sh start`. Open the app once at home so it learns the new address. Any other route works too: set `"publicURL"` in the config file to its https address.

## Notifications when the app is closed

These need a paid Apple developer account. At developer.apple.com, make a key with Apple Push Notifications enabled, save the `.p8` file on the Mac, and add this to `~/Library/Application Support/Relay/config.json`, then run `./relay.sh start`:

    "apns": { "keyFile": "/path/AuthKey_ABC.p8", "keyID": "ABC", "teamID": "YOURTEAM", "bundleID": "your.bundle.id", "hideContent": false }

Message text passes through Apple's servers to reach you. With `hideContent` set to true, alerts don't include it.

## Limits

- No voice or video calls. Incoming calls are listed.
- You can view and reply to statuses, not post them.
- This is an unofficial client. WhatsApp's terms don't allow those, and accounts can be restricted for it.
- The pairing code gives full access to your chats. Unlinking from the app's Settings erases the Mac's copy.

## Working on it

    cd server && go test -tags sqlite_fts5 .                                   # add RELAY_LARGE=1 -run Large -v for timings
    cd server && go run -tags sqlite_fts5 . -dir /tmp/demo -demo run           # made-up chats
    ios/preview.sh /tmp/preview                                                # runs the iPhone app on this Mac, without Xcode

After adding a Swift file, regenerate the project with XcodeGen (`cd ios && xcodegen`).
