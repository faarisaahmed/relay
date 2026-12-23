#!/bin/zsh
# Runs the app in iPhone simulators against demo bridges full of made-up chats.
# Usage: check.sh <work folder> "<steps>" ["<steps>" …]   two run at a time
#        check.sh <work folder> stop                       deletes those simulators
# Steps are listed in Preview/Preview.swift. Needs <work folder>/app from
# preview.sh and <work folder>/relay from "go build". Set RELAY_DARK=1 for dark mode.
W=${1:?work folder}; mkdir -p $W; W=${W:A}; shift
mine(){ xcrun simctl list devices | sed -n "s/^ *relay-check-$1 (\([0-9A-F-]*\)).*/\1/p" | head -1 }
if [[ $1 == stop ]]; then
  xcrun simctl list devices | sed -n 's/^ *relay-check-[0-9]* (\([0-9A-F-]*\)).*/\1/p' | while read u; do xcrun simctl shutdown $u 2>/dev/null; xcrun simctl delete $u; done; exit; fi

one(){
  local n=$1 steps=$2 D=$W/run$1 P=$((18800+$1*2)) O=$W/shots-${2%%[=,]*} U=$(mine $1) B A
  rm -rf $D $O; mkdir -p $D/data $D/home $O
  [[ -n $U ]] || U=$(xcrun simctl create relay-check-$n com.apple.CoreSimulator.SimDeviceType.iPhone-15 $(xcrun simctl list runtimes | sed -n 's/^iOS .* - \(com[^ ]*\)$/\1/p' | tail -1))
  xcrun simctl bootstatus $U -b >/dev/null 2>&1
  serve(){ $W/relay -dir $D/data -demo -port $P -admin-port $((P+1)) run >> $D/bridge.log 2>&1 & B=$!; }
  serve; sleep 2
  local L=$($W/relay -dir $D/data -port $P pair 2>/dev/null | tail -1)
  xcrun simctl uninstall $U relay.preview 2>/dev/null; xcrun simctl install $U $W/app/Relay.app
  for s in microphone location photos; do xcrun simctl privacy $U grant $s relay.preview 2>/dev/null; done
  local E=(SIMCTL_CHILD_RELAY_PAIR=$L SIMCTL_CHILD_RELAY_HOME=$D/home SIMCTL_CHILD_RELAY_SNAP=$O SIMCTL_CHILD_RELAY_STEPS=$steps SIMCTL_CHILD_RELAY_PATIENCE=${RELAY_PATIENCE:-3})
  [[ -n $RELAY_DARK ]] && E+=(SIMCTL_CHILD_RELAY_DARK=1)
  env $E xcrun simctl launch --console --terminate-running-process $U relay.preview > $O/log.txt 2>&1 & A=$!
  if [[ $steps == offline ]]; then
    until_file(){ for i in {1..150}; do [[ -e $1 ]] && return; sleep 0.2; done; }
    until_file $O/ready; kill $B; until_file $O/sent; sleep 2; serve
  fi
  for i in {1..360}; do kill -0 $A 2>/dev/null || break; sleep 0.5; done
  kill -0 $A 2>/dev/null && { print "$steps: stopped after 3 minutes"; xcrun simctl terminate $U relay.preview; kill $A; }
  kill $B; wait $B 2>/dev/null
  print "$steps: $(grep -c '^PASS' $O/log.txt) passed, $(grep -c '^FAIL' $O/log.txt) failed"; grep -E '^FAIL|rror:|scroll:' $O/log.txt
}
# Two at a time: simulators are heavy, and a starved one fails for no reason.
n=0; for s in "$@"; do n=$((n+1)); one $(((n-1)%2+1)) "$s" & (( n % 2 )) || wait; done; wait
