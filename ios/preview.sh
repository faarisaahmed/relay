#!/bin/zsh
# Builds the iPhone app to run on this Mac, using only the command line tools.
# Usage: preview.sh <output folder>
set -e
cd "${0:A:h}"
OUT=${1:?output folder}; mkdir -p $OUT
SDK=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX13.*.sdk | sort -V | tail -1); IOS=$SDK/System/iOSSupport
FILES=(${PWD}/Relay/*.swift ${PWD}/Preview/*.swift)
{ print '{"": {"swift-dependencies": "'$OUT'/main.swiftdeps"}'
  for f in $FILES; do b=$OUT/${f:t:r}; print ',"'$f'": {"object": "'$b'.o", "swift-dependencies": "'$b'.swiftdeps"}'; done; print '}' } > $OUT/map.json
APP=$OUT/Relay.app/Contents; mkdir -p $APP/MacOS
swiftc -incremental -enable-batch-mode -j8 -D PREVIEW -parse-as-library -swift-version 5 -module-name Relay -output-file-map $OUT/map.json \
  -target arm64-apple-ios16.4-macabi -sdk $SDK -Fsystem $IOS/System/Library/Frameworks -I $IOS/usr/lib/swift -L $IOS/usr/lib/swift $FILES -o $APP/MacOS/Relay
cat > $APP/Info.plist <<P
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>CFBundleIdentifier</key><string>relay.preview</string><key>CFBundleExecutable</key><string>Relay</string><key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string><key>CFBundleVersion</key><string>1</string><key>LSMinimumSystemVersion</key><string>13.0</string><key>UIDeviceFamily</key><array><integer>2</integer></array>
<key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoads</key><true/></dict>
<key>UIApplicationSceneManifest</key><dict><key>UIApplicationSupportsMultipleScenes</key><false/></dict></dict></plist>
P
codesign -s - -f $OUT/Relay.app 2>/dev/null
