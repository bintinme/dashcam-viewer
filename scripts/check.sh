#!/bin/bash
# Tests every supported camera family against simulators. Pass --camera to also read
# from the camera on the Mac's current Wi-Fi.
cd "$(dirname "$0")/.."
X=$PWD/.build/release/camcheck; O=$(mktemp -d); trap 'rm -rf "$O"' EXIT
same() { python3 -I -c "import sys;print('download identical:',open(sys.argv[1],'rb').read()==bytes(range(int(sys.argv[2])))*int(sys.argv[3]))" "$@"; }
novatek() {
  "$X" encode-sample $1 "$O/$1.bin"
  python3 -I scripts/mock_camera.py $2 $3 "$O/$1.bin" $1 >"$O/$1.log" 2>&1 & local m=$!; sleep 1
  export CAMERA_ADDRESS=127.0.0.1:$2
  { echo "#### Novatek simulator, $1"; "$X" status; "$X" list | tail -4; "$X" live | tail -1; "$X" settings
    for s in 2002 2007 2004; do "$X" try-setting $s | tail -1; done
    "$X" reset-simulator | tail -1
    "$X" get /VIDEO/20260102_120000.TS "$O/$1.ts"; same "$O/$1.ts" 256 8192
    "$X" erase-simulator | grep -v camera:; grep -E "^(REMOVE|FORMAT)" "$O/$1.log"
    echo "delete-link requests: $(grep -c DELETE "$O/$1.log")"; grep -A12 Traceback "$O/$1.log"; } >"$O/$1.out" 2>&1
  kill $m
}
renumber() {   # file numbers shift after each deletion: nothing but the chosen files may go
  python3 -I scripts/mock_ptp_camera.py 18091 renumber >"$O/ren.log" 2>&1 & local m=$!; sleep 1
  export CAMERA_ADDRESS=127.0.0.1:18091
  { echo "#### iCatch simulator that renumbers files"; "$X" erase-simulator; grep -E "^(REMOVE|FORMAT)" "$O/ren.log"; } >"$O/ren.out" 2>&1
  kill $m
}
ptp() {
  python3 -I scripts/mock_ptp_camera.py 18090 >"$O/ptp.log" 2>&1 & local m=$!; sleep 1
  export CAMERA_ADDRESS=127.0.0.1:18090
  { echo "#### iCatch simulator"; "$X" status; "$X" list; "$X" settings
    for s in 500b 5010 d605 d725 d815; do "$X" try-setting $s | tail -1; done
    "$X" reset-simulator | tail -1
    "$X" get /VIDEO/20260103_120000.MP4 "$O/p.mp4"; same "$O/p.mp4" 251 9000
    "$X" erase-simulator | grep -v camera:; grep -E "^(REMOVE|FORMAT)" "$O/ptp.log"
    echo "operations sent: $(grep OP "$O/ptp.log" | sort -u | tr '\n' ' ')"; echo "probes answered: $(grep -c PROBE "$O/ptp.log")"
    grep -A12 Traceback "$O/ptp.log"; } >"$O/ptp.out" 2>&1
  kill $m
}
real() { unset CAMERA_ADDRESS; { echo "#### Real camera, found automatically"; "$X" status; "$X" list; "$X" settings; } >"$O/real.out" 2>&1; }
novatek h264 18080 18554 & a=$!; novatek h265 18081 18555 & b=$!; ptp & c=$!; renumber & e=$!
[ "$1" = --camera ] && { real & d=$!; }
wait $a $b $c $d $e
cat "$O"/*.out
