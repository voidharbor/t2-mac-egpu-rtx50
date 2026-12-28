#!/bin/bash
# Deep Thought test T2: first attach of the NVIDIA 620.73.04 open modules to the RTX 5070 Ti, in small steps.
# Runs AFTER t1v2-bar-fix.sh passed in the same boot. Notes: agents/t2-driver-attach.notes.md
# REVIEWED COPY. Tags [R1] to [R5] point to agents/t2-review.md.
#
#   sudo bash t2-driver-attach.sh check    every precondition, changes nothing
#   sudo bash t2-driver-attach.sh probe    pin the link, insmod nvidia.ko, bind. The device is NOT opened
#   sudo bash t2-driver-attach.sh open     first open. THIS IS WHERE GSP BOOTS. Then nvidia-smi once
#   sudo bash t2-driver-attach.sh uvm      insmod nvidia-uvm.ko, then a tiny CUDA job
#   sudo bash t2-driver-attach.sh all      the four stages in a row, stops at the first failure
#
# EVERY STEP THAT CAN TOUCH THE HARDWARE, IN ORDER. Each one has a line "MARK <n> about to: ..." that is
# flushed to disk, printed, and written to the kernel log one second before the step.
#   check  no MARK  Config space reads only (setpci, sysfs text files). No BAR is read.
#   probe  MARK 1   Mask Ubuntu's 71-nvidia.rules in /run. Software only. Left alone, that rule sets the
#                   GPU's power/control to auto and starts helpers as soon as nvidia.ko registers.
#          MARK 2   power/control=on for the GPU, its audio function, every bridge above it and the
#                   Thunderbolt controller. Wakes a sleeping device, does nothing to one that is awake.
#          MARK 3   Check only: the link pin made by T1 (target speed + Hardware Autonomous Speed Disable on
#                   both ends) is still in place. No write, no retrain.
#          MARK 4   driver_override=nvidia on 0c:00.0, load two CPU crypto helpers. Software only.
#          MARK 5   insmod nvidia.ko. Config writes: memory decode and bus master on for the bridges and the
#                   GPU, mailbox at GPU config 0x9c. Six 32 bit BAR0 reads. No BAR1 or BAR3. No interrupt.
#   open   MARK 6   First open of /dev/nvidia0, held open by a background process. GSP BOOTS HERE: all of
#                   BAR0, interrupt handler, the GPU's first real DMA, then BAR3 and BAR1. "Wall B" is here.
#          MARK 7   nvidia-smi, one query, while the holder keeps the GPU up.
#   uvm    MARK 8   insmod nvidia-uvm.ko. Mostly software setup.
#          MARK 9   CUDA job, with its own marks: 9.1 cuInit, 9.2 context, 9.3 copy to video memory,
#                   9.4 compile, 9.5 run, 9.6 release, 9.7 process exit.
#          MARK 10  60 seconds idle, link registers read every 10 seconds.
#
# BEFORE "probe", in a second terminal on another computer, saved to a file there:
#   sudo dmesg --follow          the driver's own lines are what tells where a silent hang happened
# probe, open and uvm refuse to start when no other dmesg process runs. If you stream the kernel log another
# way (netconsole, journalctl -f), add the word remote-ok:   sudo bash t2-driver-attach.sh open remote-ok   [R2]
# This script also copies the kernel log to /var/log/deepthought/t2-<time>.kmsg and flushes it 5 times a second.
#
# It fails closed: a failed check stops before the next step and prints the state it left and the way back.
# It writes only to /run, /dev, /var/log/deepthought, sysfs and one PCI register. It installs and enables
# nothing. Never run it from boot, udev or a service. Everything it does is gone after a power off.
set -u
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
MODE=${1:-}
case "$MODE" in check|probe|open|uvm|all) ;; *) echo "usage: sudo bash $0 check|probe|open|uvm|all [remote-ok]"; exit 2 ;; esac
REMOTE=${2:-}; case "$REMOTE" in ''|remote-ok) ;; *) echo "usage: sudo bash $0 check|probe|open|uvm|all [remote-ok]"; exit 2 ;; esac

NV=620.73.04
KREL=$(uname -r)
MODDIR=/opt/deepthought/nvidia-$NV/$KREL
FWDIR=/lib/firmware/nvidia/$NV
LIBDIR=/usr/lib/x86_64-linux-gnu
GPU=0000:0c:00.0;  GPU_ID="0x10de 0x2c05 0x030000"      # vendor device class
AUD=0000:0c:00.1;  AUD_ID="0x10de 0x22e9 0x040300"
BRIDGE=0000:06:00.0
ROOTPORT=0000:00:01.1
NHI=0000:08:00.0
PORT=0000:0b:01.0                                        # the port above the GPU
CHAIN="0000:00:01.1 0000:06:00.0 0000:07:01.0 0000:0a:00.0 0000:0b:01.0"     # bridges from root port to GPU
TREE="0000:07:00.0 0000:07:01.0 0000:07:02.0 0000:07:04.0 0000:08:00.0 0000:09:00.0 0000:0a:00.0 0000:0b:01.0 0000:0b:02.0 0000:0b:04.0 0000:0c:00.0 0000:0c:00.1 0000:27:00.0"
ROOT_MEM="$((0x81800000)) $((0x8f9fffff))"; ROOT_PREF="$((0xc1700000)) $((0xcf6fffff))"
REBAR_CTRL=13c
SZ_BAR0=$((64*1048576)); SZ_BAR1=$((64*1048576)); SZ_BAR3=$((32*1048576)); SZ_AUD=16384
REBAR_WANT=00000621
if [ "$COLD" = 1 ]; then
  TREE="0000:07:00.0 0000:07:01.0 0000:07:02.0 0000:07:04.0 0000:08:00.0 0000:09:00.0 0000:0a:00.0 0000:0b:01.0 0000:0b:02.0 0000:0b:04.0 0000:0c:00.0 0000:0c:00.1 0000:0d:00.0"
  SZ_BAR1=$((256*1048576)); REBAR_WANT=00000821
fi
MIN_FREE_MB=2048                                         # a cautious round number, not a documented need
# Link speed the T1 script pinned (PIN=2: 5 GT/s, PIN=3: 8 GT/s), with autonomous speed changes off on both ends.
PIN=${PIN:-2}
# COLD=1: card as it comes up when the adapter is attached at boot. BAR1 (256 MB) and BAR3 sit in the firmware's
# 64-bit window above 4 GiB, Resizable BAR is untouched (0x821), the adapter's USB controller is 0d:00.0.
COLD=${COLD:-0}
case "$PIN" in 2) PIN_NAME="5.0 GT/s" ;; 3) PIN_NAME="8.0 GT/s" ;; *) echo "PIN must be 2 or 3"; exit 2 ;; esac

