#!/bin/zsh
# Runs the Relay bridge on this Mac, all the time, starting at login.
set -e
cd "${0:A:h}"
DIR=${RELAY_DIR:-$HOME/Library/Application Support/Relay}
DATA=$DIR/data # inside the encrypted vault; empty while Relay is stopped
LABEL=${RELAY_LABEL:-relay.bridge}
PLIST=$HOME/Library/LaunchAgents/$LABEL.plist
BIN=$DIR/bin/relay
UI=gui/$(id -u)

usage() {
  cat <<U
./relay.sh setup      build, start, and open the page with the two codes to scan
./relay.sh start      start it (it also starts by itself at login)
./relay.sh stop       stop it until the next start or login
./relay.sh status     is it running?
./relay.sh check      is this Mac ready to be relied on? Says what to change
./relay.sh pair       show the pairing code for the phone here
./relay.sh save       copy every photo, video and older message here, before changing phones
./relay.sh unpair     lost the phone? cut off its access, then pair again
./relay.sh logs       follow the log
./relay.sh push       turn on notifications: push <AuthKey_….p8> <team ID>
./relay.sh update     get the newest WhatsApp protocol code, test it, and restart
./relay.sh uninstall  stop it and remove it from login (your chats stay on disk)
U
}

need() { command -v $1 >/dev/null || { print "Relay needs $1. Install it with: brew install $2"; exit 1; } }

# An old Xcode can't link against newer system files. If the chosen tools can't
# make a tiny program, use the first installed ones that can.
tools() {
  local t=$(mktemp -d) d
  print 'int main(void){return 0;}' > $t/a.c
  works() { /usr/bin/clang -framework Security -o $t/a $t/a.c 2>/dev/null; }
  if ! works; then
    for d in /Library/Developer/CommandLineTools /Applications/Xcode*.app/Contents/Developer(NOn); do
      [[ -d $d ]] && DEVELOPER_DIR=$d works && { export DEVELOPER_DIR=$d; rm -rf $t; return; }
    done
    rm -rf $t; print "Apple's developer tools on this Mac don't work. Update them in System Settings > General > Software Update, or run: xcode-select --install"; exit 1
  fi
  rm -rf $t
}

build() {
  need go go; need ffmpeg ffmpeg; need cwebp webp; tools
  mkdir -p "$DIR/bin"; chmod 700 "$DIR"
  (cd server && CGO_ENABLED=1 go build -tags sqlite_fts5 -trimpath -ldflags '-s -w' -o "$BIN.new" .)
  mv "$BIN.new" "$BIN"
}

running() { launchctl print $UI/$LABEL 2>/dev/null | grep -q 'state = running'; }

stop() {
  launchctl bootout $UI/$LABEL 2>/dev/null || true
  for i in {1..200}; do launchctl print $UI/$LABEL >/dev/null 2>&1 || return 0; sleep 0.1; done
}

start() {
  [[ -x $BIN ]] || build
  mkdir -p $HOME/Library/LaunchAgents
  local args="" a
  for a in /usr/bin/caffeinate -i "$BIN" -vault "$DIR" ${=RELAY_ARGS} run; do args+="<string>${${a//&/&amp;}//</&lt;}</string>"; done
  # caffeinate keeps the Mac from idling to sleep while the bridge runs.
  cat > $PLIST <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>$LABEL</string>
<key>ProgramArguments</key><array>$args</array>
<key>EnvironmentVariables</key><dict><key>PATH</key><string>/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string></dict>
<key>RunAtLoad</key><true/><key>KeepAlive</key><true/><key>ThrottleInterval</key><integer>5</integer>
<key>ProcessType</key><string>Interactive</string>
<key>StandardOutPath</key><string>$DIR/relay.log</string><key>StandardErrorPath</key><string>$DIR/relay.log</string>
</dict></plist>
P
  stop
  # The log only matters for recent problems, so don't let it grow forever.
  [[ -f "$DIR/relay.log" && $(stat -f %z "$DIR/relay.log") -gt 5000000 ]] && : > "$DIR/relay.log"
  launchctl bootstrap $UI $PLIST
  for i in {1..200}; do running && nc -z 127.0.0.1 $(port) 2>/dev/null && { print "Relay is running."; return; }; sleep 0.25; done
  print "Relay didn't start. The end of its log:"; tail -5 "$DIR/relay.log"; exit 1
}

