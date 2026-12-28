# RTX 5070 Ti eGPU on a T2 MacBook Pro under Linux

The steps, scripts and measurements from getting an RTX 5070 Ti to work as an eGPU on a 2019 16 inch MacBook Pro (MacBookPro16,1, Apple T2) under Ubuntu, on NVIDIA's open kernel modules with GSP firmware.

This is a record of what worked on one machine with one adapter. It is not an installer.

## Warning

- Do not run these scripts as they are on another computer. They address this MacBook's PCI layout by fixed bus numbers and check for this exact card (10de:2c05) and this exact model. On another layout the guards stop the script, and the numbers then have to be changed by someone who has read the script.
- A wrong step on these Macs can freeze the machine with no panic and nothing in the log.
- Do not install an `nvidia-driver` package and restart with the dock attached. A driver that loads by itself at startup can freeze every startup.
- No warranty of any kind.

## Hardware and software

| Part | What |
|---|---|
| Computer | MacBookPro16,1: 2019 16 inch, i7-9750H, 16 GB RAM, Apple T2 |
| System | Ubuntu 26.04.1, t2linux kernel 7.4.0-1-t2 |
| Graphics card | Gigabyte RTX 5070 Ti 16 GB (GB203, 10de:2c05) |
| Dock | Minisforum DEG1 (OCuLink) with its own power supply |
| Link | GZOSMETA EG01T4USB Thunderbolt 3 to OCuLink adapter (Intel JHL7440) |
| Driver | NVIDIA 620.73.04 open kernel modules, unpatched |

## Background

Two problems are published for this MacBook model with NVIDIA cards over Thunderbolt, in Antonio Telesca's work (https://github.com/TelescaAntonio/t2-egpu-nvidia):

1. Card memory mapped above 4 GiB through the Thunderbolt link can freeze the machine.
2. The start of the NVIDIA firmware (GSP) can freeze a T2 Mac the same way. The published way around it uses the older closed driver, which does not support 50 series cards.

On this machine, with this Thunderbolt 3 adapter, neither one appeared. GSP booted on the first try on 12/26/2026, and with the adapter attached at startup the card runs with BAR1 and BAR3 above 4 GiB.

## What it takes with the adapter attached at startup

1. Kernel command line: `intel_iommu=on iommu=pt pm_async=off thunderbolt.clx=0 pcie_port_pm=off` (see `etc/grub-cmdline.txt`). The first three came with the T2 Ubuntu install. The last two were added. Thunderbolt lane sleep (CLx) was on before and can only be switched off at boot.
2. The NVIDIA modules are not in the kernel module tree, so nothing binds at startup. They are built and kept in `/opt/deepthought/nvidia-620.73.04/<kernel>/` and loaded from there by script. nouveau, nova and nvidia are blacklisted with `install ... /bin/false` lines (see `modprobe/`). One trap: `install nvidia /bin/false` is ignored while nvidia.ko sits in the tree, because the module declares a softdep.
3. `cold-prep.sh apply` unbinds snd_hda_intel from the card's audio function and pins the link above the card to 5 GT/s with Hardware Autonomous Speed Disable on both ends, with one retrain. It checks that no BAR moved.
4. `COLD=1 t2v4-driver-attach.sh all` loads the driver with GSP boot held back, makes the device files by hand, and then opens `/dev/nvidia0` once from a background process that stays alive. That first open is where GSP boots, in about a second. The last close shuts the firmware down again, so the holder has to stay.
5. `deepthought-attach` runs steps 3 and 4 and is started by a systemd timer 30 seconds after startup.

The insmod line (quiet form):

```
insmod nvidia.ko NVreg_GpuInitOnProbe=0 NVreg_EnableMSI=0 NVreg_EnableResizableBar=0 NVreg_DynamicPowerManagement=0 NVreg_EnableS0ixPowerManagement=0 NVreg_EnableNonblockingOpen=0 NVreg_ModifyDeviceFiles=0 NVreg_RegistryDwords=RmGspBootRetryAttempts=1
```