# nvidia.ko parameters, reasons in agents/nvidia-driver-map.md sections 2, 4 and 6
#   GpuInitOnProbe=0            without it insmod itself boots GSP and there is no gap for a marker
#   EnableMSI=0                 wired interrupt, as the controller planned
#   EnableResizableBar=0        the driver must not resize or move BARs
#   DynamicPowerManagement=0, EnableS0ixPowerManagement=0    no runtime power down
#   EnableNonblockingOpen=0     the open runs in the process that asked, so its marker is exact
#   ModifyDeviceFiles=0         driver and libraries do not create or change /dev nodes
#   ResmanDebugLevel=0 and RmMsg=":"    both are needed for the full log
#   RmGspBootRetryAttempts=1    one GSP boot attempt, not four
NV_INTS="NVreg_GpuInitOnProbe=0 NVreg_EnableMSI=0 NVreg_EnableResizableBar=0 NVreg_DynamicPowerManagement=0 NVreg_EnableS0ixPowerManagement=0 NVreg_EnableNonblockingOpen=0 NVreg_ModifyDeviceFiles=0 NVreg_ResmanDebugLevel=0"
NV_ARGS=($NV_INTS NVreg_RmMsg=: NVreg_RegistryDwords=RmGspBootRetryAttempts=1)
# QUIET=1: the same driver settings without the two diagnostic log keys (they print tens of thousands of lines)
if [ "${QUIET:-0}" = 1 ]; then
  NV_INTS=${NV_INTS/ NVreg_ResmanDebugLevel=0/}
  NV_ARGS=($NV_INTS NVreg_RegistryDwords=RmGspBootRetryAttempts=1)
fi