# Looks at what could keep messages from reaching the phone. Changes nothing.
check() {
  local bad=0
  ok() { print "  ok    $1"; }
  fix() { print "  FIX   $1"; bad=1; }
  tip() { print "  tip   $1"; }
  if running; then ok "Relay is running"; else fix "Relay isn't running. Start it with ./relay.sh start"; fi
  if pmset -g batt | grep -q InternalBattery; then
    if pmset -g batt | grep -q "'AC Power'"; then ok "Plugged in"; else fix "Running on battery. Plug it in"; fi
    tip "Keep the lid open, or connect a display. A closed MacBook goes to sleep"
  elif pmset -g custom | grep -q 'autorestart *0'; then fix "It stays off after a power cut. Run: sudo pmset -a autorestart 1"
  else ok "Turns back on after a power cut"; fi
  if [[ -d $DIR/vault.sparsebundle ]]; then ok "Your chats are stored encrypted"; else fix "Your chats aren't encrypted yet. Run ./relay.sh start"; fi
  if fdesetup isactive >/dev/null 2>&1; then ok "FileVault is on"; tip "After a restart, Relay only starts once you've logged in"
  else fix "The rest of this Mac isn't encrypted. Turn on FileVault in System Settings > Privacy & Security"; fi
  if defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser >/dev/null 2>&1; then fix "This Mac logs in without a password. Turn that off in System Settings > Users & Groups"; fi
  if ! /usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate 2>/dev/null | grep -q enabled; then tip "The firewall is off. If you turn it on, allow incoming connections for relay"; fi
  if softwareupdate --schedule 2>/dev/null | grep -qi 'on'; then tip "Automatic macOS updates can restart this Mac at night. Log in again afterwards"; fi
  if ifconfig | awk '/inet 100\./{split($2,a,".");if(a[2]>=64&&a[2]<=127)f=1}END{exit !f}'; then ok "Tailscale is on, so the phone can reach it from anywhere"; else fix "Only reachable at home. Install Tailscale here and on the phone (tailscale.com/download)"; fi
  if grep -q '"apns"' "$DATA/config.json" 2>/dev/null; then ok "Notifications are set up"; else fix "No notifications while the app is closed. See ./relay.sh push"; fi
  local free=$(df -g "$HOME" | awk 'NR==2{print $4}')
  if (( free > 5 )); then ok "$free GB free"; else fix "Only $free GB free"; fi
  local b=($DATA/backups/relay-*.db(NOm))
  if (( $#b )); then ok "Newest backup: ${${b[1]:t:r}#relay-}"; else tip "No backup yet. The first is made a minute after Relay starts"; fi
  (( bad )) && print "Fix the lines above to rely on this Mac." || print "This Mac is ready."
}

port() { sed -n 's/.*"port": *\([0-9]*\).*/\1/p' "$DATA/config.json" 2>/dev/null | head -1 | grep . || print 8787; }

case ${1:-} in
  setup) build; start; url=$("$BIN" -vault "$DIR" setup-url 2>/dev/null); print "Opening $url"; [[ -n $RELAY_NO_OPEN ]] || open "$url" ;;
  start) start ;;
  stop) stop; print "Relay is stopped." ;;
  status) if running; then print "Relay is running."; tail -3 "$DIR/relay.log"; else print "Relay is not running."; exit 1; fi ;;
  check) check ;;
  save)
    running || { print "Relay isn't running. Start it with ./relay.sh start"; exit 1; }
    "$BIN" -vault "$DIR" save
    print "Keep WhatsApp open on your main phone. This can take hours; closing this window doesn't stop it."
    while true; do
      sleep 5; now=$("$BIN" -vault "$DIR" saved 2>/dev/null) || break
      [[ $now != ${was:-} ]] && print "$now"; was=$now
      [[ $now == finished* ]] && break
    done ;;
  unpair) stop; "$BIN" -vault "$DIR" unpair; start; "$BIN" -vault "$DIR" pair 2>/dev/null ;;
  pair) "$BIN" -vault "$DIR" pair 2>/dev/null ;;
  push)
    [[ -n $3 ]] || { print "Usage: ./relay.sh push ~/Downloads/AuthKey_ABC1234567.p8 TEAMID1234"; exit 1; }
    build; "$BIN" -vault "$DIR" push "$2" "$3" "${4:-$(sed -n 's/^RELAY_BUNDLE_ID *= *//p' ios/Signing.xcconfig)}" 2>&1 | sed 's/^[0-9/]* [0-9:]* //'
    (( ${pipestatus[1]} == 0 )) || exit 1
    start ;;
  logs) tail -n 60 -f "$DIR/relay.log" ;;
  update)
    cp server/go.mod server/go.mod.old; cp server/go.sum server/go.sum.old
    tools
    if (cd server && go get go.mau.fi/whatsmeow@latest && go mod tidy && go test -tags sqlite_fts5 .); then
      rm server/go.mod.old server/go.sum.old; build; start
    else
      mv server/go.mod.old server/go.mod; mv server/go.sum.old server/go.sum
      print "The update didn't pass its tests, so nothing was changed."; exit 1
    fi ;;
  uninstall) stop; rm -f $PLIST; print "Removed from login. Your chats are still in: $DIR" ;;
  *) usage ;;
esac
