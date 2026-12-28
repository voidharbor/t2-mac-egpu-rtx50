#!/bin/bash
# Deep Thought test T1 (v2, reviewed copy): put every memory window of the RTX 5070 Ti below 4 GiB. Loads NO driver.
#
# The sequence (shrink BAR1 with Resizable BAR, remove a Thunderbolt bridge, rescan) is based on the
# published method by A. Telesca (github.com/TelescaAntonio/t2-egpu-nvidia, AGPL-3.0, validated on a
# MacBookPro16,1 with kernel 7.1.8). Numbers in [Rn] point to agents/t1-review.md.
# It fails closed: when a guard fails it stops BEFORE the next change and says what state it left.
#
#   sudo bash t1v2-bar-fix.reviewed.sh check [narrow|full]    guards only, changes nothing
#   sudo bash t1v2-bar-fix.reviewed.sh apply [narrow|full]    guards, then the change, then the checks
#
#   narrow (default)  removes 0000:07:01.0 only. The Thunderbolt driver on 08:00.0 stays bound. [R1]
#   full              removes 0000:06:00.0 like the published method. Refused while thunderbolt.host_reset
#                     is on: since kernel 7.3 unbinding that driver then resets the port and cuts the tunnel. [R1]
#
# Never run from boot, udev or a service. Never unplug the adapter afterwards without a power off: the
# recreated bridges have no hotplug driver. A cold boot with the adapter unplugged undoes everything.
set -u
export LC_ALL=C
MODE=${1:-}; SCOPE=${2:-narrow}
case "$MODE" in check|apply) ;; *) echo "usage: sudo bash $0 check|apply [narrow|full]"; exit 2 ;; esac
case "$SCOPE" in narrow|full) ;; *) echo "usage: sudo bash $0 check|apply [narrow|full]"; exit 2 ;; esac

GPU=0000:0c:00.0;  GPU_ID="0x10de 0x2c05 0x030000"      # vendor device class
AUD=0000:0c:00.1;  AUD_ID="0x10de 0x22e9 0x040300"
BRIDGE=0000:06:00.0                                      # Thunderbolt upstream bridge of the Mac's controller
ROOTPORT=0000:00:01.1
NHI=0000:08:00.0
TBDEV=0-1                                                # the adapter on the Thunderbolt bus
case "$SCOPE" in narrow) REMOVE=0000:07:01.0 ;; full) REMOVE=$BRIDGE ;; esac
CHAIN="0000:00:01.1 0000:06:00.0 0000:07:01.0 0000:0a:00.0 0000:0b:01.0"     # bridges from root port to GPU
PORT_ABOVE_GPU=0000:0b:01.0
# every PCI function that must exist below BRIDGE, before and after (sorted)
TREE="0000:07:00.0 0000:07:01.0 0000:07:02.0 0000:07:04.0 0000:08:00.0 0000:09:00.0 0000:0a:00.0 0000:0b:01.0 0000:0b:02.0 0000:0b:04.0 0000:0c:00.0 0000:0c:00.1 0000:27:00.0"
ROOT_MEM="$((0x81800000)) $((0x8f9fffff))"               # root port windows as the firmware set them
ROOT_PREF="$((0xc1700000)) $((0xcf6fffff))"
REBAR_CAP=134                                            # Physical Resizable BAR capability on the GPU
REBAR_CTRL=13c
SZ_BAR0=$((64*1048576)); SZ_BAR1=$((64*1048576)); SZ_BAR3=$((32*1048576)); SZ_AUD=16384
# Link pin, done here because a retrain can wipe BARs (agents/prior-art.md section 3): pin first, place BARs after.
# PIN=2 means target 5 GT/s + Hardware Autonomous Speed Disable on both ends, one retrain on the port. 5 GT/s is
# the only cap with a good 50 series result on a Titan Ridge adapter. PIN=3 keeps 8 GT/s (HASD only, no retrain).
PIN=${PIN:-2}
case "$PIN" in 2) PIN_NAME="5.0 GT/s" ;; 3) PIN_NAME="8.0 GT/s" ;; *) echo "PIN must be 2 or 3"; exit 2 ;; esac

