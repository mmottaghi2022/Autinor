# The node as a USB drive (FAT12 in the NAND)

Status: **implemented, building and merged as `firmware\out\lcdnode-full-v2.3.bin`** (`disk.c`, `msc.c`,
`usb.c`, `main.c`); see `docs\lcd-node-v2.3-milestone.md` for the current flash/mount state. Earlier
attempts failed before the ROM loader ran (`msc-flash.txt`: `FT_Open(0) rc=3 busy - the vendor programmer
or another tool holds the port`, and COM5 `Access to the port 'COM5' is denied`), i.e. nothing was wrong
with the image.

## What the vendor does

`5inch display ips/Display5inch-Firmware 1398-11-08` is a USB Mass Storage device:

| layer | vendor file | what it does |
|---|---|---|
| USB device | `USB/hw_config.c:67-85` | D+ = PA12, D− = PA11; D+/D− held low 200 ms then released (a clean detach/attach); the **1.5 kΩ pull-up on D+ is hard-wired** (`USB_Cable_Config` is empty), so the host sees a device whenever the MCU is powered |
| MSC class | `USB/usb_bot.c`, `usb_scsi.c`, `scsi_data.c`, `memory.c`, `usb_desc.c`, `usb_prop.c` | Bulk-Only Transport + SCSI; `usbstor.sys` binds with no .inf |
| disk | `diskio.c` → `nand.c:33-90` | `NAND_disk_read/write/ioctl`; **LBA N = NAND page N**, sector size 2048 (`NAND_PAGE_SIZE`), count = `64 × valid blocks` |
| files | `main.c` | scans the FAT once at boot into `image_table[]`/`image_offset`, paints with `ShowBitmap(offset)` → `NAND_Direct_LCD` |

Their writes survive re-use because `NAND_WriteToNewBlock()` (nand.c:319) relocates a whole logical block
with the chip's **copy-back** command (`0x00/0x35/0x85/0x10`), so no RAM is needed to preserve the other
pages. `NAND_Write(..., sequence)` is "these pages are new, copy back the rest".

## What we built

The Mini-USB keeps the CDC console (the pack protocol and every tool depend on it) and **adds a second
function** on EP4 IN / EP5 OUT:

```
PMA: EP0RX 0x10  EP0TX 0x30  EP1TX 0x50  EP2RX 0x70  EP3TX 0x90  EP4TX 0x94  EP5RX 0xB4
```

* `usb.c` — 3 interfaces (CDC comm, CDC data, MSC 0x08/0x06/0x50), device class 0x00 (per interface),
  MSC class requests `GET_MAX_LUN` (0xA1/0xFE) and `BULK_ONLY_RESET` (0x21/0xFF), ISR hands 64-byte
  packets to `msc.c` and re-arms EP5 only when the state machine has room (*back-pressure*: a 512-byte
  NAND program never runs in an interrupt).
