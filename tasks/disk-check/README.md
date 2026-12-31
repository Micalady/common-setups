# disk-check: testing a disk before trusting it with long-term storage

**The procedure, step by step, is [`NEW-DRIVE-SOP.md`](NEW-DRIVE-SOP.md)** (her SOP, 2026-12-30). This file is the tools.

`disk-checker.sh` is the original by-hand check; its last note was *"make it a service. Much like the copy job."* This
folder now does that: the long tests run as systemd services, so a run of a day or more is checked on with
`systemctl status`, `journalctl` and `disk-burnin.sh status` instead of a terminal left open.

| File | What it does |
| --- | --- |
| `disk-burnin.sh` | `smart-long <disk>`, `smart-short <disk>` (the final check, about 2 minutes, in the terminal), `badblocks <partition label>`, `badblocks-disk <disk>`, `status`. Each run's record is in `/var/lib/disk-burnin/<instance>/`: `state`, SMART snapshots before and after, the bad-block list and the progress log. |
| `disk-smart-long@.service` | The drive's SMART extended self-test, followed to the end. Reads only, and the machine stays usable. The instance is the disk's `/dev/disk/by-id` name, passed through `systemd-escape`. |
| `partition-split.sh` | Splits the free space after a disk's one partition into two equal empty partitions, `business_storage` and `home_storage`. A plan only, unless `--apply`; it saves the partition table first. |
| `disk-badblocks-disk@.service` | The same write pass over a whole BLANK disk, for a new disk before it is partitioned. The instance is the disk's `/dev/disk/by-id` name, through `systemd-escape`. |
| `disk-badblocks@.service` | One destructive write-and-read pass (`badblocks -w -t random`) over an EMPTY new partition. The instance is its partition label. |

**What the write test refuses:** any label but `business_storage` and `home_storage`, a mounted partition, one holding
any filesystem, RAID or LUKS signature, and a disk whose SMART self-test is still running. It erases what it tests, so
it never runs on a partition that holds data.

**What the whole-disk write test refuses:** a partition, a disk with any partition, partition table or other signature (`blkid`, `wipefs`), anything mounted or holding the disk open, and a disk whose SMART self-test is still running. Only a disk as blank as it came. Its record is `/var/lib/disk-burnin/<disk>.write/`, beside the SMART test's.

**Block size:** badblocks counts blocks in 32 bits, so 4096-byte blocks stop at 16 TiB, under a 20 TB disk's 18.2 TiB. The script doubles the block size until the count fits: 8192 for 16 to 32 TiB.

**Interruptions:** a write test runs in segments of 512 GiB (`DISK_BURNIN_SEGMENT_GIB`), each written and read back on its own, and records each one that gets through. A stop, a reboot or Ctrl-C records `interrupted` with the time, the segment and the last progress line. A power cut can't record anything, so `status` reports a `running` that nobody holds as interrupted. Either way, **starting the same service again resumes** at the segment that was cut off: at most one segment (about 1½ hours on a 20 TB disk) is repeated, and every block is still written and read back. A finished test, or a record made with another block size or segment size, is refused. To run a write test over from the start, remove its record (`/var/lib/disk-burnin/<label>` or `<disk>.write`). A SMART test that is interrupted starts the drive's test again, since a power cycle aborts it.

**NVMe drives:** `smart-long` takes an `nvme-...` by-id name too, for a drive whose `smartctl -c` lists `Self_Test` (it refuses one that doesn't). Its progress and result come from the NVMe self-test log, and the health readings it compares before and after are the critical warning bits, media and data integrity errors, and spare blocks used (100 minus Available Spare). Error Information Log Entries is left out, because it also counts rejected commands and rises on healthy drives. An NVMe extended test reads the whole drive, and takes minutes to a few hours.

**A pass** is a completed test with no bad block and no rise in the SMART attributes that predict failure: reallocated
(5), reported uncorrectable (187), command timeout (188), pending (197), offline uncorrectable (198), and interface CRC
errors (199). A rise in 199 usually means the cable, not the disk.

## Install (once, on the machine with the disk)

The units run the scripts from `/home/cragady/common-setups`, like `copy-job`'s.

```sh
cd ~/common-setups && git pull
sudo ln -sf ~/common-setups/tasks/disk-check/disk-smart-long@.service /etc/systemd/system/
sudo ln -sf ~/common-setups/tasks/disk-check/disk-badblocks@.service /etc/systemd/system/
sudo ln -sf ~/common-setups/tasks/disk-check/disk-badblocks-disk@.service /etc/systemd/system/
sudo systemctl daemon-reload
```

## The 20 TB disk on limser, in order

`ls /dev/disk/by-id | grep ST20000` gives the disk's name (the one without `-part1`). It holds `retro_archive` (8 TB,
the game backup area, with data) and about 12 TB unallocated, which becomes business storage and home storage, 6 TB
each.

1. **SMART extended self-test of the whole disk** (about 27 hours; `retro_archive` is only read):
   ```sh
   d=ata-ST20000NT001-3MB101_<serial>
   u="disk-smart-long@$(systemd-escape "$d").service"
   sudo systemctl start "$u"
   systemctl status "$u"; journalctl -fu "$u"; sudo ~/common-setups/tasks/disk-check/disk-burnin.sh status
   ```
2. **The two new partitions** once it passes: `sudo ./partition-split.sh "$d"` prints the plan, and `--apply` makes them.
3. **Write test of each new partition, one at a time** (roughly half a day to a day each at the drive's speed):
   ```sh
   sudo systemctl start disk-badblocks@business_storage.service   # then, once it passes:
   sudo systemctl start disk-badblocks@home_storage.service
   ```
4. **Filesystems**, only after both pass: business storage is encrypted (LUKS) with btrfs inside; it holds company
   data, so its setup lives in SOPIA. Home storage is yours to choose.

Stopping a run: `sudo systemctl stop <unit>`. A stopped write test leaves its partition partly overwritten, which
doesn't matter, since it held nothing. Run it again from the start.

## A new, blank disk (the second 20 TB, on the workstation)

1. **SMART extended self-test**, as above (about 27 hours on 20 TB).
2. **Write test of the whole disk** once it passes (about 2 days for one write-and-read pass of 20 TB):
   ```sh
   d=ata-<model>_<serial>     # ls /dev/disk/by-id, the name without -partN
   sudo systemctl start "disk-badblocks-disk@$(systemd-escape "$d").service"
   sudo ~/common-setups/tasks/disk-check/disk-burnin.sh status
   ```
3. **Partitions and filesystems** only after both pass.