Also in place: `/etc/udev/rules.d/71-nvidia.rules` is a link to `/dev/null` (Ubuntu's rule would start helpers when the driver loads), and nvidia-powerd and nvidia-persistenced are masked.

Which of these settings and kernel flags are needed and which are only caution has not been tested.

## When the adapter is plugged in after startup

In that state the kernel has a 224 MB window below 4 GiB and cannot place the card's 256 MB BAR1. `t1v4-pin-and-bar-fix.sh apply narrow` handles it with the sequence from Antonio Telesca's method: shrink BAR1 to 64 MB with Resizable BAR, remove a Thunderbolt bridge, rescan with driver autoprobe off.

One change from the published method. His script removes the top bridge of the Mac's Thunderbolt controller (06:00.0 here). Going by the kernel source, since kernel 7.3 that unbinds the thunderbolt driver, which then resets the port and would drop the card. This script removes only the bridge one level down (07:01.0) and the tunnel stays up. The original way was not tried on this kernel. The script refuses its `full` mode while `thunderbolt.host_reset` is on.

After that the driver attach is the same, with `COLD=0`.

## Files

| Path | Goes to | What |
|---|---|---|
| `scripts/deepthought-attach` | `/opt/deepthought/bin/` | `boot`, `run`, `arm`, `disarm`, `status`. Picks the cold or the hot path by itself |
| `scripts/cold-prep.sh` | `/opt/deepthought/bin/` | Audio unbind and link pin, adapter attached at startup |
| `scripts/t1v4-pin-and-bar-fix.sh` | `/opt/deepthought/bin/` | Link pin and BAR shrink, adapter plugged in later |
| `scripts/t2v4-driver-attach.sh` | `/opt/deepthought/bin/` | Driver load, GSP boot, device files, a CUDA check. Stages `check`, `probe`, `open`, `uvm`, `all` |
| `systemd/` | `/etc/systemd/system/` | The timer and the oneshot unit that run the attach 30 seconds after startup |
| `etc/attach.conf` | `/etc/deepthought/attach.conf` | Link speed pin. 2 means 5 GT/s, 3 means 8 GT/s |
| `etc/grub-cmdline.txt` | `/etc/default/grub` | The kernel command line |
| `modprobe/` | `/etc/modprobe.d/` | Keeps nouveau and the NVIDIA modules from loading by themselves |

There is no install script. The files were put in place by hand.

Things to know before reading the scripts:

- `deepthought-attach` removes the flag file `/etc/deepthought/armed` before the first step that touches the card and writes it back only after everything passed. A startup that freezes cannot repeat itself. Arm it with `sudo deepthought-attach arm`.
- Before every step that can freeze the machine, the scripts write a marker line to disk and to the kernel log. With `sudo dmesg --follow` streaming to another computer, a silent freeze still shows which step did it.
- `cold-prep.sh`, `t1v4-pin-and-bar-fix.sh` and `t2v4-driver-attach.sh` each have a `check` mode that changes nothing.
- `deepthought-attach` ends by starting `deepthought-ollama.service`, the model server unit on this machine. That unit is not in this repo. Without it the attach still finishes and prints a warning.
- Tags like `[R3]` and paths like `agents/t1-review.md` in the comments point to review notes that are not in this repo.

## Measurements

Link speed, 15 minutes of back to back generation at each speed, link error bits read and cleared every 15 seconds:

| Pin | Generation | Failed requests | 15 s windows with corrected link errors | Other |
|---|---|---|---|---|
| 8 GT/s | 134.6 tokens a second | 0 of 83 | 60 of 60 (BadTLP, BadDLLP on the port above the card) | 1 replay timeout, 1 Data Link Protocol error |
| 5 GT/s | 127.7 tokens a second | 0 of 79 | 0 of 60 | none |

Model load time was the same at both speeds, about 8.3 s for the part that crosses the link. The pin stays at 5 GT/s. The errors are on the hop from the adapter to the card, so the OCuLink cable is the first suspect.

Other results:

- nvidia-smi sees the card with 16303 MiB, and a CUDA job on 1,048,576 numbers returned every result right.
- A 13 GB model with a 65,536 token context, all on the card, runs at 128 to 132 tokens a second. Peak 57 C and 155 W in a 10 minute run.
- Power on to the model server being ready takes about 3.5 minutes.
- Shutting GSP down and starting it again in the same boot works.
- An overnight benchmark on 12/27/2026 ran 8 hours 54 minutes with models loaded and unloaded the whole time. No Xid line in the kernel log, and the card never dropped off the bus.

## Not tested

- Whether it holds for weeks. One night of load is the longest run so far.
- MSI. Legacy interrupts are used.
- Running with the link unpinned.
- Another OCuLink cable at 8 GT/s.
- The original bridge removal (06:00.0) on this kernel.
- Any other Mac, card or adapter.

## Why it may work here

This is a guess. The published GSP freeze was seen with an RTX 3090 in a Thunderbolt 5 (JHL9480) enclosure. There is a known hard lock with 50 series cards when the link changes speed (NVIDIA open-gpu-kernel-modules issue 979). With a Thunderbolt 3 adapter, lane sleep off and the link pinned before the driver loads, nothing changes speed while GSP starts. It was not run unpinned to prove that.

## Credit and licence

The BAR shrink and rescan sequence is Antonio Telesca's method, and his write-up of the two problems is what made this attempt possible: https://github.com/TelescaAntonio/t2-egpu-nvidia

Licence: AGPL-3.0, the same as his work. See `LICENSE`.

A write-up with photos: https://www.reddit.com/r/eGPU/comments/1yvlos7/
