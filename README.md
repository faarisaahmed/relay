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

Two ways:

**A. Build on GitHub, sign here.** `.github/workflows/build.yml` produces an unsigned `Relay.ipa`. Then, at developer.apple.com/account:

1. Identifiers: add an App ID with your own bundle ID and turn on Push Notifications.
2. Devices: add your iPhone's UDID.
3. Profiles: make an *iOS App Development* profile for that App ID, device and the certificate on this Mac.

Plug the phone in and run:

    brew install ideviceinstaller
    ios/install.sh Relay.ipa Relay.mobileprovision

iPhone will ask for Developer Mode (Settings > Privacy & Security). The app works until the profile expires; make a new one and run this again.

**B. With Xcode.** It has to be a version that knows your iPhone's iOS. Put your bundle ID and team in `ios/Signing.xcconfig`, open `ios/Relay.xcodeproj` and press Run.

## What it does

- **Chats:** text, photos, videos, voice messages, documents (also scanned with the camera), GIFs, stickers (also from text or a photo), locations, contacts, polls, events, replies, reactions, edits, deleting for everyone, forwarding, stars, pins, disappearing messages, and search by words, photos, links, documents and more.
- **Communities:** their own tab with announcements and groups. Join a group, reply to announcements in a thread, create a community, add or take out groups, manage members and invitations.
- **Groups:** @all, member tags, events with replies and guests, polls that close, hide votes or take new options, pinned messages, join requests, invitations you can look at before joining, group photo and permissions.
- **Calls:** voice and video, alone or in groups, through the iPhone's own call screen. Raise a hand, react, add people, make call links, and leave a message when nobody picks up. The Calls tab has your history.
- **People:** find someone by @username, set your own, share a contact code, ask Meta AI, and make broadcast lists. A card shows what's known about strangers before you answer them.
- **Privacy:** WhatsApp's own settings (last seen, photo, groups, whose calls ring and so on) and your blocked list. Notifications can be limited to highlights in any chat.
- **Updates tab:** post text, photo and video statuses, see who viewed them, and search for channels to follow.
- **View-once:** send photos, videos and voice messages that open one time.

And some things of its own:

- **Catch up:** mentions, announcements, events, open polls and unanswered questions from every chat on one screen.
- **Send later:** hold the send button. The Mac sends it, even with the phone off. If the Mac was off for more than 6 hours, it tells you instead of sending late.
- **Tell them when I arrive:** pick a place, and Relay sends your message when you get there. It can also send where you are every 10 to 30 minutes on the way.
- **Remind me** about any message, **voice messages as text** (on the phone itself), **quick replies** with `/`, private notes on people, locked chats.
- **Backups:** the Mac keeps the last three days' copies in `~/Library/Application Support/Relay/backups`, and any chat can be exported as text.

## Make it yours

In the app, under Settings:

- **Styles:** seven complete looks that set the colors, font, shapes and menu together: Relay, Minimalist, Futuristic, Paper and ink, Editorial, Soft and Mono. One tap undoes it.
- **Font:** iPhone fonts for the whole app or only for chats, with text size and thickness.
- **Bottom menu:** choose the pages, their order, icons and names, and a normal or floating menu.
- **Nicknames:** your own name, emoji, color or photo for anyone. Only you see them.
- **Widgets:** two, four or eight people you pick, one person, a list of chats, an unread count (also for the Lock Screen) and shortcuts. They show names, photos and counts; message text only if you turn it on. Locked chats never appear. Needs iOS 17, and a build from Xcode with a paid developer account.
- **Colors:** pick one of 12 colors and everything gets a matching shade, in light and dark. Sliders for vibrancy, bubble strength and background tint, or set each color yourself.
- **Look:** ready-made themes, your own colors for light and dark, wallpapers (patterns or a photo), bubble shape and spacing, 8 app icons. Save themes and share them as a code.
- **Chat list:** photo size, previews, filters, your own lists of chats, swipe actions.
- **Chatting and gestures:** quick reactions, double-tap, return key, buttons, tabs.
- **Privacy:** Face ID, read receipts, typing and online status.

For one chat, open its details to set a wallpaper or a name only you see.

## Away from home

Install Tailscale on the Mac and the iPhone, then run `./relay.sh start`. Open the app once at home so it learns the new address. Any other route works too, if it ends at a proxy on the Mac. Set `"publicURL"` in `~/Library/Application Support/Relay/data/config.json` to its https address while Relay is running, then run `./relay.sh start`.

## GIF search