[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
LOGDIR=/var/log/deepthought; mkdir -p "$LOGDIR" || { echo "cannot create $LOGDIR"; exit 1; }
LOG=$LOGDIR/t1-$(date +%m%d-%H%M%S).log
: >> "$LOG" || { echo "cannot write $LOG"; exit 1; }     # [R8] no log, no run
exec 9> "$LOGDIR/t1.lock"; flock -n 9 || { echo "another T1 run is active"; exit 1; }   # [R13]

# ---- logging that survives a silent hang: every line is appended and the file is flushed to disk
PHASE="nothing changed yet"
LOG_OK=yes
say()   { printf '%s\n' "$*" 2>/dev/null; printf '%s\n' "$*" >> "$LOG" || LOG_OK=no; }
flush() { sync "$LOG" 2>/dev/null || LOG_OK=no; }
mark()  { say ""; say "=== $* ($(date +%T))"; flush; }
# marker in front of a step that can hang: on disk first, then one second for the remote copy to leave [R8]
risky() { say ">>> about to: $*"; flush; [ "$LOG_OK" = yes ] || stop "the log cannot be written or flushed, refusing: $*"; sleep 1; }
run()   { local out rc; out=$("$@" 2>&1); rc=$?; [ -n "$out" ] && say "$out"; return $rc; }
stop()  { say ""; say "!!! STOP: $*"; say "State left: $PHASE. PCI autoprobe=$(cat /sys/bus/pci/drivers_autoprobe 2>/dev/null). Log: $LOG"; flush; exit 1; }

S() { echo "/sys/bus/pci/devices/$1"; }
short() { echo "${1#0000:}"; }
ids() { [ -e "$(S "$1")" ] && echo "$(cat "$(S "$1")/vendor") $(cat "$(S "$1")/device") $(cat "$(S "$1")/class")"; }
drv() { [ -e "$(S "$1")/driver" ] && basename "$(readlink "$(S "$1")/driver")"; }
# read one config register as hex. Fails on an empty, malformed or all-ones answer. [R4]
cfg() {
  local v; v=$(setpci -s "$1" "$2" 2>/dev/null) || { echo "unreadable"; return 1; }
  [[ "$v" =~ ^([0-9a-f]{2}|[0-9a-f]{4}|[0-9a-f]{8})$ ]] || { echo "unreadable"; return 1; }
  [[ "$v" =~ ^f+$ ]] && { echo "$v"; return 1; }
  echo "$v"
}
# true only when COMMAND was really read and I/O, memory and bus master are all off [R4]
decode_off() { local v; v=$(cfg "$1" COMMAND) || return 1; [ $(( 16#$v & 7 )) -eq 0 ]; }
tree_now() { find "$(readlink -f "$(S $BRIDGE)")" -mindepth 1 -type d -name '0000:??:??.?' -printf '%f\n' 2>/dev/null | sort | tr '\n' ' ' | sed 's/ $//'; }

# write to a sysfs file without letting a blocked kernel call block this script. 124 = still running [R7]
wr() { # path value seconds
  local p i
  ( echo "$2" > "$1" ) 2>/dev/null & p=$!
  for (( i = 0; i < $3 * 5; i++ )); do kill -0 "$p" 2>/dev/null || { wait "$p"; return $?; }; sleep 0.2; done
  kill -0 "$p" 2>/dev/null || { wait "$p"; return $?; }
  return 124
}
# set driver_override and prove it by reading it back [R5]
lock_driver() { echo none > "$(S "$1")/driver_override" 2>/dev/null; [ "$(cat "$(S "$1")/driver_override" 2>/dev/null)" = none ]; }

# resource line N (0 based) of a device as three hex strings without 0x: start end flags
resline() { sed -n "$(( $2 + 1 ))p" "$(S "$1")/resource" 2>/dev/null | sed 's/0x//g'; }
# checks one memory resource: assigned, below 4 GiB, aligned, exact size and type. Sets RES_S and RES_E (decimal).
check_res() { # dev index want_size name want_pref64(0|1)
  local st="" en="" fl=""; read -r st en fl <<< "$(resline "$1" "$2")"
  [[ "$fl" =~ ^[0-9a-f]{16}$ ]] || { say "$4: no resource line"; return 1; }
  [[ "$st" =~ ^00000000[0-9a-f]{8}$ && "$en" =~ ^00000000[0-9a-f]{8}$ ]] || { say "$4: NOT below 4 GiB or malformed (start=$st end=$en)"; return 1; }
  local s=$((16#${st:8})) e=$((16#${en:8})) f=$((16#$fl))
  [ $s -ne 0 ] && [ $e -ne 0 ] && [ $e -ne $((16#ffffffff)) ] || { say "$4: NOT ASSIGNED (start=$st end=$en)"; return 1; }
  [ $(( f & 0x20000000 )) -eq 0 ] || { say "$4: resource is flagged UNSET (flags=$fl)"; return 1; }
  [ $(( f & 0x10000000 )) -eq 0 ] || { say "$4: resource is flagged DISABLED (flags=$fl)"; return 1; }
  [ $(( f & 0x200 )) -ne 0 ] || { say "$4: not a memory resource (flags=$fl)"; return 1; }
  if [ "$5" = 1 ]; then [ $(( f & 0x102000 )) -eq $((0x102000)) ] || { say "$4: not 64-bit prefetchable (flags=$fl)"; return 1; }
  else [ $(( f & 0x102000 )) -eq 0 ] || { say "$4: not plain 32-bit memory (flags=$fl)"; return 1; }; fi
  [ $(( e - s + 1 )) -eq "$3" ] || { say "$4: size is $(( (e - s + 1) / 1024 )) KiB, expected $(( $3 / 1024 )) KiB"; return 1; }
  [ $(( s % $3 )) -eq 0 ] || { say "$4: start $st is not aligned to its size"; return 1; }
  local line; printf -v line '%s: 0x%08x-0x%08x (%d KiB) ok' "$4" $s $e $(( (e - s + 1) / 1024 )); say "$line"
  RES_S=$s; RES_E=$e; return 0
}
# bridge window as "start end" decimal, read from the bridge REGISTERS. lspci prints the kernel's idea
# of a window, not what the bridge is programmed to. Fails when closed, above 4 GiB or unreadable. [R3]
hw_win() { # bridge mem|pref
  local v lo hi b l
  case "$2" in mem) v=$(cfg "$1" 20.l) || return 1 ;; pref) v=$(cfg "$1" 24.l) || return 1 ;; *) return 1 ;; esac
  lo=$((16#${v:4:4})); hi=$((16#${v:0:4}))
  if [ "$2" = pref ] && [ $(( lo & 0xf )) -eq 1 ]; then
    [ "$(cfg "$1" 28.l)" = 00000000 ] && [ "$(cfg "$1" 2c.l)" = 00000000 ] || return 1
  fi
  b=$(( (lo & 0xfff0) << 16 )); l=$(( ((hi & 0xfff0) << 16) | 0xfffff ))
  [ $b -le $l ] || return 1
  echo "$b $l"
}
# the kernel's own idea of the same window, from line 14 (memory) or 15 (prefetchable) of the resource file
kern_win() { # bridge mem|pref
  local i=14 st="" en="" fl=""; [ "$2" = pref ] && i=15
  read -r st en fl <<< "$(resline "$1" $i)"
  [[ "$st" =~ ^00000000[0-9a-f]{8}$ && "$en" =~ ^00000000[0-9a-f]{8}$ ]] || return 1
  [ $((16#$en)) -gt $((16#$st)) ] || return 1
  echo "$((16#$st)) $((16#$en))"
}
hexwin() { local w; if w=$(hw_win "$1" "$2"); then printf '%08x-%08x' $w; else printf 'closed'; fi; }
show_state() {
  local b
  say "-- GPU $(short $GPU): driver=$(drv $GPU || true) command=$(cfg $GPU COMMAND) rebar_ctrl=$(cfg $GPU ${REBAR_CTRL}.l) bars=$(cfg $GPU 10.l) $(cfg $GPU 14.l) $(cfg $GPU 18.l) $(cfg $GPU 1c.l) $(cfg $GPU 20.l)"
  say "-- GPU resources (start end flags):"; run head -6 "$(S $GPU)/resource"
  [ -e "$(S $AUD)" ] && say "-- audio $(short $AUD): driver=$(drv $AUD || true) command=$(cfg $AUD COMMAND) bar0=$(cfg $AUD 10.l) res=$(resline $AUD 0)"
  for b in $CHAIN; do
    [ -e "$(S $b)" ] || { say "-- $(short $b): not present"; continue; }
    say "-- $(short $b): driver=$(drv $b || true) command=$(cfg $b COMMAND) registers: mem $(hexwin $b mem) pref $(hexwin $b pref)"
  done
}
# usb, net and disk devices living below a bridge (empty = none). A real USB device has idVendor and is not
# a root hub (root hubs are named usbN). Thunderbolt names such as 0-0 and 0-1 are not on the USB bus. [R2]
contain() { # bridge
  local bp n d; bp=$(readlink -e "$(S "$1")") || { echo "bridge-$1-missing"; return 0; }
  for n in /sys/class/net/*; do [ -e "$n/device" ] || continue; case "$(readlink -f "$n/device")/" in "$bp"/*) echo "net:${n##*/}" ;; esac; done
  for d in /sys/block/*; do case "$(readlink -f "$d")/" in "$bp"/*) echo "disk:${d##*/}" ;; esac; done
  for d in /sys/bus/usb/devices/*; do
    [ -r "$d/idVendor" ] || continue
    case "${d##*/}" in usb*) continue ;; esac
    case "$(readlink -f "$d")/" in "$bp"/*) echo "usb:${d##*/}" ;; esac
  done
  return 0
}
# name, driver and resources of every PCI function outside the eGPU root port [R12]
outside() {
  local d rp; rp=$(readlink -f "$(S $ROOTPORT)")
  for d in /sys/bus/pci/devices/*; do
    case "$(readlink -f "$d")/" in "$rp"/*) continue ;; esac
    echo "${d##*/} $(drv "${d##*/}" || true) $(cksum < "$d/resource")"
  done
}

say "===== T1 v2 reviewed ($MODE $SCOPE), $(date), kernel $(uname -r) ====="
say "cmdline: $(cat /proc/cmdline)"

# ------------------------------------------------------------------ 1. guards
mark "1. guards"
[ "$(cat /sys/class/dmi/id/product_name)" = "MacBookPro16,1" ] || stop "this is not the MacBookPro16,1 the addresses were written for"
[ "$(ids $GPU)" = "$GPU_ID" ] || stop "no RTX 5070 Ti at $GPU (found: $(ids $GPU)). Dock powered and adapter plugged in?"
[ "$(ids $AUD)" = "$AUD_ID" ] || stop "audio function at $AUD is not the expected one (found: $(ids $AUD))"
readlink -f "$(S $GPU)" | grep -qF "/$ROOTPORT/$BRIDGE/0000:07:01.0/0000:0a:00.0/$PORT_ABOVE_GPU/" || stop "GPU is not on the expected path: $(readlink -f "$(S $GPU)")"
T=$(tree_now); [ "$T" = "$TREE" ] || stop "devices below $BRIDGE differ from the expected list. Now: $T"
[ -z "$(drv $GPU || true)" ] || stop "a driver is bound to the GPU: $(drv $GPU)"
A=$(drv $AUD || true); [ -z "$A" ] || [ "$A" = snd_hda_intel ] || stop "unexpected driver on the audio function: $A"
if lsmod | grep -qE '^(nvidia|nouveau|nova_core|nova_drm|nvidiafb)'; then stop "an NVIDIA or nouveau module is loaded"; fi
for m in nvidia nouveau; do
  modprobe -n -v $m 2>&1 | grep -qE "insmod .*/$m\.ko" && stop "modprobe $m would load the real module: the load guard is not working"
done
[ -z "$(find "/lib/modules/$(uname -r)/" \( -name 'nvidia.ko*' -o -name 'nvidia-drm.ko*' \) 2>/dev/null)" ] || stop "NVIDIA modules are inside the kernel module tree"
systemctl is-active --quiet nvidia-persistenced 2>/dev/null && stop "nvidia-persistenced is running"
pgrep -x nvidia-smi >/dev/null && stop "nvidia-smi is running"
[ "$(hw_win $ROOTPORT mem)" = "$ROOT_MEM" ] || stop "root port memory window is $(hexwin $ROOTPORT mem), not 81800000-8f9fffff"
[ "$(hw_win $ROOTPORT pref)" = "$ROOT_PREF" ] || stop "root port prefetchable window is $(hexwin $ROOTPORT pref), not c1700000-cf6fffff"
if [ "$SCOPE" = narrow ]; then   # 06:00.0 is kept, so its own windows must already be open [R1]
  [ "$(hw_win $BRIDGE mem)" = "$ROOT_MEM" ] && [ "$(hw_win $BRIDGE pref)" = "$ROOT_PREF" ] || stop "$BRIDGE does not forward the full root port windows (mem $(hexwin $BRIDGE mem), pref $(hexwin $BRIDGE pref)). Use a cold boot, or full"
fi
PS=$(cat "$(S $GPU)/power_state" 2>/dev/null || echo "?"); [ "$PS" = D0 ] || stop "GPU is in power state $PS, expected D0"
VF=$(cat "$(S $GPU)/sriov_numvfs" 2>/dev/null || echo "?"); [ "$VF" = 0 ] || stop "number of enabled virtual functions on the GPU is '$VF', expected 0"
C=$(contain $REMOVE); [ -z "$C" ] || stop "something that would be torn out lives below $REMOVE: $(echo $C)"
# Thunderbolt: the tunnel must be up, and full must not cut it [R1]
[ "$(cat /sys/bus/thunderbolt/devices/$TBDEV/authorized 2>/dev/null)" = 1 ] || stop "Thunderbolt device $TBDEV is not there or not authorized"
HR=$(cat /sys/module/thunderbolt/parameters/host_reset 2>/dev/null || echo "?")
say "thunderbolt: driver on $NHI=$(drv $NHI || true) host_reset=$HR domain0 deauthorization=$(cat /sys/bus/thunderbolt/devices/domain0/deauthorization 2>/dev/null || echo '?') (1 = software connection manager)"
if [ "$SCOPE" = full ] && [ -n "$(drv $NHI || true)" ] && [ "$HR" != N ]; then
  stop "full would unbind the thunderbolt driver with host_reset=$HR. On kernel 7.3 and later that resets the port and drops the GPU. Use narrow, or boot with thunderbolt.host_reset=0"
fi
# audio must not be playing: unbinding waits, without a time limit, for every open sound file [R7]
CARD=$(ls "$(S $AUD)/sound" 2>/dev/null | grep -oE '^card[0-9]+$' | head -1); CARD=${CARD#card}
if [ -n "$CARD" ]; then
  H=$(find /proc/[0-9]*/fd -lname "/dev/snd/pcmC${CARD}D*" 2>/dev/null | cut -d/ -f3 | sort -u | tr '\n' ' ')
  [ -z "$H" ] || stop "the GPU's sound card $CARD is in use by process $H"
  H=$(find /proc/[0-9]*/fd \( -lname "/dev/snd/controlC${CARD}" -o -lname "/dev/snd/hwC${CARD}D*" \) 2>/dev/null | cut -d/ -f3 | sort -u | tr '\n' ' ')
  [ -z "$H" ] || say "note: sound card $CARD control device is open in process $H(a sound server; it should let go on unbind)"
fi
U=$(grep -lsi 10de /usr/lib/udev/rules.d/*.rules /etc/udev/rules.d/*.rules /run/udev/rules.d/*.rules | tr '\n' ' '); [ -z "$U" ] || say "note: udev rules that mention NVIDIA: $U"
# Resizable BAR: exact capability, exact control value, 64 MB supported
CAPHDR=$(cfg $GPU ${REBAR_CAP}.l) && [ "${CAPHDR:4:4}" = 0015 ] || stop "no Resizable BAR capability at 0x$REBAR_CAP (header $CAPHDR)"
SUP=$(cfg $GPU "$(printf '%x' $((0x$REBAR_CAP + 4))).l") && [ $(( 16#$SUP & 0x400 )) -ne 0 ] || stop "BAR1 does not support 64 MB (capability $SUP)"
CTRL=$(cfg $GPU ${REBAR_CTRL}.l)
case "$CTRL" in 00000821|00000621) ;; *) stop "unexpected Resizable BAR control value $CTRL (expected 00000821 or 00000621)" ;; esac
say "link above GPU: $(cat "$(S $GPU)/current_link_speed") x$(cat "$(S $GPU)/current_link_width")"
OUT_BEFORE=$(outside)
show_state
say "will remove: $REMOVE ($SCOPE)"
say "OK: all guards passed"
flush; [ "$LOG_OK" = yes ] || stop "the log cannot be written or flushed"
if [ "$MODE" = check ]; then say ""; say "check mode: nothing was changed."; flush; exit 0; fi

# from here on a dropped SSH session or Ctrl-C must not stop the script between remove and rescan [R6]
trap '' HUP INT PIPE

# ------------------------------------------------------------------ 2. quiesce
mark "2. PCI autoprobe off, audio released, decode off"
PHASE="PCI autoprobe off, driver_override may be set, nothing else changed"
echo 0 > /sys/bus/pci/drivers_autoprobe || stop "cannot write drivers_autoprobe"
[ "$(cat /sys/bus/pci/drivers_autoprobe)" = 0 ] || stop "PCI autoprobe did not switch off"
lock_driver $AUD || stop "cannot set driver_override on the audio function"
lock_driver $GPU || stop "cannot set driver_override on the GPU"
if [ "$(drv $AUD || true)" = snd_hda_intel ]; then
  risky "unbind snd_hda_intel from $AUD"
  wr /sys/bus/pci/drivers/snd_hda_intel/unbind "$AUD" 20; RC=$?
  [ $RC -ne 124 ] || stop "the audio unbind is still blocked after 20 s (a program holds the sound card open)"
  [ $RC -eq 0 ] || stop "unbind failed"
  sleep 1
fi
[ -z "$(drv $AUD || true)" ] || stop "audio function is still bound to $(drv $AUD)"
[ -z "$(drv $GPU || true)" ] || stop "GPU got a driver: $(drv $GPU)"
PHASE="PCI autoprobe off, audio unbound, memory decode of the GPU functions off or partly off"
for d in $GPU $AUD; do
  risky "clear I/O, memory and bus master in COMMAND of $d"
  setpci -s "$d" COMMAND=0000:0007 || stop "COMMAND write failed on $d"      # clears bits 0 to 2 only
  decode_off $d || stop "COMMAND on $d still has decode or bus master set, or cannot be read ($(cfg $d COMMAND))"
  say "$d COMMAND=$(cfg $d COMMAND)"
done

# ------------------------------------------------------------------ 2b. link pin
mark "2b. pin the link above the GPU: target $PIN_NAME, autonomous speed changes off"
LS=$(cfg $PORT_ABOVE_GPU CAP_EXP+12.w) && [ $(( 16#$LS & 0x2bf0 )) -eq $((0x2040)) ] || stop "link not x4, up and idle before the pin (LnkSta $LS)"
say "before: port LnkCtl2=$(cfg $PORT_ABOVE_GPU CAP_EXP+30.w) LnkSta=$LS | GPU LnkCtl2=$(cfg $GPU CAP_EXP+30.w) LnkSta=$(cfg $GPU CAP_EXP+12.w)"
risky "write Link Control 2 on both ends (target $PIN + HASD)"
PHASE="PCI autoprobe off, audio unbound, decode off, link pin being written"
setpci -s "$PORT_ABOVE_GPU" CAP_EXP+30.w=002$PIN:002f || stop "Link Control 2 write failed on the port"
setpci -s "$GPU" CAP_EXP+30.w=002$PIN:002f || stop "Link Control 2 write failed on the GPU"
V=$(cfg $PORT_ABOVE_GPU CAP_EXP+30.w) && [ $(( 16#$V & 0x3f )) -eq $((0x20 | PIN)) ] || stop "the pin did not stick on the port (LnkCtl2 $V)"
V=$(cfg $GPU CAP_EXP+30.w) && [ $(( 16#$V & 0x3f )) -eq $((0x20 | PIN)) ] || stop "the pin did not stick on the GPU (LnkCtl2 $V)"
if [ $(( 16#$LS & 0xf )) -ne $PIN ]; then
  risky "retrain the link once (Link Control bit 5 on the port)"
  setpci -s "$PORT_ABOVE_GPU" CAP_EXP+10.w=0020:0020 || stop "retrain write failed"
fi
N=0; OKL=""
for i in $(seq 1 50); do     # ten equal good readings in a row, 5 s limit: speed = pin, x4, not training, link up
  LS=$(cfg $PORT_ABOVE_GPU CAP_EXP+12.w) || stop "port LnkSta unreadable or all ones after the pin ($LS). The link is gone"
  if [ $(( 16#$LS & 0x2bff )) -eq $(( 0x2040 | PIN )) ]; then N=$((N+1)); else N=0; fi
  [ $N -ge 10 ] && { OKL=yes; break; }; sleep 0.1
done
[ -n "$OKL" ] || stop "the link did not settle at $PIN_NAME x4 (last LnkSta $LS)"
[ "$(ids $GPU)" = "$GPU_ID" ] || stop "the GPU does not answer after the retrain (found: $(ids $GPU))"
say "after:  port LnkCtl2=$(cfg $PORT_ABOVE_GPU CAP_EXP+30.w) LnkSta=$LS | GPU LnkCtl2=$(cfg $GPU CAP_EXP+30.w) LnkSta=$(cfg $GPU CAP_EXP+12.w)"
say "link settled at $PIN_NAME x4"
CTRL=$(cfg $GPU ${REBAR_CTRL}.l)
case "$CTRL" in 00000821|00000621) ;; *) stop "Resizable BAR control is $CTRL after the retrain" ;; esac
decode_off $GPU || stop "GPU COMMAND changed during the pin ($(cfg $GPU COMMAND))"
PHASE="PCI autoprobe off, audio unbound, decode off, link pinned at $PIN_NAME"

# ------------------------------------------------------------------ 3. Resizable BAR
mark "3. BAR1 256 MB -> 64 MB"
if [ "$(cfg $GPU ${REBAR_CTRL}.l)" = 00000621 ]; then
  say "BAR1 is already 64 MB"
else
  risky "write Resizable BAR control 0x$REBAR_CTRL (size field 8 -> 6)"
  PHASE="PCI autoprobe off, audio unbound, decode off, BAR1 size may be changed. Do not enable the GPU"
  setpci -s "$GPU" ${REBAR_CTRL}.l=00000600:00001f00 || stop "Resizable BAR write failed"
  BACK=$(cfg $GPU ${REBAR_CTRL}.l); say "control read back: $BACK"
  [ "$BACK" = 00000621 ] || stop "Resizable BAR control is $BACK, expected 00000621"
fi
PHASE="PCI autoprobe off, audio unbound, decode off, BAR1 set to 64 MB but not yet placed. Do not enable the GPU"

# ------------------------------------------------------------------ 4. remove + rescan
mark "4. remove $REMOVE"
C=$(contain $REMOVE); [ -z "$C" ] || stop "something appeared below $REMOVE since the guards: $(echo $C)"
T=$(tree_now); [ "$T" = "$TREE" ] || stop "devices below $BRIDGE changed since the guards. Now: $T"
risky "remove $REMOVE"
PHASE="$REMOVE is being removed or is gone, PCI autoprobe off"
wr "$(S $REMOVE)/remove" 1 60; RC=$?
[ $RC -ne 124 ] || stop "remove is still running after 60 s. Do not rescan. Read dmesg, then power off"
[ $RC -eq 0 ] || stop "remove failed"
for i in 1 2 3 4 5 6 7 8 9 10; do [ -e "$(S $REMOVE)" ] || break; sleep 1; done
[ -e "$(S $REMOVE)" ] && stop "bridge still present 10 s after remove"
[ -e "$(S $GPU)" ] && stop "GPU still present after removing the bridge"
sleep 4
if [ "$SCOPE" = narrow ]; then [ "$(cat /sys/bus/thunderbolt/devices/$TBDEV/authorized 2>/dev/null)" = 1 ] || say "WARNING: Thunderbolt device $TBDEV is gone after the remove, the GPU will probably not come back"; fi
[ "$(cat /sys/bus/pci/drivers_autoprobe)" = 0 ] || stop "PCI autoprobe is no longer off, refusing to rescan"
mark "4b. rescan"
risky "global PCI rescan"
PHASE="rescanned, PCI autoprobe off, result not checked. Do NOT load a driver"
wr /sys/bus/pci/rescan 1 60; RC=$?
[ $RC -ne 124 ] || stop "rescan is still running after 60 s. Read dmesg, then power off"
[ $RC -eq 0 ] || stop "rescan write failed"
for i in $(seq 1 30); do [ -e "$(S $GPU)" ] && [ -e "$(S $AUD)" ] && break; sleep 1; done
flush
[ -e "$(S $GPU)" ] || { run lspci -tnn; stop "the GPU did not come back after the rescan. Power off, unplug the adapter, power on to get back to normal."; }
# identify first, then lock both functions and prove it [R5]
[ "$(ids $GPU)" = "$GPU_ID" ] || stop "device at $GPU is not the RTX 5070 Ti (found: $(ids $GPU))"
[ "$(ids $AUD)" = "$AUD_ID" ] || stop "audio function missing or different (found: $(ids $AUD))"
lock_driver $GPU || stop "cannot set driver_override on the GPU after the rescan"
lock_driver $AUD || stop "cannot set driver_override on the audio function after the rescan"
sleep 3; flush

# ------------------------------------------------------------------ 5. checks after
mark "5. checks after the rescan"
show_state
FAIL=""
bad() { say "FAIL: $*"; FAIL=yes; }
T=$(tree_now); [ "$T" = "$TREE" ] || bad "devices below $BRIDGE differ from before. Now: $T"
[ "$(cfg $GPU ${REBAR_CTRL}.l)" = 00000621 ] || bad "Resizable BAR control is $(cfg $GPU ${REBAR_CTRL}.l), not 00000621"
if check_res $GPU 0 $SZ_BAR0 "GPU BAR0" 0; then B0S=$RES_S; B0E=$RES_E; else FAIL=yes; fi
if check_res $GPU 1 $SZ_BAR1 "GPU BAR1" 1; then B1S=$RES_S; B1E=$RES_E; else FAIL=yes; fi
if check_res $GPU 3 $SZ_BAR3 "GPU BAR3" 1; then B3S=$RES_S; B3E=$RES_E; else FAIL=yes; fi
if check_res $AUD 0 $SZ_AUD "audio BAR0" 0; then AS=$RES_S; AE=$RES_E; else FAIL=yes; fi
# a config BAR register must be readable and hold the address the kernel thinks it holds
reg_is() { local v; v=$(cfg "$1" "$2") || { bad "$4 register $2 is unreadable ($v)"; return; }; [ $(( 16#$v & 0xfffffff0 )) -eq "$3" ] || bad "$4 register $2 is $v and does not match the kernel"; }
if [ -z "$FAIL" ]; then
  reg_is $GPU 10.l $B0S "GPU BAR0"; reg_is $GPU 14.l $B1S "GPU BAR1"; reg_is $GPU 1c.l $B3S "GPU BAR3"; reg_is $AUD 10.l $AS "audio BAR0"
  [ "$(cfg $GPU 18.l)" = 00000000 ] || bad "BAR1 high half is $(cfg $GPU 18.l), not zero"
  [ "$(cfg $GPU 20.l)" = 00000000 ] || bad "BAR3 high half is $(cfg $GPU 20.l), not zero"
  # no overlap between the four ranges
  RS=($B0S $B1S $B3S $AS); RE=($B0E $B1E $B3E $AE)
  for i in 0 1 2 3; do for j in 0 1 2 3; do [ $i -lt $j ] || continue
    [ ${RS[$i]} -le ${RE[$j]} ] && [ ${RS[$j]} -le ${RE[$i]} ] && bad "ranges $i and $j overlap"; done; done
  # every bridge on the way must be PROGRAMMED to forward these ranges [R3]
  for b in $CHAIN; do
    if W=$(hw_win $b mem); then w=($W)
      [ ${w[0]} -le $B0S ] && [ ${w[1]} -ge $B0E ] || bad "$(short $b) memory window does not cover BAR0"
      [ ${w[0]} -le $AS ] && [ ${w[1]} -ge $AE ] || bad "$(short $b) memory window does not cover the audio BAR"
    else bad "$(short $b) memory window closed, above 4 GiB or unreadable"; fi
    if W=$(hw_win $b pref); then w=($W)
      [ ${w[0]} -le $B1S ] && [ ${w[1]} -ge $B1E ] || bad "$(short $b) prefetchable window does not cover BAR1"
      [ ${w[0]} -le $B3S ] && [ ${w[1]} -ge $B3E ] || bad "$(short $b) prefetchable window does not cover BAR3"
    else bad "$(short $b) prefetchable window closed, above 4 GiB or unreadable"; fi
    for k in mem pref; do [ "$(hw_win $b $k)" = "$(kern_win $b $k)" ] || bad "$(short $b) $k window: registers say $(hexwin $b $k), the kernel says $(resline $b $([ $k = mem ] && echo 14 || echo 15))"; done
  done
fi
[ "$(hw_win $ROOTPORT mem)" = "$ROOT_MEM" ] && [ "$(hw_win $ROOTPORT pref)" = "$ROOT_PREF" ] || bad "the root port windows changed"
SPD=$(cat "$(S $GPU)/current_link_speed" 2>/dev/null); WID=$(cat "$(S $GPU)/current_link_width" 2>/dev/null)
say "link above GPU: $SPD x$WID"
[[ "$SPD" == "$PIN_NAME"* ]] && [ "$WID" = 4 ] || bad "link is not $PIN_NAME x4"
for d in $PORT_ABOVE_GPU $GPU; do V=$(cfg $d CAP_EXP+30.w) && [ $(( 16#$V & 0x3f )) -eq $((0x20 | PIN)) ] || bad "link pin on $(short $d) is gone after the rescan (LnkCtl2 $V)"; done
for i in 1 2 3 4 5; do   # five reads: link up (bit 13) and not training (bit 11)
  LS=$(cfg $PORT_ABOVE_GPU CAP_EXP+12.w) && [ $(( 16#$LS & 0x2bff )) -eq $(( 0x2040 | PIN )) ] || { bad "link above the GPU not up and stable at $PIN_NAME x4 (LnkSta $LS)"; break; }
  sleep 0.2
done
for d in $CHAIN $GPU $AUD; do
  P=$(cat "$(S $d)/power_state" 2>/dev/null); [ "$P" = D0 ] || bad "$(short $d) is in power state ${P:-unknown}, not D0"
done
OUT_AFTER=$(outside)
[ "$OUT_BEFORE" = "$OUT_AFTER" ] || { bad "PCI devices outside $ROOTPORT changed:"; run diff <(echo "$OUT_BEFORE") <(echo "$OUT_AFTER"); }
[ "$SCOPE" = full ] || [ "$(cat /sys/bus/thunderbolt/devices/$TBDEV/authorized 2>/dev/null)" = 1 ] || bad "Thunderbolt device $TBDEV is gone"
say "drivers below $BRIDGE (recreated functions stay without a driver, that is expected):"
for d in $TREE; do say "   $(short $d): $(drv $d || echo none)"; done
# nothing bound, nothing decoding, both functions locked. Run before AND after autoprobe goes back on. [R5]
idle_checks() {
  local d
  for d in $GPU $AUD; do
    [ -z "$(drv $d || true)" ] || bad "a driver is bound to $(short $d): $(drv $d)"
    [ "$(cat "$(S $d)/driver_override" 2>/dev/null)" = none ] || bad "driver_override on $(short $d) is not 'none'"
    decode_off $d || bad "COMMAND on $(short $d) has decode or bus master on, or is unreadable ($(cfg $d COMMAND))"
  done
  lsmod | grep -qE '^(nvidia|nouveau|nova_core|nova_drm)' && bad "an NVIDIA or nouveau module got loaded"
  return 0
}
idle_checks
[ -z "$FAIL" ] || stop "checks failed. Do NOT load a driver in this state. PCI autoprobe stays OFF."
PHASE="BARs placed and checked, switching PCI autoprobe back on"
echo 1 > /sys/bus/pci/drivers_autoprobe
[ "$(cat /sys/bus/pci/drivers_autoprobe)" = 1 ] || bad "PCI autoprobe did not switch back on"
sleep 1
idle_checks
[ -z "$FAIL" ] || { echo 0 > /sys/bus/pci/drivers_autoprobe; stop "something changed when autoprobe came back. Do NOT load a driver."; }
flush; [ "$LOG_OK" = yes ] || say "WARNING: the log on disk is incomplete, keep the terminal output"
say ""
say "===== T1 PASSED ($SCOPE): BAR0, BAR1, BAR3 and the audio BAR are assigned below 4 GiB, every bridge is programmed"
say "===== to forward them, nothing is bound, both functions have driver_override=none, PCI autoprobe is ON. ====="
say "===== Link pinned at $PIN_NAME x4 with autonomous speed changes off on both ends. ====="
say "Next step must set driver_override on the GPU itself. Do not unplug the adapter while powered on."
flush
exit 0
