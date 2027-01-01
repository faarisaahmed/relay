#!/bin/zsh
# Builds the iPhone app, with the checks in Preview/, for the iPhone simulator.
# It skips Xcode's asset compiler, so it works even where that doesn't.
# Usage: preview.sh <output folder>
set -e
cd "${0:A:h}"
OUT=${1:?output folder}; mkdir -p $OUT; OUT=${OUT:A}
FILES=(${PWD}/Relay/*.swift ${PWD}/Shared/*.swift ${PWD}/Preview/*.swift)
{ print '{"": {"swift-dependencies": "'$OUT'/main.swiftdeps"}'
  for f in $FILES; do b=$OUT/${f:t:r}; print ',"'$f'": {"object": "'$b'.o", "swift-dependencies": "'$b'.swiftdeps"}'; done; print '}' } > $OUT/map.json
APP=$OUT/Relay.app; mkdir -p $APP
xcrun --sdk iphonesimulator swiftc -incremental -enable-batch-mode -j8 -D PREVIEW -parse-as-library -swift-version 5 -module-name Relay \
  -output-file-map $OUT/map.json -target $(uname -m)-apple-ios16.4-simulator $FILES -o $APP/Relay
PB=/usr/libexec/PlistBuddy; cp Relay/../Info.plist $APP/Info.plist
for kv in CFBundleIdentifier=relay.preview CFBundleExecutable=Relay CFBundlePackageType=APPL CFBundleShortVersionString=1.0 CFBundleVersion=1 MinimumOSVersion=16.4; do
  $PB -c "Delete :${kv%%=*}" $APP/Info.plist 2>/dev/null || true; $PB -c "Add :${kv%%=*} string ${kv#*=}" $APP/Info.plist
done
$PB -c 'Delete :BGTaskSchedulerPermittedIdentifiers' -c 'Add :BGTaskSchedulerPermittedIdentifiers array' -c 'Add :BGTaskSchedulerPermittedIdentifiers:0 string relay.preview.check' $APP/Info.plist
$PB -c 'Add :UIDeviceFamily array' -c 'Add :UIDeviceFamily:0 integer 1' $APP/Info.plist 2>/dev/null || true
codesign -s - -f $APP 2>/dev/null