WhatsApp's own GIF search isn't open to other apps, so this uses GIPHY with a free key of yours. The app asks for it the first time you open GIFs. The Mac does the searching. GIPHY's starter key allows [100 searches an hour](https://support.giphy.com/hc/en-us/articles/360035527611-What-is-the-beta-key-What-can-I-do-with-the-beta-key).

## Notifications and calls when the app is closed

These need a paid Apple developer account. At developer.apple.com, make a key with Apple Push Notifications enabled and download the `.p8` file. Your team ID is under Membership details. Then run:

    ./relay.sh push ~/Downloads/AuthKey_ABC1234567.p8 TEAMID1234

Notifications only say "New message", because their text would pass through Apple's servers. You can turn names and text on under Settings > Privacy in the app.

## Safety

What Relay does by itself:

- **Encrypted storage.** Messages, attachments, backups and the WhatsApp keys are kept in an encrypted disk image on the Mac. Its random password is in your login keychain. If you lose that, link WhatsApp again.
- **Hidden secrets.** Messages that look like passwords, codes, card or bank numbers are hidden until you tap them, and stay out of the chat list, notifications, quotes and exports. Settings > Privacy > Find passwords in chats lists them so you can delete them.
- **Real deletion.** Deleted and disappearing messages also leave the search index, the attachments folder and the backups.
- **A lock.** Face ID is on by default, and the app switcher shows a blank page.
- **A private connection.** The phone only talks to a Mac with the right certificate, and the Mac ignores connections from the open internet.

What you should do:

- Turn on FileVault, use a strong Mac password, and keep macOS and iOS up to date. `./relay.sh check` lists what's missing.
- Never share the pairing code. If you lose the phone, run `./relay.sh unpair`.

What this can't do: while Relay runs, malware on your Mac account can read your chats. Spotting passwords is a guess, and misses photos, voice messages and plain words. No outside security expert has reviewed this code.

## Your main WhatsApp device

A Mac can't be the main device, only a linked one. The account has to stay registered in WhatsApp on a phone, or on an iPad where WhatsApp offers that. If your iPhone can't run WhatsApp any more, move the number to another device, such as a spare Android phone, then link this Mac to it. Open WhatsApp there every week or so to keep the link alive.

Before you move the number, run `./relay.sh save` with WhatsApp open on the old phone. WhatsApp's servers keep photos and videos for only about 30 days, and after that only the main phone can send them again. This copies them all to the Mac, with any older messages the phone still has.

If WhatsApp says your iPhone needs an iOS update, take it seriously: old versions are being attacked through websites, and an attacker could read Relay too.

## Limits

- Calls are new and rely on a reverse-engineered library. They need the app to be open unless you set up notifications.
- View-once messages you receive usually [open only on the main phone](https://faq.whatsapp.com/578442220724722/), because WhatsApp doesn't send them to linked devices. If one does arrive, Relay shows it once and erases it.
- The Mac has to be on, awake and online. Messages wait at WhatsApp until it's back.
- WhatsApp doesn't give linked devices the moving live-location map. Relay can send your position every few minutes instead.
- Broadcast lists send each person a separate message, 50 people at most.
- In calls you can see a screen someone shares, but not share yours.
- New group members get earlier messages as a text file from you, not inside the group.
- Communities, events, pins, tags, polls that close or take new options, usernames, channel search, group video and call links were built from other open-source clients' formats and tested with made-up chats, not yet on a real account.
- This is an unofficial client. WhatsApp's terms don't allow those, and accounts can be restricted for it. Backups save your messages, not the account.
- The pairing code gives full access to your chats. Unlinking from the app's Settings erases the Mac's copy.

## Working on it

    cd server && go test -tags sqlite_fts5 .                                   # add RELAY_LARGE=1 -run Large -v for timings
    cd server && RELAY_VAULT=1 go test -tags sqlite_fts5 -run Vault .         # the encrypted storage, with your real keychain
    cd server && go run -tags sqlite_fts5 . -dir /tmp/demo -demo run           # made-up chats
    ios/preview.sh /tmp/relay/app                                             # the iPhone app for the simulator, with its checks
    (cd server && go build -tags sqlite_fts5 -o /tmp/relay/relay .)
    ios/check.sh /tmp/relay groups flow,custom updates calls more fourth offline safety   # runs them; needs Xcode
    ios/taps.sh /tmp/relay                                                     # taps through it like a person would, widgets included

After adding a Swift file, regenerate the project with XcodeGen (`cd ios && xcodegen`).