* `msc.c` — BOT (CBW/CSW) + SCSI: TEST UNIT READY, REQUEST SENSE, INQUIRY, MODE SENSE(6), READ FORMAT
  CAPACITIES, READ CAPACITY(10), READ(10), WRITE(10), VERIFY, SYNCHRONIZE CACHE (flushes and prints
  `dir:` on the console — the proof that Windows' files landed), MODE SELECT. One 512-byte buffer.
* `disk.c` — a **4 MB FAT12 volume** with 512-byte sectors and 32 KB clusters (512 is what Windows mounts
  without argument; the vendor's 2048 costs nothing in exchange and their tool writes the FAT itself).
  FAT12 and not FAT16 because Windows decides the flavour from the **cluster count** (below 4085 clusters
  it reads a 12-bit FAT, whatever the BPB's type string says): 128 clusters of 32 KB is 4 MB, the FAT is
  195 bytes, and the whole volume description still fits in RAM. Two further traps, both now handled: the
  BPB's *reserved sector count* is 1 (the boot sector alone — the two FATs and the root directory follow
  it), and the FAT's first three bytes are `F8 FF FF` (media byte, 0xFF8 and 0xFFF).

```
sector 0   boot (BPB, label "AUTINOR LCD")
sector 1   FAT #1          sector 2  FAT #2 (mirror)      sector 3  root dir (16 entries)
sectors 4.. clusters 2..   (32 KB clusters, 64 sectors each)
```

  The three metadata sectors live **in RAM** (1.5 KB) and are written to one of **two alternating NAND
  blocks** (header with magic+sequence, then boot/FAT/dir) so a power cut leaves the previous copy.
  The cluster area is mapped in **128 KB superblocks** (256 sectors = 64 pages) → one physical NAND block,
  through a 32-entry map persisted in the header page. Writing a sector whose page is **already
  programmed** means the host is re-using the area, so the superblock is **relocated**: erase a fresh
  block, copy the other 63 pages 512 bytes at a time, program the host's page last, persist the map
  (~100 ms, and it feeds the watchdog). That is our equivalent of the vendor's copy-back, using RAM we
  already have.

  The arena is NAND **blocks 512…577** (data 512–543, spares 544–575, metadata 576/577): far above the
  object store, which grows from block 0 and is a few MB.

## Why 4 MB and not more

`boot + FAT + root dir` are held in RAM, so the FAT costs 2 bytes per cluster. 128 clusters = 260 B of
FAT, i.e. 1.5 KB of RAM in total; the node has 20 KB and the rest of the firmware leaves ~2 KB for the
stack (build: FLASH 30 420 B / 54%, RAM 18 384 B / 89.8%). Doubling the volume costs ~0.25 KB more.

## Verifying on hardware

```
powershell -File tools\out\msc-test.ps1          # merge + flash + boot + capture console + disk list
```

Look for, in this order:

1. `boot: ...` then `disk: 4 MB FAT16, 128 clusters x 32 KB, meta seq N, spares 0` and
   `sb0 -> blk 512` — the volume mounted (on a fresh chip the line before it says
   `disk: no volume, formatting`).
2. Windows: a removable drive labelled **AUTINOR LCD**, 4 MB FAT12, ready to accept a file.
3. Copy a BMP onto it. On eject/flush the console prints
   `dir: YOURPIC.BMP <size> B  ` — the node read the directory back out of the NAND.
4. Unplug/replug: the drive comes back with the file still listed (the metadata sequence byte in the
   second metadata block proves the commit survived).

Known limits, stated up front:

* 4 MB volume, 16 root entries, 8.3 names (no LFN in the root).
* Writes are one sector at a time; a re-used superblock costs a ~100 ms relocation.
* Three interfaces without an IAD: on Windows 10 `usbser` takes interfaces 0/1 and `usbstor` interface 2.
  If USBSTOR refuses to bind, the fallback is an IAD descriptor or an MSC-only configuration.
* The renderer now **does** read these files: `LAYOUT_Background()` first asks
  `DISK_PaintBackground(design)`, which looks for `BG0.BIN` … `BG3.BIN` in the root directory and paints it
  as the design's background — raw 24-bit, B/G/R byte order (the same order the pack's `RLE_RAW24` uses),
  read through the FAT chain one 512-byte sector at a time and pushed with `LCD_Pixel()` inside a
  full-screen window. Cluster boundaries are not multiples of 3, so the two carried bytes are preserved
  across them (the old bug that shifted every pixel after a 2 KB boundary). If the file is absent the
  stored `BGD1` object is used exactly as before, so an existing pack keeps working.
* To use it: copy a file named `BG0.BIN` (design 0), `BG1.BIN`, … onto the drive, eject, then let the
  design repaint (or power-cycle). The console says `bg: file BG0.BIN <n> B` while it paints.
* Next hardening, in order of value: re-read the directory when the host flushes (so a new file is picked
  up without a power cycle), write back `dir`/`fat` only when they change, and add LFN or a second root
  sector if more than 16 files are needed.

