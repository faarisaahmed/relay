#!/bin/zsh
# Signs a Relay.ipa with your Apple certificate and puts it on a plugged-in iPhone.
# Usage: ios/install.sh Relay.ipa Relay.mobileprovision
set -e
IPA=${1:?usage: install.sh Relay.ipa Relay.mobileprovision}; PROFILE=${2:?usage: install.sh Relay.ipa Relay.mobileprovision}
W=$(mktemp -d); trap 'rm -rf $W' EXIT
PB=/usr/libexec/PlistBuddy
unzip -q "$IPA" -d $W
APP=$(print $W/Payload/*.app)
security cms -D -i "$PROFILE" > $W/profile.plist 2>/dev/null || { print "That isn't a provisioning profile."; exit 1; }
$PB -x -c 'Print :Entitlements' $W/profile.plist > $W/ent.plist

# The app takes the ID the profile was made for.
FULL=$($PB -c 'Print :application-identifier' $W/ent.plist); TEAM=${FULL%%.*}; ID=${FULL#*.}
if [[ $ID == *'*'* ]]; then
  ID=${ID%\*}relay; $PB -c "Set :application-identifier $TEAM.$ID" $W/ent.plist
fi
$PB -c "Set :CFBundleIdentifier $ID" $APP/Info.plist
# The widgets need a profile of their own, so this way of installing leaves them out. Building in Xcode includes them.
[[ -d $APP/PlugIns ]] && { rm -rf $APP/PlugIns; print "Leaving out the widgets. To have them, build Relay in Xcode with your team selected."; }

# Use whichever of the profile's certificates is in this Mac's keychain.
HAVE=$(security find-identity -v -p codesigning); SIGN=""
for i in {0..20}; do
  $PB -c "Print :DeveloperCertificates:$i" $W/profile.plist > $W/cert 2>/dev/null || break
  plutil -extract DeveloperCertificates.$i raw -o - $W/profile.plist | base64 -d > $W/cert.der
  H=$(shasum $W/cert.der | cut -c1-40 | tr a-f A-F)
  [[ $HAVE == *$H* ]] && { SIGN=$H; break; }
done
[[ -n $SIGN ]] || { print "None of the certificates in that profile are in your keychain. Make the profile again and pick the certificate on this Mac."; exit 1; }

cp "$PROFILE" $APP/embedded.mobileprovision
for f in $APP/Frameworks/*(N); do codesign -f -s $SIGN $f; done
codesign -f -s $SIGN --entitlements $W/ent.plist --generate-entitlement-der $APP
codesign --verify --strict $APP
OUT=${IPA:A:r}-signed.ipa; rm -f "$OUT"; (cd $W && zip -qry "$OUT" Payload)
print "Signed as $ID (team $TEAM): $OUT"
[[ -n $RELAY_SIGN_ONLY ]] && exit

command -v ideviceinstaller >/dev/null || { print "To install over USB: brew install ideviceinstaller, then run this again."; exit 1; }
idevice_id -l | grep -q . || { print "No iPhone found. Plug it in, unlock it, and tap Trust."; exit 1; }
ideviceinstaller install "$OUT"
print "Installed. If iPhone asks, turn on Settings > Privacy & Security > Developer Mode, then open Relay."
