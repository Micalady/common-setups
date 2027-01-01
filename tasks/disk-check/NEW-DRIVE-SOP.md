# SOP: a drive, before it is trusted with data

Micaiah's procedure, settled 2026-12-30 after testing seven drives and one machine's memory across 2026-12-27 to
2026-12-30. Her words that day: *"This essentially completes my duty to test drives to find out their reliability
before going too crazy with things. I do want these processes noted as an SOP in regards to handling new drives."*
It serves home machines and Cascade's alike; SOPIA points here (`docs/guides/README.md`, *Hardware*).

The tools are this folder's: `disk-burnin.sh` and its services (`README.md` installs them). Each run keeps its record
in `/var/lib/disk-burnin/<disk or label>/`, readable without sudo, and `sudo ./disk-burnin.sh status` sums them up.

## The rules

1. **Test before trusting.** No drive holds data that matters until it has passed the steps that fit it below.
2. **Read-only first, writing only on empty space.** A write test erases what it tests, so it runs only on a blank
   disk or an empty, labelled partition. The scripts refuse anything mounted, held, or carrying a signature.
3. **One heavy job per disk at a time.** Two jobs on one disk slow each other and blur which one found a fault.
   Different disks can run at once; a SMART self-test costs no CPU (the drive runs it).
4. **A pass is a finished test with nothing rising.** The drive's own result "Completed without error", no bad blocks,
   and no rise in the warning counters: reallocated (5), reported uncorrectable (187), command timeout (188), pending
   (197), offline uncorrectable (198), interface CRC (199, usually the cable); for NVMe the critical warning bits,
   media and data integrity errors, and spare used.
5. **Any failure, the drive goes back.** Return or replace it; it does not get "light duty". A rise in 199 alone means
   reseat or replace the cable, then test again.
6. **Interruptions cost little.** A write test resumes at the segment it was in (512 GiB segments); a SMART test starts
   over. Avoid sleep and reboots during a run; if one happens, start the same command again.

## The steps

| # | Step | For | Command (from this folder) | Time (seen) |
| --- | --- | --- | --- | --- |
| 0 | **Identify** the disk by its stable name | every drive | `ls /dev/disk/by-id` (the name without `-partN`) | |
| 1 | **SMART extended self-test**: every sector read by the drive itself | every drive, data or not | `sudo systemctl start "disk-smart-long@$(systemd-escape <disk>).service"` | 20 TB HDD 25-27 h; 8 TB HDD 15½ h; 2-4 TB NVMe 1-4 h |
| 2a | **Whole-disk write test**: every block written and read back | a blank disk | `sudo systemctl start "disk-badblocks-disk@$(systemd-escape <disk>).service"` | 20 TB about 2 days |
| 2b | **Partition write test**, the same over one empty partition | empty space beside data (`partition-split.sh` makes it) | `sudo systemctl start disk-badblocks@<label>.service` | 6 TB about 13 h |
| 3 | **Data already on it**: verify what is there | a disk that already holds data | btrfs: `sudo btrfs scrub start -r <mount>` (mounted read-only); otherwise compare checksums with the source (`rsync -aHAX --dry-run --checksum`) | 5 TiB btrfs about 6 h |
| 4 | **Free space inside a filesystem that holds data** | the same disk, its unused space | `f3write <mount>` then `f3read <mount>` (package `f3`), mounted writable; delete the test files after | about 2 x free space at drive speed |
| 5 | **Final short SMART test**, after all writing | every drive that had step 2 | `sudo ./disk-burnin.sh smart-short <disk>` | about 2 min; the drive stays usable |
| 6 | **Filesystems, then data** | after every step above passed | business data: LUKS with btrfs inside (SOPIA's sensitive-material rules for the key); home: your choice | |

Order: 1, then 2 (or 3 and 4 where data exists), then 5, then 6. Steps 2a/2b need step 1 finished on that disk (the
script refuses while a self-test runs).

## Memory (the machine around the drives)

A machine that crashes or corrupts data with healthy drives gets its RAM tested: **memtest86+ 9.x, not Ubuntu's 5.01**
(5.01 hung in test 2 on dc01's board; 9.20 found its fault). At least 4 passes on all cores; one error fails the
stick. A weak cell can be fenced off with `memmap=<size>$<address>` until the stick is replaced, never instead of it.
The kernel's boot-time `memtest=4` and in-OS tests (`memshuffle.py`) can miss intermittent faults: on dc01 both passed
while memtest86+ found bit 59 failing.

## The record (2026-12-27 to 2027-01-01)

| Drive / part | Machine | Result |
| --- | --- | --- |
| Seagate IronWolf Pro 20 TB (ST20000NT001, WYD2LD5H) | limser | step 1 passed; `retro_archive` (8 TB, data) step 3 clean; `business_storage` and `home_storage` (6 TB each) made 12-30, `business_storage` step 2b passed 12-31 (0 bad blocks), now LUKS + btrfs at limser's `/srv/business`; `home_storage` step 2b, step 4 (`retro_archive`'s free space) and step 5 to follow |
| WD Ultrastar 20 TB (WUH722020CLE6L4, T0HV1MNH) | workstation | step 1 passed (new: 0 hours); step 2a passed 12-31 (37 segments, 8192-byte blocks, 0 bad blocks, 2 d 1 h); step 5 passed 01-01: cleared for use |
| Seagate 8 TB (ST8000DM004, ZR16194D) | workstation | step 1 passed |
| Intel 660p 2 TB NVMe | workstation | step 1 passed |
| WD_BLACK SN850X 4 TB NVMe x2 (one is Extra Storage) | workstation | step 1 passed, both |
| dc01's RAID 1 (two SanDisk SSDs) | dc01 | `md2` check, mismatch count 0 |
| dc01's RAM (2 x 8 GB DDR3-1600, non-ECC) | dc01 | **failed** memtest86+ 9.20: bit 59 at `0xb2db1140` and nearby, 9 errors in 4 passes; fenced with `memmap=`; sticks to be replaced |
