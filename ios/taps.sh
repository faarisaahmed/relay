#!/bin/zsh
# Taps through the app in an iPhone simulator, against a demo bridge full of
# made-up chats. Needs a current Xcode and <work folder>/relay from "go build".
# Usage: taps.sh <work folder> [test class …]      RELAY_FILM=1 also records a video
# To run several at once: build with the first, then RELAY_BUILT=1 RELAY_PORT=… for each.
set -e
W=${1:?work folder}; mkdir -p $W/taps; W=${W:A}; shift; cd "${0:A:h}"
OS=${RELAY_OS:-iOS-17-2} P=${RELAY_PORT:-18900} DD=$W/taps/dd D=$W/taps/bridge-${RELAY_PORT:-18900} NAME=relay-taps-${RELAY_PORT:-18900}
U=$(xcrun simctl list devices | sed -n "s/^ *$NAME (\([0-9A-F-]*\)).*/\1/p" | head -1)
[[ -n $U ]] || U=$(xcrun simctl create $NAME com.apple.CoreSimulator.SimDeviceType.iPhone-15 com.apple.CoreSimulator.SimRuntime.$OS)
xcrun simctl bootstatus $U -b >/dev/null 2>&1
SHOTS=$W/taps/shots-$P; rm -rf $D $SHOTS; mkdir -p $D $SHOTS
$W/relay -dir $D -demo -port $P -admin-port $((P+1)) run > $D.log 2>&1 & B=$!
trap 'kill $B 2>/dev/null; [[ -n $V ]] && kill -INT $V 2>/dev/null; wait' EXIT
sleep 2; L=$($W/relay -dir $D -port $P pair 2>/dev/null | tail -1)
[[ -n $RELAY_BUILT ]] || xcodebuild build-for-testing -quiet -project Relay.xcodeproj -scheme Relay -destination "id=$U" -derivedDataPath $DD CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= 'SWIFT_ACTIVE_COMPILATION_CONDITIONS=DEBUG TAPS' ENABLE_TESTABILITY=NO > $W/taps/build.log 2>&1 || { grep -E "error:" $W/taps/build.log | sort -u | head -20; exit 1; }
[[ -n $RELAY_FILM ]] && { rm -f $W/taps/film.mov; xcrun simctl io $U recordVideo --codec h264 $W/taps/film.mov >/dev/null 2>&1 & V=$!; }
[[ -n $RELAY_ONLY_BUILD ]] && exit
ONLY=(); for t in "$@"; do ONLY+=(-only-testing:Taps/$t); done
TEST_RUNNER_RELAY_PAIR=$L TEST_RUNNER_RELAY_SHOTS=$SHOTS xcodebuild test-without-building -project Relay.xcodeproj -scheme Relay -destination "id=$U" -derivedDataPath $DD $ONLY > $W/taps/test-$P.log 2>&1 && R=0 || R=1
grep -E "Test Case.*(passed|failed)|error:" $W/taps/test-$P.log | sed "s/^.*Taps\///" | cut -c1-260
exit $R
