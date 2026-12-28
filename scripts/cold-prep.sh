#!/bin/bash
# Deep Thought, adapter attached at boot ("cold"): get the card ready for the driver WITHOUT moving its BARs.
# Unbinds the audio function, locks both functions, clears decode, pins the link above the card
# (target $PIN + Hardware Autonomous Speed Disable on both ends, one retrain), checks nothing else changed.
#   sudo PIN=2 bash cold-prep.sh check | apply
set -u; export LC_ALL=C
MODE=${1:-}; case "$MODE" in check|apply) ;; *) echo "usage: sudo PIN=2 bash $0 check|apply"; exit 2 ;; esac
PIN=${PIN:-2}; case "$PIN" in 2) PN="5.0 GT/s" ;; 3) PN="8.0 GT/s" ;; *) echo "PIN must be 2 or 3"; exit 2 ;; esac
GPU=0000:0c:00.0; AUD=0000:0c:00.1; PORT=0000:0b:01.0
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
L=/var/log/deepthought/cold-prep-$(date +%m%d-%H%M%S).log; mkdir -p /var/log/deepthought; : >> "$L" || exit 1
say()  { printf '[%(%T)T] %s\n' -1 "$*" | tee -a "$L"; }
stop() { say "!!! STOP: $*"; sync; exit 1; }
risky(){ say ">>> about to: $*"; echo "<4>deepthought cold-prep about to: $*" > /dev/kmsg; sync --data "$L" 2>/dev/null || sync; sleep 1; }
S() { echo /sys/bus/pci/devices/$1; }
cfg() { local v; v=$(setpci -s "$1" "$2" 2>/dev/null) || { echo unreadable; return 1; }; [[ "$v" =~ ^[0-9a-f]+$ ]] || { echo unreadable; return 1; }; echo "$v"; [[ ! "$v" =~ ^f+$ ]]; }
drv() { [ -e "$(S $1)/driver" ] && basename "$(readlink "$(S $1)/driver")"; }
sig() { for r in 10.l 14.l 18.l 1c.l 20.l 13c.l; do cfg $GPU $r; done | tr '\n' ' '; cfg $AUD 10.l; }
say "===== cold prep ($MODE, pin $PN), $(date), kernel $(uname -r) ====="
[ "$(cat /sys/class/dmi/id/product_name)" = "MacBookPro16,1" ] || stop "wrong machine"
[ "$(cat $(S $GPU)/vendor) $(cat $(S $GPU)/device)" = "0x10de 0x2c05" ] || stop "no RTX 5070 Ti at $GPU"
[ "$(cat $(S $AUD)/vendor) $(cat $(S $AUD)/device)" = "0x10de 0x22e9" ] || stop "audio function not as expected"
readlink -f "$(S $GPU)" | grep -qF "/0000:00:01.1/0000:06:00.0/0000:07:01.0/0000:0a:00.0/$PORT/" || stop "GPU not on the expected path"
grep -qE '^(nvidia|nouveau|nova_core)' /proc/modules && stop "an NVIDIA or nouveau module is loaded"
[ -z "$(drv $GPU || true)" ] || stop "a driver is bound to the GPU: $(drv $GPU)"
A=$(drv $AUD || true); [ -z "$A" ] || [ "$A" = snd_hda_intel ] || stop "unexpected audio driver $A"
[ "$(cat /sys/bus/thunderbolt/devices/0-1/authorized 2>/dev/null)" = 1 ] || stop "adapter not authorized"
LS=$(cfg $PORT CAP_EXP+12.w) && [ $(( 16#$LS & 0x2bf0 )) -eq $((0x2040)) ] || stop "link not x4, up and idle (LnkSta $LS)"
B0=$(sig); say "registers before (BAR0 BAR1lo BAR1hi BAR3lo BAR3hi rebar | audio BAR0): $B0"
say "GPU COMMAND=$(cfg $GPU COMMAND) audio COMMAND=$(cfg $AUD COMMAND) | port LnkSta=$LS LnkCtl2=$(cfg $PORT CAP_EXP+30.w) | GPU LnkSta=$(cfg $GPU CAP_EXP+12.w) LnkCtl2=$(cfg $GPU CAP_EXP+30.w)"
say "bridge drivers: $(for b in 0000:00:01.1 0000:06:00.0 0000:07:01.0 0000:0a:00.0 $PORT; do echo -n "${b#0000:}=$(drv $b || echo none) "; done) thunderbolt on 08:00.0=$(drv 0000:08:00.0 || echo none)"
say "OK: guards passed"; [ "$MODE" = apply ] || { say "check mode: nothing was changed"; exit 0; }
trap '' HUP INT PIPE
for d in 0000:00:01.1 0000:06:00.0 0000:07:01.0 0000:0a:00.0 $PORT 0000:08:00.0 $GPU $AUD; do echo on > "$(S $d)/power/control" 2>/dev/null; done; sleep 1
echo none > "$(S $AUD)/driver_override"; echo none > "$(S $GPU)/driver_override"
[ "$(cat $(S $AUD)/driver_override)" = none ] && [ "$(cat $(S $GPU)/driver_override)" = none ] || stop "cannot lock the two functions"
if [ "$(drv $AUD || true)" = snd_hda_intel ]; then risky "unbind snd_hda_intel from $AUD"; ( echo $AUD > /sys/bus/pci/drivers/snd_hda_intel/unbind ) & p=$!
  for i in $(seq 1 100); do kill -0 $p 2>/dev/null || break; sleep 0.2; done; kill -0 $p 2>/dev/null && stop "audio unbind is blocked"; sleep 1; fi
[ -z "$(drv $AUD || true)" ] || stop "audio still bound"
for d in $GPU $AUD; do risky "clear I/O, memory and bus master in COMMAND of $d"; setpci -s $d COMMAND=0000:0007 || stop "COMMAND write failed"
  V=$(cfg $d COMMAND) && [ $(( 16#$V & 7 )) -eq 0 ] || stop "COMMAND of $d is $V"; done
risky "write Link Control 2 on both ends (target $PIN + HASD)"
setpci -s $PORT CAP_EXP+30.w=002$PIN:002f || stop "pin write failed on the port"; setpci -s $GPU CAP_EXP+30.w=002$PIN:002f || stop "pin write failed on the GPU"
if [ $(( 16#$LS & 0xf )) -ne $PIN ]; then risky "retrain the link once"; setpci -s $PORT CAP_EXP+10.w=0020:0020 || stop "retrain write failed"; fi
N=0; OK=""; for i in $(seq 1 50); do LS=$(cfg $PORT CAP_EXP+12.w) || stop "port LnkSta unreadable after the pin ($LS)"; if [ $(( 16#$LS & 0x2bff )) -eq $(( 0x2040 | PIN )) ]; then N=$((N+1)); else N=0; fi; [ $N -ge 10 ] && { OK=y; break; }; sleep 0.1; done
[ -n "$OK" ] || stop "link did not settle at $PN x4 (LnkSta $LS)"
for d in $PORT $GPU; do V=$(cfg $d CAP_EXP+30.w) && [ $(( 16#$V & 0x3f )) -eq $((0x20 | PIN)) ] || stop "pin did not stick on $d ($V)"; done
B1=$(sig); say "registers after:  $B1"
[ "$B0" = "$B1" ] || stop "BAR or Resizable BAR registers changed during the pin. Do NOT load a driver"
say "link: port LnkSta=$LS LnkCtl2=$(cfg $PORT CAP_EXP+30.w) | GPU LnkSta=$(cfg $GPU CAP_EXP+12.w) LnkCtl2=$(cfg $GPU CAP_EXP+30.w) | COMMAND gpu=$(cfg $GPU COMMAND) audio=$(cfg $AUD COMMAND)"
say "===== COLD PREP PASSED: link pinned at $PN x4, both functions locked and quiet, BARs untouched ====="
sync; exit 0
