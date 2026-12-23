# Relay

Your WhatsApp chats on an iPhone, through a Mac that stays on. The Mac is a linked device, like WhatsApp Web. The iPhone app talks only to your Mac.

    iPhone app  <-- encrypted, on Wi-Fi or Tailscale -->  bridge on the Mac  <-->  WhatsApp

## Set up

1. **On the Mac:** run `./relay.sh setup`. It builds the bridge, keeps it running (also after a restart) and opens a page with two codes.
2. **Link WhatsApp:** in WhatsApp on your phone, open Settings > Linked Devices > Link a Device and scan the first code.
3. **Install the app** (below), open it and scan the second code.

> **Do step 2 while WhatsApp still opens on your phone.** WhatsApp also [signs out linked devices](https://faq.whatsapp.com/378279804439436/) when the main phone hasn't been used for a while (30 days, by its help pages), so it has to keep opening on some phone.

`./relay.sh check` tells you what could keep this Mac from being relied on. `./relay.sh` lists the other commands. If WhatsApp ever refuses the bridge as outdated, run `./relay.sh update`.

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

## What it does

- **Chats:** text, photos, videos, voice messages, documents, stickers (also from text or a photo), locations, contacts, polls, events, replies, reactions, edits, deleting for everyone, forwarding, stars, pins, search, disappearing messages.
- **Communities:** their own tab with announcements and groups. Join a group, reply to announcements in a thread, create a community, add or take out groups, manage members and invitations.
- **Groups:** @all, member tags, events with replies, polls that close or hide votes, pinned messages, join requests, invitations you can look at before joining, group photo and permissions.
- **Calls:** voice and video, through the iPhone's own call screen. Group calls are voice only.
- **Updates tab:** post text, photo and video statuses, see who viewed them, and follow channels.
- **View-once:** send photos, videos and voice messages that open one time.

And some things of its own:

- **Catch up:** mentions, announcements, events, open polls and unanswered questions from every chat on one screen.
- **Send later:** hold the send button. The Mac sends it, even with the phone off. If the Mac was off for more than 6 hours, it tells you instead of sending late.
- **Remind me** about any message, **voice messages as text** (on the phone itself), **quick replies** with `/`, private notes on people, locked chats.
- **Backups:** the Mac keeps the last three days' copies in `~/Library/Application Support/Relay/backups`, and any chat can be exported as text.

## Make it yours

Settings > Customize in the app:

- **Look:** 11 themes, your own colors for light and dark, wallpapers (patterns or a photo), fonts, text size, bubble shape and spacing, 8 app icons. Save themes and share them as a code.
- **Chat list:** photo size, previews, filters, your own lists of chats, swipe actions.
- **Chatting and gestures:** quick reactions, double-tap, return key, buttons, tabs.
- **Privacy:** Face ID, read receipts, typing and online status.

For one chat, open its details to set a wallpaper or a name only you see.

## Away from home

Install Tailscale on the Mac and the iPhone, then run `./relay.sh start`. Open the app once at home so it learns the new address. Any other route works too: set `"publicURL"` in the config file to its https address.

## Notifications and calls when the app is closed

These need a paid Apple developer account. At developer.apple.com, make a key with Apple Push Notifications enabled and download the `.p8` file. Your team ID is under Membership details. Then run:

    ./relay.sh push ~/Downloads/AuthKey_ABC1234567.p8 TEAMID1234

Message text passes through Apple's servers to reach you. To leave it out, set `"hideContent": true` in `~/Library/Application Support/Relay/config.json` and run `./relay.sh start`.

## Your main WhatsApp device

A Mac can't be the main device, only a linked one. The account has to stay registered in WhatsApp on a phone, or on an iPad where WhatsApp offers that. If your iPhone can't run WhatsApp any more, move the number to another device, such as a spare Android phone, then link this Mac to it. Open WhatsApp there every week or so to keep the link alive.

If WhatsApp says your iPhone needs an iOS update, take it seriously: old versions are being attacked through websites, and an attacker could read Relay too.

## Limits

- Calls are new and rely on a reverse-engineered library. Group calls have sound only, and calls need the app to be open unless you set up notifications.
- Channels are followed by link; there's no directory to search.
- View-once messages you receive usually [open only on the main phone](https://faq.whatsapp.com/578442220724722/), because WhatsApp doesn't send them to linked devices. If one does arrive, Relay shows it once and erases it.
- The Mac has to be on, awake and online. Messages wait at WhatsApp until it's back.
- No live location sharing, group video calls, GIF search, broadcast lists or Meta AI.
- Communities, events, pins, tags and polls that close were built from other open-source clients' formats and tested with made-up chats, not yet on a real account.
- This is an unofficial client. WhatsApp's terms don't allow those, and accounts can be restricted for it. Backups save your messages, not the account.
- The pairing code gives full access to your chats. Unlinking from the app's Settings erases the Mac's copy.

## Working on it

    cd server && go test -tags sqlite_fts5 .                                   # add RELAY_LARGE=1 -run Large -v for timings
    cd server && go run -tags sqlite_fts5 . -dir /tmp/demo -demo run           # made-up chats
    ios/preview.sh /tmp/preview                                                # runs the iPhone app on this Mac, without Xcode

After adding a Swift file, regenerate the project with XcodeGen (`cd ios && xcodegen`).