[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
umask 077
LOGDIR=/var/log/deepthought; mkdir -p "$LOGDIR" || { echo "cannot create $LOGDIR"; exit 1; }
RUN=/run/deepthought; mkdir -p -m 0755 "$RUN" || { echo "cannot create $RUN"; exit 1; }
LOG=$LOGDIR/t2-$(date +%m%d-%H%M%S).log; KLOG=${LOG%.log}.kmsg
: >> "$LOG" || { echo "cannot write $LOG"; exit 1; }     # no log, no run
exec 8> "$RUN/t2.lock"; flock -n 8 || { echo "another T2 run is active"; exit 1; }
BOOT=$(cat /proc/sys/kernel/random/boot_id)
STATE=$RUN/t2.state; BARS=$RUN/t2.bars; HOLD_PID=$RUN/t2-holder.pid; HOLD_OUT=$RUN/t2-holder.out; OUT=$RUN/t2-cmd.out

# ------------------------------------------------------------------ logging
# The file gets every line first, then the terminal, so a stuck terminal cannot hold back the disk copy.
LEVEL=0; LOG_OK=yes; FAIL=""; KTAG=""; FOLLOW=""
say()   { local l; printf -v l '[%(%T)T] %s' -1 "$*"; printf '%s\n' "$l" >> "$LOG" || LOG_OK=no; printf '%s\n' "$l" 2>/dev/null; return 0; }   # always 0: a dead terminal is not a failed check [R3]
# --data on purpose. Ubuntu 26.04 ships the Rust coreutils: there "sync FILE" ignores FILE, syncs every file system
# and never reports an error. "sync --data FILE" is fdatasync on that one file, with a real exit code. [R1]
flush() { sync --data "$LOG" 2>/dev/null || LOG_OK=no; }
kmsg()  { { printf '<4>deepthought T2 %s\n' "$*" > /dev/kmsg; } 2>/dev/null; }
part()  { say ""; say "=== $*"; flush; }
bad()   { say "FAIL: $*"; FAIL=yes; }
note()  { say "note: $*"; }
sayfile() { local l; while IFS= read -r l || [ -n "$l" ]; do say "   $l"; done < "$1"; }
# marker in front of a step: on disk and in the kernel log first, then one second for the remote copy to leave
mark()  { say ""; say "MARK $1 about to: $2"; flush; kmsg "MARK $1 about to: $2"
          [ "$LOG_OK" = yes ] || stop "the log cannot be written or flushed, refusing step $1"; sleep 1
          # proof that the marker is in the kernel log, which is what leaves the machine, and in its copy on disk [R2]
          [ -n "$FOLLOW" ] && grep -qF "T2 MARK $1 about to: " "$KLOG" && sync --data "$KLOG" 2>/dev/null || stop "MARK $1 did not arrive in $KLOG. The kernel log is not being copied, refusing step $1"; }
back() {
  case "$LEVEL" in
    0) say "Left behind: this run changed nothing." ;;
    1) say "Left behind: no NVIDIA module loaded. Possibly set: driver_override=nvidia on the GPU, the link pin, power/control=on, the udev mask in /run."
       say "Way back: echo none > $(S $GPU)/driver_override ; rm -f /run/udev/rules.d/71-nvidia.rules ; udevadm control --reload"
       say "The link pin and power/control=on do no harm and are gone after a power off." ;;
    2) say "Left behind: insmod nvidia.ko was tried. The GPU was not opened by this script, so GSP should not have booted."
       say "Way back if nvidia is loaded, insmod returned and the link is up: rmmod nvidia, then echo none > $(S $GPU)/driver_override"
       say "If insmod never returned, or anything read all ones: no rmmod. Cold boot as below." ;;
    3) say "Left behind: the GPU was opened, or an open was tried. GSP may be running or half started."
       say "Do NOT retry, rmmod, reset the card or run nvidia-bug-report.sh. A second GSP start needs a power cycled card."
       say "If everything is healthy and you only want to unload: kill the holder (pid $(cat "$HOLD_PID" 2>/dev/null || echo none)), wait for it to end, rmmod nvidia_uvm, rmmod nvidia. The kill shuts GSP down and can itself hang." ;;
  esac
  [ "$LEVEL" -lt 2 ] || say "Cold boot: save the logs, power off, unplug the adapter, switch the dock's power supply off for 30 s, power on, plug in, run T1 again. If power off hangs, hold the power button."
}
stop()  { say ""; say "!!! STOP: $*"; kmsg "STOP: $*"; back; say "Logs: $LOG and $KLOG"; flush; exit 1; }
cleanup() { [ -z "$FOLLOW" ] || kill $FOLLOW 2>/dev/null; }
trap cleanup EXIT
follow() { # copy new kernel lines to their own file and flush it 5 times a second
  [ -z "$FOLLOW" ] || return 0
  [ "$REMOTE" = remote-ok ] || pgrep -x dmesg > /dev/null || stop "no 'sudo dmesg --follow' is running for the other computer. Start it there first, or add the word remote-ok if the kernel log leaves this machine another way"   # [R2]
  KTAG="kernel log starts $$-$(date +%s)"; kmsg "$KTAG"
  : > "$KLOG" || stop "cannot write $KLOG"
  dmesg --follow-new --time-format iso >> "$KLOG" 2>&1 8>&- & FOLLOW=$!
  ( while sleep 0.2; do sync --data "$KLOG"; done ) 8>&- 2>/dev/null & FOLLOW="$FOLLOW $!"
  sleep 0.5; kill -0 ${FOLLOW%% *} 2>/dev/null || stop "dmesg --follow-new does not run, there would be no local kernel log"
}
# Everything since follow(), from the file. The ring buffer is only 256 KiB on this Mac and the verbose driver log
# can push an Xid out of it before it is looked at. [R4]
klog() { sleep 0.3; cat "$KLOG"; }
klog_tail() { say "last NVIDIA kernel lines (all of them are in $KLOG):"; klog | grep -E 'NVRM|nvidia-uvm|nvidia_uvm' | grep -v 'deepthought T2' | tail -n "$1" > "$OUT.k"; sayfile "$OUT.k"; }
KERR='NVRM: Xid|allen off the bus|RmInitAdapter failed|rm_init_adapter failed|unexpected WPR2|DMAR:.*(fault|FAULT)|AER: .*(rror|atal)|PCIe Bus Error|nobody cared|BUG: |Oops: |soft lockup|rcu.*stall|D3cold to D0'
klog_bad() { # errors that mean stop
  local e; e=$(klog | grep -E "$KERR" | tail -5)
  [ -z "$e" ] || { bad "kernel log shows errors:"; printf '%s\n' "$e" > "$OUT.k"; sayfile "$OUT.k"; }
  kill -0 ${FOLLOW%% *} 2>/dev/null || bad "the local kernel log copy has stopped, so errors could be missed"   # [R4]
}
ring_bad() { # the same errors since nvidia.ko was loaded, so also between two runs of this script [R5]
  local a e; a=$(dmesg) && [ -n "$a" ] || { bad "dmesg gives nothing"; return; }
  a=${a##*'deepthought T2 MARK 5 about to'}; e=$(grep -E "$KERR" <<< "$a" | tail -5)
  [ -z "$e" ] || { bad "kernel log shows errors since nvidia.ko was loaded:"; printf '%s\n' "$e" > "$OUT.k"; sayfile "$OUT.k"; }
}

# ------------------------------------------------------------------ state of this boot
st_get() { [ "$(sed -n 's/^boot=//p' "$STATE" 2>/dev/null)" = "$BOOT" ] && sed -n "s/^$1=//p" "$STATE" | tail -1; }
st_set() { [ "$(sed -n 's/^boot=//p' "$STATE" 2>/dev/null)" = "$BOOT" ] || echo "boot=$BOOT" > "$STATE"
           echo "$1=$2" >> "$STATE" && [ "$(st_get "$1")" = "$2" ] || stop "cannot write $STATE"; }
need()   { [ "$(st_get "$1")" = pass ] || stop "stage '$1' has not passed in this boot (state: $(st_get "$1" || true)). Run it first"; }
once()   { [ -z "$(st_get "$1")" ] || stop "stage '$1' was already started in this boot (state: $(st_get "$1")). It runs once per boot"; }

# ------------------------------------------------------------------ PCI helpers (from t1v2-bar-fix.reviewed.sh)
S() { echo "/sys/bus/pci/devices/$1"; }
short() { echo "${1#0000:}"; }
ids() { [ -e "$(S "$1")" ] && echo "$(cat "$(S "$1")/vendor") $(cat "$(S "$1")/device") $(cat "$(S "$1")/class")"; }
drv() { [ -e "$(S "$1")/driver" ] && basename "$(readlink "$(S "$1")/driver")"; }
ovr() { cat "$(S "$1")/driver_override" 2>/dev/null; }
# one config register as hex. Fails on an empty, malformed or all-ones answer
cfg() {
  local v; v=$(setpci -s "$1" "$2" 2>/dev/null) || { echo unreadable; return 1; }
  [[ "$v" =~ ^([0-9a-f]{2}|[0-9a-f]{4}|[0-9a-f]{8})$ ]] || { echo unreadable; return 1; }
  echo "$v"; [[ ! "$v" =~ ^f+$ ]]
}
tree_now() { find "$(readlink -f "$(S $BRIDGE)")" -mindepth 1 -type d -name '0000:??:??.?' -printf '%f\n' 2>/dev/null | sort | tr '\n' ' ' | sed 's/ $//'; }
resline() { sed -n "$(( $2 + 1 ))p" "$(S "$1")/resource" 2>/dev/null | sed 's/0x//g'; }
# one memory resource: assigned, below 4 GiB, aligned, exact size and type. Sets RES_S and RES_E (decimal)
check_res() { # dev index want_size name want_pref64(0|1)
  local st="" en="" fl="" s e f line; read -r st en fl <<< "$(resline "$1" "$2")"
  [[ "$fl" =~ ^[0-9a-f]{16}$ ]] || { bad "$4: no resource line"; return 1; }
  if [ "$COLD" = 1 ] && [ "$5" = 1 ]; then
    [[ "$st" =~ ^000000[0-9a-f]{10}$ && "$en" =~ ^000000[0-9a-f]{10}$ ]] || { bad "$4: malformed ($st $en)"; return 1; }
    s=$((16#$st)); e=$((16#$en)); f=$((16#$fl))
  else
    [[ "$st" =~ ^00000000[0-9a-f]{8}$ && "$en" =~ ^00000000[0-9a-f]{8}$ ]] || { bad "$4: not below 4 GiB or malformed ($st $en)"; return 1; }
    s=$((16#${st:8})); e=$((16#${en:8})); f=$((16#$fl))
  fi
  [ $s -ne 0 ] && [ $e -ne 0 ] && [ $e -ne $((16#ffffffff)) ] || { bad "$4: not assigned ($st $en). Did T1 pass in this boot?"; return 1; }
  [ $(( f & 0x30000000 )) -eq 0 ] || { bad "$4: flagged unset or disabled ($fl)"; return 1; }
  [ $(( f & 0x200 )) -ne 0 ] || { bad "$4: not a memory resource ($fl)"; return 1; }
  [ $(( f & 0x102000 )) -eq $(( $5 * 0x102000 )) ] || { bad "$4: wrong memory type ($fl)"; return 1; }
  [ $(( e - s + 1 )) -eq "$3" ] || { bad "$4: size is $(( (e - s + 1) / 1024 )) KiB, expected $(( $3 / 1024 )) KiB"; return 1; }
  [ $(( s % $3 )) -eq 0 ] || { bad "$4: start $st is not aligned"; return 1; }
  printf -v line '%s: 0x%010x-0x%010x (%d KiB) ok' "$4" $s $e $(( (e - s + 1) / 1024 )); say "$line"
  RES_S=$s; RES_E=$e
}
# bridge window as "start end" decimal, from the bridge registers. Fails when closed, above 4 GiB or unreadable
hw_win() { # bridge mem|pref
  local v lo hi b l
  case "$2" in mem) v=$(cfg "$1" 20.l) || return 1 ;; *) v=$(cfg "$1" 24.l) || return 1 ;; esac
  lo=$((16#${v:4:4})); hi=$((16#${v:0:4}))
  if [ "$2" = pref ] && [ $(( lo & 0xf )) -eq 1 ]; then
    [ "$(cfg "$1" 28.l)" = 00000000 ] && [ "$(cfg "$1" 2c.l)" = 00000000 ] || return 1
  fi
  b=$(( (lo & 0xfff0) << 16 )); l=$(( ((hi & 0xfff0) << 16) | 0xfffff )); [ $b -le $l ] || return 1
  echo "$b $l"
}
covers() { # bridge kind start end name
  local w; w=($(hw_win "$1" "$2")); [ ${#w[@]} = 2 ] && [ ${w[0]} -le "$3" ] && [ ${w[1]} -ge "$4" ] || bad "$(short "$1") $2 window is closed, high, unreadable or does not cover $5"
}
reg_is() { local v; v=$(cfg "$1" "$2") && [ $(( 16#$v & 0xfffffff0 )) -eq "$3" ] || bad "$4: config register $2 is '$v' and does not match the kernel"; }
layout() { # BARs, bridge windows, Resizable BAR
  local b s0 e0 s1 e1 s3 e3 sa ea i j rs re v
  check_res $GPU 0 $SZ_BAR0 "GPU BAR0" 0 || return; s0=$RES_S e0=$RES_E
  check_res $GPU 1 $SZ_BAR1 "GPU BAR1" 1 || return; s1=$RES_S e1=$RES_E
  check_res $GPU 3 $SZ_BAR3 "GPU BAR3" 1 || return; s3=$RES_S e3=$RES_E
  check_res $AUD 0 $SZ_AUD "audio BAR0" 0 || return; sa=$RES_S ea=$RES_E
  if [ "$COLD" = 1 ]; then
    reg_is $GPU 10.l $s0 "GPU BAR0"; reg_is $AUD 10.l $sa "audio BAR0"
    reg_is $GPU 14.l $(( s1 & 0xffffffff )) "GPU BAR1 low"; reg_is $GPU 1c.l $(( s3 & 0xffffffff )) "GPU BAR3 low"
    [ "$(cfg $GPU 18.l)" = "$(printf '%08x' $(( s1 >> 32 )))" ] || bad "BAR1 high half is $(cfg $GPU 18.l), the kernel has $(printf '%08x' $(( s1 >> 32 )))"
    [ "$(cfg $GPU 20.l)" = "$(printf '%08x' $(( s3 >> 32 )))" ] || bad "BAR3 high half is $(cfg $GPU 20.l), the kernel has $(printf '%08x' $(( s3 >> 32 )))"
    for b in $CHAIN; do covers $b mem $s0 $e0 BAR0; covers $b mem $sa $ea "the audio BAR"
      say "bridge $(short $b) prefetchable registers: $(cfg $b 24.l) $(cfg $b 28.l) $(cfg $b 2c.l) (64-bit window set by the firmware)"; done
    say "COLD layout: BAR1 at $(printf '0x%x' $s1) and BAR3 at $(printf '0x%x' $s3) are ABOVE 4 GiB. First access to them comes after the card firmware is up."
  else
  reg_is $GPU 10.l $s0 "GPU BAR0"; reg_is $GPU 14.l $s1 "GPU BAR1"; reg_is $GPU 1c.l $s3 "GPU BAR3"; reg_is $AUD 10.l $sa "audio BAR0"
  for v in 18.l 20.l; do [ "$(cfg $GPU $v)" = 00000000 ] || bad "high half of a 64 bit BAR (register $v) is $(cfg $GPU $v), not zero"; done
  rs=($s0 $s1 $s3 $sa); re=($e0 $e1 $e3 $ea)
  for i in 0 1 2; do for (( j = i + 1; j < 4; j++ )); do
    [ ${rs[$i]} -le ${re[$j]} ] && [ ${rs[$j]} -le ${re[$i]} ] && bad "BAR ranges $i and $j overlap"; done; done
  for b in $CHAIN; do
    covers $b mem $s0 $e0 BAR0; covers $b mem $sa $ea "the audio BAR"; covers $b pref $s1 $e1 BAR1; covers $b pref $s3 $e3 BAR3
  done
  [ "$(hw_win $ROOTPORT mem)" = "$ROOT_MEM" ] && [ "$(hw_win $ROOTPORT pref)" = "$ROOT_PREF" ] || bad "the root port windows changed"
  fi
  v=$(cfg $GPU ${REBAR_CTRL}.l); [ "$v" = $REBAR_WANT ] && say "Resizable BAR control: $v ok" || bad "Resizable BAR control is $v, not $REBAR_WANT"
}
bar_sig() { sed -n '1p;2p;4p' "$(S $GPU)/resource"; sed -n 1p "$(S $AUD)/resource"; local r; for r in 10.l 14.l 18.l 1c.l 20.l ${REBAR_CTRL}.l; do cfg $GPU $r; done; }
bars_same() { if [ "$(bar_sig)" = "$(cat "$BARS")" ]; then say "BARs and Resizable BAR are the same as before insmod"; else bad "BARs changed since before insmod. Now:"; bar_sig > "$OUT.k"; sayfile "$OUT.k"; fi; }
link_line() {
  say "link: port $(short $PORT) LnkSta=$(cfg $PORT CAP_EXP+12.w) LnkCtl2=$(cfg $PORT CAP_EXP+30.w) LnkCtl=$(cfg $PORT CAP_EXP+10.w) DevSta=$(cfg $PORT CAP_EXP+0a.w) | GPU LnkSta=$(cfg $GPU CAP_EXP+12.w) LnkCtl2=$(cfg $GPU CAP_EXP+30.w) DevSta=$(cfg $GPU CAP_EXP+0a.w) COMMAND=$(cfg $GPU COMMAND)"
}
# LnkSta: bits 3:0 speed, 9:4 width, 11 training, 13 data link active (port side only)
#   gen3   ten good readings in 2 s, any miss is a failure. For use before the GPU is opened
#   any    any speed at x4. Ten good readings in a row within 10 s: a running driver may change the speed
link_steady() { # gen3 | any
  local n=0 miss=0 i max=10 p g mp=$((0x2bff)) wp=$((0x2040 | PIN)) mg=$((0x0bff)) wg=$((0x0040 | PIN))
  [ "$1" = gen3 ] || { max=50; mp=$((0x2bf0)); wp=$((0x2040)); mg=$((0x0bf0)); wg=$((0x0040)); }
  for (( i = 1; i <= max; i++ )); do
    p=$(cfg $PORT CAP_EXP+12.w) && g=$(cfg $GPU CAP_EXP+12.w) || { bad "link registers unreadable or all ones (port $p, GPU ${g:-not read})"; return; }
    if (( (16#$p & mp) == wp && (16#$g & mg) == wg )); then n=$((n+1)); else n=0; miss=$((miss+1)); say "link reading $i not steady: port LnkSta=$p GPU LnkSta=$g"; fi
    [ $n -lt 10 ] || { say "link steady ($1), ten readings: port LnkSta=$p GPU LnkSta=$g, unsteady readings before that: $miss"; return; }
    [ "$1" = any ] || [ $miss -eq 0 ] || break
    sleep 0.2
  done
  bad "link not steady at x4 ($1), last port LnkSta=$p GPU LnkSta=$g"
}
pinned() { local v w; v=$(cfg $PORT CAP_EXP+30.w) && [ $(( 16#$v & 0x3f )) -eq $((0x20 | PIN)) ] && w=$(cfg $GPU CAP_EXP+30.w) && [ $(( 16#$w & 0x3f )) -eq $((0x20 | PIN)) ]; }
pin_note() { pinned && say "link pin is still in place on both ends" || say "WARNING: something changed Link Control 2 (port $(cfg $PORT CAP_EXP+30.w), GPU $(cfg $GPU CAP_EXP+30.w)). The pin is gone. Record this, it is evidence for the link speed theory"; }

# wait for a background process without letting a blocked kernel call block this script. 124 = still running
waitfor() { # pid seconds label
  local t=0
  while kill -0 "$1" 2>/dev/null; do
    [ $t -lt $(( $2 * 5 )) ] || return 124
    sleep 0.2; t=$((t+1)); [ $(( t % 50 )) -ne 0 ] || { say "... $3 still running after $(( t / 5 )) s"; flush; }
  done
  wait "$1"
}
users() { # processes that hold an NVIDIA device file
  find /proc/[0-9]*/fd -lname '/dev/nvidia*' 2>/dev/null | cut -d/ -f3 | sort -un | tr '\n' ' '
}
# fwupd is here because it inspects PCI and Thunderbolt devices by itself. Stop it by hand for the test
pollers() { pgrep -lx 'nvidia-smi|nvidia-persiste|nvidia-powerd|nvidia-debugdum|nvidia-settings|nvtop|nvitop|gpustat|ollama|fwupd|gpu-manager|apt|apt-get|dpkg' | tr '\n' ' '; }
nv_loaded() { sed -nE 's/^((nvidia|nouveau|nova_core|nova_drm|nvidiafb)[^ ]*) .*/\1/p' /proc/modules | sort | tr '\n' ' ' | sed 's/ $//'; }
quiet_checks() { # nothing else on this machine may open the GPU
  local u p
  u=$(pollers); [ -z "$u" ] || bad "a program that may touch the GPU or change packages is running: $u"
  for p in nvidia-persistenced nvidia-powerd; do
    case "$(systemctl show -p ActiveState --value $p.service 2>/dev/null)" in inactive|failed) ;; *) bad "$p.service is not stopped" ;; esac
  done
  case "$(systemctl is-enabled nvidia-persistenced.service 2>/dev/null)" in masked*) ;; *) bad "nvidia-persistenced.service is not masked" ;; esac
}

# ------------------------------------------------------------------ stage check
preconditions() { # changes nothing
  local d m p v a f t n
  part "machine and devices"
  [ "$(cat /sys/class/dmi/id/product_name)" = "MacBookPro16,1" ] || stop "this is not the MacBookPro16,1 the addresses were written for"
  [ "$(ids $GPU)" = "$GPU_ID" ] || stop "no RTX 5070 Ti at $GPU (found: $(ids $GPU))"
  [ "$(ids $AUD)" = "$AUD_ID" ] || stop "audio function at $AUD is not the expected one (found: $(ids $AUD))"
  readlink -f "$(S $GPU)" | grep -qF "/$ROOTPORT/$BRIDGE/0000:07:01.0/0000:0a:00.0/$PORT/" || stop "GPU is not on the expected path: $(readlink -f "$(S $GPU)")"
  t=$(tree_now); [ "$t" = "$TREE" ] || bad "devices below $BRIDGE differ from the expected list. Now: $t"
  a=$(nv_loaded); [ -z "$a" ] || stop "NVIDIA or nouveau modules are loaded: $a"
  for d in $GPU $AUD; do
    [ -z "$(drv $d || true)" ] || bad "a driver is bound to $(short $d): $(drv $d)"
    [ "$(ovr $d)" = none ] || bad "driver_override on $(short $d) is '$(ovr $d)', not 'none'. T1 leaves it at none"
    v=$(cfg $d COMMAND) && [ $(( 16#$v & 7 )) -eq 0 ] || bad "$(short $d) COMMAND is $v. After T1 memory, I/O and bus master are off"
  done
  v=$(cat "$(S $GPU)/sriov_numvfs" 2>/dev/null); [ "$v" = 0 ] || bad "enabled virtual functions on the GPU: '$v', expected 0"
  [ "$(cat /sys/bus/pci/drivers_autoprobe)" = 1 ] || bad "PCI autoprobe is off, nvidia.ko could not bind"
  for d in $CHAIN $GPU $AUD; do p=$(cat "$(S $d)/power_state" 2>/dev/null); [ "$p" = D0 ] || bad "$(short $d) is in power state ${p:-unknown}, not D0"; done
  say "IOMMU domain type of the GPU: $(cat "$(S $GPU)/iommu_group/type" 2>/dev/null || echo '?') (identity = passthrough)"
  if [ -n "$(drv $NHI || true)" ]; then
    [ "$(cat /sys/bus/thunderbolt/devices/0-1/authorized 2>/dev/null)" = 1 ] || bad "Thunderbolt device 0-1 is missing or not authorized"
  else note "no driver on the Thunderbolt controller $(short $NHI). Expected after the full T1, the tunnel stays up by itself"; fi
  note "thunderbolt.clx=$(cat /sys/module/thunderbolt/parameters/clx 2>/dev/null || echo '?') (Y means lane sleep is allowed, see agents/blackwell-thunderbolt.md 3.4)"

  part "memory windows"; layout

  part "link"; link_line
  v=$(cat "$(S $GPU)/current_link_speed") ; p=$(cat "$(S $GPU)/current_link_width")
  [[ "$v" == "$PIN_NAME"* ]] && [ "$p" = 4 ] && say "link: $v x$p" || bad "link is '$v' x$p, not $PIN_NAME x4"
  link_steady gen3
  pinned || bad "the link is not pinned at $PIN_NAME with autonomous speed changes off on both ends (port $(cfg $PORT CAP_EXP+30.w), GPU $(cfg $GPU CAP_EXP+30.w)). T1 does that"

  part "driver files"
  for m in nvidia nvidia-uvm; do
    f=$MODDIR/$m.ko; [ -r "$f" ] || { bad "$f is missing"; continue; }
    v=$(modinfo -F vermagic "$f"); [ "${v%% *}" = "$KREL" ] || bad "$m.ko is built for '$v', the kernel is $KREL"
    a=$(modinfo -F vermagic thunderbolt 2>/dev/null); [ -z "$a" ] || [ "${a% }" = "${v% }" ] || bad "$m.ko vermagic '$v' differs from the kernel's own modules '$a'"
    [ "$(modinfo -F version "$f")" = $NV ] || bad "$m.ko is version $(modinfo -F version "$f"), not $NV"
    say "$m.ko: $NV, vermagic $v, sha256 $(sha256sum < "$f" | cut -c1-64)"
  done
  [ -z "$(modinfo -F depends "$MODDIR/nvidia.ko" 2>/dev/null)" ] || bad "nvidia.ko has module dependencies this script does not know"
  [ "$(modinfo -F depends "$MODDIR/nvidia-uvm.ko" 2>/dev/null)" = nvidia ] || bad "nvidia-uvm.ko does not depend on nvidia alone"
  a=$(modinfo -p "$MODDIR/nvidia.ko" 2>/dev/null | cut -d: -f1)
  for p in "${NV_ARGS[@]}"; do grep -qx "${p%%=*}" <<< "$a" || bad "nvidia.ko does not know the parameter ${p%%=*}"; done
  for f in gsp_ga10x.bin ucodes_ga10x.bin; do ls "$FWDIR/$f" "$FWDIR/$f".xz "$FWDIR/$f".zst 2>/dev/null | grep -q . || bad "firmware $FWDIR/$f is missing"; done
  v=$(cat /sys/module/firmware_class/parameters/path 2>/dev/null); [ -z "${v// /}" ] || bad "a custom firmware path is set: $v"
  [ "$(cat /proc/sys/kernel/modules_disabled)" = 0 ] || bad "module loading is disabled"
  [ -x /usr/bin/nvidia-smi ] || bad "/usr/bin/nvidia-smi is missing"
  [ -e $LIBDIR/libnvidia-ml.so.$NV ] || bad "libnvidia-ml.so.$NV is missing (nvidia-smi and driver versions must match)"
  [ -z "$(find "/lib/modules/$KREL/" \( -name 'nvidia.ko*' -o -name 'nvidia-uvm.ko*' -o -name 'nvidia-drm.ko*' \) 2>/dev/null)" ] || bad "NVIDIA modules are inside the kernel module tree"

  part "nobody else may touch the GPU"
  quiet_checks
  n=$(ls -d /dev/nvidia[0-9]* /dev/nvidiactl /dev/nvidia-uvm* 2>/dev/null | tr '\n' ' '); [ -z "$n" ] || bad "old NVIDIA device files exist: $n Remove them by hand first"
  if [ -e /etc/udev/rules.d/71-nvidia.rules ] && [ "$(readlink -f /etc/udev/rules.d/71-nvidia.rules)" != /dev/null ]; then
    bad "/etc/udev/rules.d/71-nvidia.rules is a real file. It would win over the mask in /run. Look at it first"; fi
  a=$(grep -HE 'nvidia-(smi|persistenced|modprobe)|insmod' /usr/lib/udev/rules.d/*.rules /usr/local/lib/udev/rules.d/*.rules /run/udev/rules.d/*.rules /etc/udev/rules.d/*.rules 2>/dev/null | grep -vE '/71-nvidia\.rules:|:[[:space:]]*#')
  [ -z "$a" ] || bad "another udev rule starts an NVIDIA tool: $a"
  a=$(grep -lsiE '10de|nvidia' /usr/lib/udev/rules.d/*.rules /etc/udev/rules.d/*.rules /run/udev/rules.d/*.rules 2>/dev/null | tr '\n' ' '); [ -z "$a" ] || note "udev rules that mention NVIDIA: $a"

  part "room"
  v=$(( $(sed -nE 's/^MemAvailable: +([0-9]+) kB/\1/p' /proc/meminfo) / 1024 )); say "available memory: $v MB"
  [ "$v" -ge $MIN_FREE_MB ] || bad "less than $MIN_FREE_MB MB of memory available"
  v=$(( $(df -Pk "$LOGDIR" | awk 'NR==2{print $4}') / 1024 )); [ "$v" -ge 500 ] || bad "only $v MB free for logs"
  [ -z "$FAIL" ] || stop "preconditions failed (see the FAIL lines)"
  flush; [ "$LOG_OK" = yes ] || stop "the log cannot be written or flushed"
}
stage_check() {
  preconditions
  st_set check pass; say "===== CHECK PASSED. Nothing was changed. ====="
}

# ------------------------------------------------------------------ stage probe
stage_probe() {
  local d v p rc a i
  need check; once probe
  preconditions                                          # again: time has passed since "check"
  bar_sig > "$BARS" || stop "cannot save the BAR layout"
  follow
  LEVEL=1

  mark 1 "mask Ubuntu's 71-nvidia.rules in /run (software only)"
  if [ "$(readlink -f /etc/udev/rules.d/71-nvidia.rules 2>/dev/null)" = /dev/null ]; then say "already masked in /etc"
  else mkdir -p -m 0755 /run/udev/rules.d && ln -sfn /dev/null /run/udev/rules.d/71-nvidia.rules || stop "cannot mask the udev rule"; fi
  udevadm control --reload || stop "udevadm control --reload failed"

  mark 2 "power/control=on for the bridges, the Thunderbolt controller, the GPU and its audio function"
  for d in $CHAIN $NHI $GPU $AUD; do
    echo on > "$(S $d)/power/control" 2>/dev/null; v=$(cat "$(S $d)/power/control" 2>/dev/null)
    [ "$v" = on ] || bad "power/control of $(short $d) is '$v'"
  done
  sleep 1
  for d in $CHAIN $NHI $GPU $AUD; do v=$(cat "$(S $d)/power_state" 2>/dev/null); [ "$v" = D0 ] || bad "$(short $d) is in power state $v"; done
  [ -z "$FAIL" ] || stop "a device on the path is not kept awake"

  # The pin (target speed + autonomous speed changes off, both ends) and its one retrain were done by T1,
  # BEFORE the BARs were placed, because a retrain can wipe BARs (agents/prior-art.md section 3). Here it is
  # only checked. No register is written and nothing is retrained.
  mark 3 "check the link pin ($PIN_NAME, both ends). No write"
  pinned || stop "the link pin is not in place (port $(cfg $PORT CAP_EXP+30.w), GPU $(cfg $GPU CAP_EXP+30.w))"
  link_steady gen3; [ "$(bar_sig)" = "$(cat "$BARS")" ] || bad "BARs changed since the checks"
  [ -z "$FAIL" ] || stop "the link or the BARs are not as expected"

  mark 4 "driver_override=nvidia on the GPU only, load the crypto helpers (software only)"
  echo nvidia > "$(S $GPU)/driver_override" || stop "cannot write driver_override"
  [ "$(ovr $GPU)" = nvidia ] && [ "$(ovr $AUD)" = none ] || stop "driver_override is '$(ovr $GPU)' on the GPU and '$(ovr $AUD)' on audio, expected nvidia and none"
  # nvidia.ko has no hard dependency. These two are the parts of its soft list that are modules here. Optional.
  for a in ecdsa_generic aesni_intel; do modprobe "$a" 2>/dev/null || note "helper $a did not load. Not needed for insmod"; done
  [ -z "$(nv_loaded)" ] && [ -z "$(drv $GPU || true)" ] || stop "something loaded or bound early: $(nv_loaded) $(drv $GPU || true)"
  quiet_checks; [ -z "$FAIL" ] || stop "something else could open the GPU"

  for d in $CHAIN; do say "bridge $(short $d) COMMAND=$(cfg $d COMMAND) (before insmod)"; done
  st_set probe started
  say "command: insmod $MODDIR/nvidia.ko ${NV_ARGS[*]}"
  mark 5 "insmod nvidia.ko: config writes, bus master on, six BAR0 reads. No GSP boot expected"
  LEVEL=2
  insmod "$MODDIR/nvidia.ko" "${NV_ARGS[@]}" > "$OUT" 2>&1 8>&- & p=$!
  waitfor $p 60 insmod; rc=$?
  [ $rc -ne 124 ] || { klog_tail 25; stop "insmod is still blocked after 60 s (pid $p). Leave it alone"; }
  sayfile "$OUT"; say "insmod returned $rc"; kmsg "insmod nvidia.ko returned $rc"; flush
  [ $rc -eq 0 ] || { klog_tail 25; stop "insmod failed"; }
  udevadm settle --timeout=10 || note "udev queue not empty after 10 s"

  part "checks after insmod"
  for d in $CHAIN; do say "bridge $(short $d) COMMAND=$(cfg $d COMMAND) (after insmod)"; done
  a=$(cd /sys/bus/pci/drivers/nvidia && ls -d 0000:* 2>/dev/null | tr '\n' ' ' | sed 's/ $//'); [ "$a" = "$GPU" ] && say "nvidia is bound to $a only" || bad "nvidia is bound to '$a', expected $GPU only"
  [ -z "$(drv $AUD || true)" ] || bad "audio function got the driver $(drv $AUD)"
  [ "$(nv_loaded)" = nvidia ] || bad "loaded NVIDIA modules: $(nv_loaded), expected nvidia only"
  bars_same; link_line; link_steady gen3; pin_note
  v=$(cfg $GPU COMMAND) && [ $(( 16#$v & 6 )) -eq 6 ] || bad "GPU COMMAND is $v, memory or bus master is off"
  for i in $NV_INTS; do v=$(cat "/sys/module/nvidia/parameters/${i%%=*}" 2>/dev/null); [ "$v" = "${i##*=}" ] || bad "parameter ${i%%=*} is '$v', expected ${i##*=}"; done
  v=$(cat "$(S $GPU)/irq"); say "GPU irq=$v dma_mask_bits=$(cat "$(S $GPU)/dma_mask_bits")"
  [ "$v" -gt 0 ] 2>/dev/null || bad "the GPU has no wired interrupt. With MSI off the open would fail"
  [ "$(cat "$(S $GPU)/power/control")" = on ] || bad "power/control of the GPU went back to auto. The udev mask did not work"
  # nothing may have opened the device. Reading these proc files does not touch the GPU (nv-procfs.c:106-191)
  v=$(cat /sys/module/nvidia/refcnt); [ "$v" = 0 ] || bad "nvidia.ko is in use ($v). Holders: $(users)"
  klog | grep -q 'nvidia_open' && bad "something opened an NVIDIA device file already, so GSP may have booted"
  klog | grep -q 'Init-on-probe: disabled' && say "kernel log confirms: init on probe is disabled" || note "the line 'Init-on-probe: disabled' is not in the kernel log"
  klog_bad
  say "/proc/driver/nvidia/version:"; sayfile /proc/driver/nvidia/version
  say "/proc/driver/nvidia/gpus/$GPU/information:"
  [ -r /proc/driver/nvidia/gpus/$GPU/information ] && sayfile /proc/driver/nvidia/gpus/$GPU/information || bad "no information file for $GPU"
  grep -qF " $NV " /proc/driver/nvidia/version || bad "loaded driver is not $NV"
  klog_tail 12
  [ -z "$FAIL" ] || stop "the driver loaded but the state is not as expected. Do not open the device"
  st_set probe pass; say "===== PROBE PASSED: nvidia.ko $NV is bound to $GPU. The device has not been opened. ====="
}

# ------------------------------------------------------------------ stage open
node() { # name major minor. Root only on purpose, so that nothing else can open the GPU during the tests
  local w; w=$(printf '%x:%x' "$2" "$3")
  [ -e "/dev/$1" ] || mknod -m 600 "/dev/$1" c "$2" "$3" || stop "mknod /dev/$1 failed"
  [ -c "/dev/$1" ] && [ "$(stat -c '%t:%T' "/dev/$1")" = "$w" ] || stop "/dev/$1 is not character device $w"
}
major() { awk -v n="$1" '/^Block/{exit} $2==n{print $1; exit}' /proc/devices; }
holder_ok() { local p; p=$(cat "$HOLD_PID" 2>/dev/null) && [ -n "$p" ] && [ "$(readlink "/proc/$p/fd/9" 2>/dev/null)" = /dev/nvidia0 ]; }
stage_open() {
  local v p rc t
  need probe; once open
  LEVEL=2; follow
  part "checks before the first open"
  [ "$(drv $GPU || true)" = nvidia ] || bad "nvidia is not bound to the GPU"
  [ "$(nv_loaded)" = nvidia ] || bad "loaded NVIDIA modules: $(nv_loaded), expected nvidia only"
  v=$(cat /sys/module/nvidia/refcnt); [ "$v" = 0 ] || bad "nvidia.ko is in use ($v). Holders: $(users)"
  ring_bad; quiet_checks; bars_same; link_line; link_steady gen3   # ring_bad: [R5]
  pinned || bad "the link pin on $(short $PORT) is gone (Link Control 2 = $(cfg $PORT CAP_EXP+30.w))"
  v=$(sed -nE 's/^Device Minor:[[:space:]]*([0-9]+).*/\1/p' /proc/driver/nvidia/gpus/$GPU/information); [ "$v" = 0 ] || bad "device minor is '$v', expected 0"
  [ -z "$FAIL" ] || stop "not opening the device"
  node nvidiactl 195 255; node nvidia0 195 0
  klog_tail 5

  # A plain open does the same GSP boot as nvidia-smi, without NVIDIA's libraries in the picture. It is held
  # open because the last close shuts the GPU down and the next open would boot GSP again.
  st_set open started; rm -f "$HOLD_OUT" "$HOLD_PID"
  mark 6 "FIRST OPEN of /dev/nvidia0. GSP boots here. This is the step that can hang the Mac"
  LEVEL=3
  setsid bash -c 'echo $$ > "$1"; exec 9< /dev/nvidia0 || exit 1; echo opened; exec sleep infinity' _ "$HOLD_PID" < /dev/null > "$HOLD_OUT" 2>&1 8>&- & p=$!
  t=0; rc=124
  while [ $t -lt 900 ]; do                               # 180 s
    grep -qx opened "$HOLD_OUT" 2>/dev/null && { rc=0; break; }
    kill -0 $p 2>/dev/null || { wait $p; rc=$?; [ $rc -ne 0 ] || rc=1; break; }
    sleep 0.2; t=$((t+1)); [ $(( t % 25 )) -ne 0 ] || { say "... open still running after $(( t / 5 )) s"; flush; }
  done
  kmsg "first open result $rc"; say "first open: result $rc after about $(( t / 5 )) s (0 = open, 124 = still blocked)"; flush
  [ $rc -eq 0 ] || { [ ! -s "$HOLD_OUT" ] || sayfile "$HOLD_OUT"; klog_tail 40; [ $rc -ne 124 ] || stop "the open is still blocked after 180 s (pid $p). Leave it alone"; stop "the open failed. The Mac survived, so read the kernel lines above"; }
  holder_ok || bad "the holder process does not hold /dev/nvidia0"
  bars_same; link_line; link_steady any; pin_note; klog_bad
  say "$(grep -E '^GPU Firmware' /proc/driver/nvidia/gpus/$GPU/information)"
  grep nvidia /proc/interrupts > "$OUT.k" && { say "interrupt line:"; sayfile "$OUT.k"; } || note "no nvidia line in /proc/interrupts"
  klog_tail 15
  [ -z "$FAIL" ] || stop "the open returned but the state is not healthy"

  mark 7 "nvidia-smi, one query, 60 s limit"
  nvidia-smi --query-gpu=name,driver_version,vbios_version,memory.total,memory.used,temperature.gpu,power.draw,pstate,pcie.link.gen.current,pcie.link.width.current --format=csv -i $GPU > "$OUT" 2>&1 < /dev/null 8>&- & p=$!
  waitfor $p 60 nvidia-smi; rc=$?
  kmsg "nvidia-smi result $rc"; say "nvidia-smi result: $rc (124 = still running, left alone)"; sayfile "$OUT"; flush
  [ $rc -eq 0 ] || bad "nvidia-smi did not finish well"
  grep -q "RTX 5070 Ti, $NV," "$OUT" || bad "nvidia-smi does not show the RTX 5070 Ti with driver $NV"
  holder_ok || bad "the holder process is gone"
  bars_same; link_line; link_steady any; pin_note; klog_bad; klog_tail 5
  [ -z "$FAIL" ] || stop "the GPU answered, but not cleanly"
  st_set open pass; say "===== OPEN PASSED: GSP is running, nvidia-smi works. Holder pid $(cat "$HOLD_PID") keeps the GPU up. Do not kill it. ====="
}

# ------------------------------------------------------------------ stage uvm
# The compute check talks to libcuda.so.1 through Python's ctypes. Chosen because python3 and libcuda are
# already on the machine and nothing must be installed. It is a real CUDA job: context, copy to video memory,
# a compiled kernel on 1048576 numbers, copy back, every result compared.
read -r -d '' PY <<'EOF'
import ctypes, os, sys, time
log = os.open(sys.argv[1], os.O_WRONLY | os.O_APPEND)
def say(s):
    b = ("[%s] %s\n" % (time.strftime("%H:%M:%S"), s)).encode()
    os.write(log, b); os.fsync(log)
    try: os.write(1, b)
    except OSError: pass
def mark(n, s):
    s = "MARK 9.%d about to: %s" % (n, s); say(s)
    try:
        with open("/dev/kmsg", "w") as k: k.write("<4>deepthought T2 " + s + "\n")
    except OSError: pass
    time.sleep(0.5)
cu = ctypes.CDLL("libcuda.so.1"); V = ctypes.c_void_p; I = ctypes.c_int; Z = ctypes.c_size_t; U = ctypes.c_uint
def ck(name, *a):
    r = getattr(cu, name)(*a)
    if r != 0: say("COMPUTE FAIL: %s returned %d" % (name, r)); os._exit(1)
PTX = b""".version 7.0
.target sm_75
.address_size 64
.visible .entry sq(.param .u64 p, .param .u32 n) {
 .reg .u64 %a<4>; .reg .u32 %r<5>; .reg .pred %c;
 ld.param.u64 %a1, [p]; ld.param.u32 %r1, [n];
 mov.u32 %r2, %ctaid.x; mov.u32 %r3, %ntid.x; mov.u32 %r4, %tid.x;
 mad.lo.u32 %r2, %r2, %r3, %r4;
 setp.ge.u32 %c, %r2, %r1; @%c bra done;
 cvta.to.global.u64 %a1, %a1; mul.wide.u32 %a2, %r2, 4; add.u64 %a3, %a1, %a2;
 ld.global.u32 %r3, [%a3]; mad.lo.u32 %r3, %r3, %r3, 7; st.global.u32 [%a3], %r3;
done: ret;
}
""" + bytes(1)
N = 1 << 20
mark(1, "cuInit"); ck("cuInit", U(0))
v = I(); ck("cuDriverGetVersion", ctypes.byref(v)); c = I(); ck("cuDeviceGetCount", ctypes.byref(c))
if c.value != 1: say("COMPUTE FAIL: %d CUDA devices, expected 1" % c.value); os._exit(1)
d = I(); ck("cuDeviceGet", ctypes.byref(d), I(0)); nm = ctypes.create_string_buffer(100); ck("cuDeviceGetName", nm, I(100), d)
say("CUDA driver %d, device %s" % (v.value, nm.value.decode()))
ctx = V(); mark(2, "create the CUDA context (known freeze point in issue 979)")
ck("cuDevicePrimaryCtxRetain", ctypes.byref(ctx), d); ck("cuCtxSetCurrent", ctx)
p = V(); mark(3, "allocate 4 MiB in video memory and copy it there")
A = (ctypes.c_uint32 * N)(*range(N)); B = (ctypes.c_uint32 * N)()
ck("cuMemAlloc_v2", ctypes.byref(p), Z(4 * N)); ck("cuMemcpyHtoD_v2", p, A, Z(4 * N))
m = V(); f = V(); mark(4, "compile and load the small kernel")
ck("cuModuleLoadData", ctypes.byref(m), PTX); ck("cuModuleGetFunction", ctypes.byref(f), m, b"sq")
mark(5, "run the kernel and copy the result back")
n = U(N); args = (V * 2)(ctypes.cast(ctypes.byref(p), V), ctypes.cast(ctypes.byref(n), V))
ck("cuLaunchKernel", f, U(N // 256), U(1), U(1), U(256), U(1), U(1), U(0), V(), args, V())
ck("cuCtxSynchronize"); ck("cuMemcpyDtoH_v2", B, p, Z(4 * N))
bad = sum(1 for i in range(N) if B[i] != (i * i + 7) & 0xffffffff)
if bad: say("COMPUTE FAIL: %d of %d results are wrong" % (bad, N)); os._exit(1)
say("COMPUTE OK: %d results, all correct" % N)
mark(6, "free memory and release the context")
ck("cuModuleUnload", m); ck("cuMemFree_v2", p); ck("cuDevicePrimaryCtxRelease_v2", d)
mark(7, "exit the CUDA process (another known freeze point)")
EOF
stage_uvm() {
  local p rc v i l
  need open; once uvm
  LEVEL=3; follow
  part "checks before nvidia-uvm"
  holder_ok || stop "the holder process is gone, so the GPU was shut down. Cold boot and start again"
  [ "$(nv_loaded)" = nvidia ] || bad "loaded NVIDIA modules: $(nv_loaded), expected nvidia only"
  [ -z "$(pgrep -x nvidia-smi)" ] || bad "nvidia-smi is still running"
  for l in libcuda.so.1 libnvidia-ptxjitcompiler.so.1; do
    v=$(readlink -f "$LIBDIR/$l" 2>/dev/null); [ "${v##*/}" = "${l%.1}.$NV" ] && [ -e "$v" ] || bad "$LIBDIR/$l is missing or not $NV. For the controller: sudo apt install --no-install-recommends libnvidia-compute-620=$NV-0ubuntu0.26.04.1"
  done
  python3 -I -c 'import ctypes' 2>/dev/null || bad "python3 with ctypes is missing. For the controller: sudo apt install --no-install-recommends python3"
  ring_bad; bars_same; link_line; link_steady any; pin_note          # ring_bad: [R5]
  [ -z "$FAIL" ] || stop "not loading nvidia-uvm"

  st_set uvm started
  mark 8 "insmod nvidia-uvm.ko"
  insmod "$MODDIR/nvidia-uvm.ko" > "$OUT" 2>&1 8>&- & p=$!
  waitfor $p 60 insmod; rc=$?
  [ $rc -ne 124 ] || { klog_tail 25; stop "insmod nvidia-uvm.ko is still blocked after 60 s (pid $p). Leave it alone"; }
  sayfile "$OUT"; say "insmod returned $rc"; flush; [ $rc -eq 0 ] || { klog_tail 25; stop "insmod nvidia-uvm.ko failed"; }
  udevadm settle --timeout=10 || note "udev queue not empty after 10 s"
  v=$(major nvidia-uvm); [ -n "$v" ] || stop "no nvidia-uvm major number in /proc/devices"
  node nvidia-uvm "$v" 0; node nvidia-uvm-tools "$v" 1
  bars_same; link_steady any; klog_bad; [ -z "$FAIL" ] || stop "not healthy after nvidia-uvm.ko"

  mark 9 "CUDA job through python3 and libcuda, 180 s limit"
  CUDA_CACHE_DISABLE=1 python3 -I -c "$PY" "$LOG" < /dev/null 2> "$OUT" 8>&- & p=$!
  waitfor $p 180 "the CUDA job"; rc=$?
  kmsg "CUDA job result $rc"; say "CUDA job result: $rc (124 = still running, left alone)"; sayfile "$OUT"; flush
  [ $rc -eq 0 ] && grep -q 'COMPUTE OK' "$LOG" || bad "the CUDA job did not finish well"
  link_line; klog_bad; klog_tail 10
  [ -z "$FAIL" ] || stop "compute check failed"

  mark 10 "60 s idle, reading the link registers every 10 s"
  for i in 1 2 3 4 5 6; do sleep 10; link_line; link_steady any; klog_bad; [ -z "$FAIL" ] || stop "the GPU or the link got lost while idle"; flush; done
  holder_ok || bad "the holder process is gone"
  bars_same; pin_note; [ -z "$FAIL" ] || stop "not healthy after the idle minute"
  st_set uvm pass; say "===== UVM PASSED: a real CUDA job ran and every result was right. Holder pid $(cat "$HOLD_PID") still keeps the GPU up. ====="
}

# ------------------------------------------------------------------ main
say "===== T2 ($MODE), $(date), kernel $KREL, boot $BOOT ====="
say "cmdline: $(cat /proc/cmdline)"
say "log $LOG, kernel log copy $KLOG"
sync                                                     # once for everything, so the new log file itself is on disk
[ "$MODE" = check ] || trap '' HUP INT PIPE              # a dropped SSH session must not stop a stage half way
case "$MODE" in
  check) stage_check ;; probe) stage_probe ;; open) stage_open ;; uvm) stage_uvm ;;
  all) for s in check probe open uvm; do say ""; say "########## stage $s"; stage_$s; done ;;
esac
flush
[ "$LOG_OK" = yes ] || say "WARNING: the log on disk is incomplete, keep the terminal output"
exit 0
