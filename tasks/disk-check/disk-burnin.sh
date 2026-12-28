#!/usr/bin/env bash
# disk-burnin.sh - test a disk before trusting it with long-term storage, as systemd services, so a run of a day or
# more can be checked on with `systemctl status` and `journalctl` instead of a terminal left open.
#
#   disk-burnin.sh smart-long <disk by-id name>     SMART extended self-test of the whole disk (reads only; ~27 h on 20 TB)
#   disk-burnin.sh badblocks  <partition label>     one destructive write-and-read pass over an EMPTY partition
#   disk-burnin.sh badblocks-disk <disk by-id name> the same over a whole BLANK disk (no partition table, nothing on it)
#   disk-burnin.sh status                           every run's state, progress and SMART attribute changes
#
# The tests run as the services disk-smart-long@<disk by-id name>, disk-badblocks@<partition label> and
# disk-badblocks-disk@<disk by-id name> (README.md here). Each run keeps its record in /var/lib/disk-burnin/<instance>/: state, SMART snapshots before and
# after, the bad-block list and the progress log.
#
# The write test refuses anything that is not plainly empty: only the partition labels listed in WRITE_TEST_LABELS,
# never a mounted partition, never one holding any filesystem, RAID or LUKS signature, and never while a SMART
# self-test runs on the same disk. The whole-disk test refuses a disk with any partition, any partition table or other
# signature, anything mounted or holding it open, and a disk mid self-test: only a disk as blank as it came.
set -Eeuo pipefail

STATE_ROOT=${DISK_BURNIN_STATE:-/var/lib/disk-burnin}
POLL_SECONDS=${DISK_BURNIN_POLL:-600}
# The partitions a write test may touch: new, empty ones only. Add a label here deliberately, never by pattern.
WRITE_TEST_LABELS=(business_storage home_storage)
# The SMART attributes that say a disk is failing: reallocated sectors (5), reported uncorrectable (187), command
# timeouts (188), pending sectors (197), offline uncorrectable (198), interface CRC errors (199, usually the cable).
KEY_ATTRS=(5 187 188 197 198 199)

die() { echo "disk-burnin: $*" >&2; exit 2; }
need_root() { [ "$(id -u)" = 0 ] || die "run as root (the services do)"; }
say() { echo "disk-burnin: $*"; }

# smartctl's exit status is a bitmask of findings, not a failure of the command, so its output is what is read:
# every call goes through smart(), which never fails, so pipefail and errexit see only real errors.
smart() { smartctl "$@" 2>/dev/null || true; }

snapshot() { # <device> <state dir> <label>
  smart -x "$1" > "$2/smart-$3.txt"
  smart -A "$1" | awk -v want=" ${KEY_ATTRS[*]} " '$1 ~ /^[0-9]+$/ && index(want, " " $1 " ") { print $1, $2, $10 }' > "$2/attrs-$3.txt" || true
}

# Prints each key attribute that rose between the two snapshots; returns 0 when none did, 1 when any did.
attrs_steady() { # <state dir>
  local st=$1 rose=0 id name before after
  [ -f "$st/attrs-before.txt" ] && [ -f "$st/attrs-after.txt" ] || return 0
  while read -r id name before; do
    after=$(awk -v id="$id" '$1 == id { print $3 }' "$st/attrs-after.txt")
    if [ -n "$after" ] && [ "$after" -gt "$before" ] 2>/dev/null; then
      echo "  attribute $id $name rose: $before -> $after"; rose=1
    fi
  done < "$st/attrs-before.txt"
  return $rose
}

# badblocks counts blocks in 32 bits, so a device of 2^32 blocks or more is refused ("Value too large"): 4096-byte blocks
# reach 16 TiB, and a 20 TB disk is 18.2 TiB. The block size doubles until the count fits (8192 for 16-32 TiB).
block_size_for() { # <device>
  local bytes bs=4096
  bytes=$(blockdev --getsize64 "$1")
  while [ $(( bytes / bs )) -ge 4294967296 ]; do bs=$(( bs * 2 )); done
  echo "$bs"
}

self_test_running() { grep -q "Self-test routine in progress" <<< "$(smart -c "$1")"; }
# The drive's own line on its running test, e.g. "90% of test remaining."
test_progress() { smart -c "$1" | grep -A1 "Self-test execution status" | tail -1 | sed 's/^[[:space:]]*//' || true; }

smart_long() { # <disk by-id name>
  need_root
  local name=$1 dev=/dev/disk/by-id/$1 st=$STATE_ROOT/$1
  case "$name" in *-part[0-9]*) die "$name is a partition; the SMART test is of the whole disk";; esac
  [ -b "$dev" ] || die "$dev is not a block device (ls /dev/disk/by-id)"
  mkdir -p "$st"; echo running > "$st/state"; date -u +%FT%TZ > "$st/started"
  snapshot "$dev" "$st" before
  if self_test_running "$dev"; then
    say "a self-test is already running on $name; following it"
  else
    smart -t long "$dev" > /dev/null
    self_test_running "$dev" || { echo failed > "$st/state"; die "the drive did not start its extended self-test (smartctl -c $dev)"; }
  fi
  local minutes
  minutes=$(smart -c "$dev" | awk '/Extended self-test routine/ { getline; if (match($0, /\(([ 0-9]+)\)/)) { print substr($0, RSTART + 1, RLENGTH - 2) + 0 }; exit }')
  say "extended self-test of $name running; the drive estimates ${minutes:-?} minutes; checking every ${POLL_SECONDS}s"
  while self_test_running "$dev"; do
    say "$(test_progress "$dev")"
    sleep "$POLL_SECONDS"
  done
  snapshot "$dev" "$st" after
  local result
  result=$(smart -l selftest "$dev" | awk '/^# 1 / { sub(/^# 1 +/, ""); print; exit }')
  say "latest self-test: $result"
  if [[ $result == *"Extended offline"*"Completed without error"* ]] && attrs_steady "$st"; then
    echo passed > "$st/state"; say "PASSED: $name"
  else
    attrs_steady "$st" || true
    echo failed > "$st/state"; say "FAILED: $name (smartctl -l selftest $dev; $st/smart-after.txt)"; exit 1
  fi
}

bad_blocks() { # <partition label>
  need_root
  local label=$1 link=/dev/disk/by-partlabel/$1 st=$STATE_ROOT/$1 ok=0 l
  for l in "${WRITE_TEST_LABELS[@]}"; do [ "$l" = "$label" ] && ok=1; done
  [ $ok = 1 ] || die "the write test erases its partition, so it runs only on: ${WRITE_TEST_LABELS[*]} (not $label)"
  [ -b "$link" ] || die "no partition labelled $label (lsblk -o NAME,PARTLABEL)"
  local dev disk sig
  dev=$(readlink -f "$link")
  findmnt -rn -S "$dev" > /dev/null && die "$dev is mounted"
  sig=$(blkid -p -o value -s TYPE "$dev" 2>/dev/null || true)
  [ -z "$sig" ] || die "$dev holds a $sig signature; a write test would destroy it"
  disk=/dev/$(lsblk -no PKNAME "$dev")
  self_test_running "$disk" && die "a SMART self-test is running on $disk; let disk-smart-long finish first"
  write_test "$dev" "$disk" "$st" "$label"
}

# One random-pattern pass, write then read back, over <device> (destructive; the callers have refused anything in use).
write_test() { # <device> <its disk> <state dir> <name for the record>
  local dev=$1 disk=$2 st=$3 label=$4 bs
  bs=$(block_size_for "$dev")
  mkdir -p "$st"; echo running > "$st/state"; date -u +%FT%TZ > "$st/started"
  snapshot "$disk" "$st" before
  say "write test of $label ($dev, ${bs}-byte blocks): one random-pattern pass, write then read back; progress in $st/badblocks.log"
  # -w writes and reads back (destructive); -t random one pattern; -s progress; -o the bad-block list.
  local rc
  set +e
  badblocks -b "$bs" -c 1024 -w -s -v -t random -o "$st/bad-blocks.txt" "$dev" 2>&1 \
    | stdbuf -o0 tr '\b' '\n' | grep --line-buffered -v '^[[:space:]]*$' > "$st/badblocks.log"
  rc=${PIPESTATUS[0]}
  set -e
  snapshot "$disk" "$st" after
  local bad=0
  [ -f "$st/bad-blocks.txt" ] && bad=$(grep -c . "$st/bad-blocks.txt" || true)
  say "badblocks exited $rc with $bad bad block(s) (block size $bs)"
  if [ "$rc" = 0 ] && [ "$bad" = 0 ] && attrs_steady "$st"; then
    echo passed > "$st/state"; say "PASSED: $label"
  else
    attrs_steady "$st" || true
    echo failed > "$st/state"; say "FAILED: $label ($st)"; exit 1
  fi
}

# The whole-disk write test, for a new disk before it is partitioned. Its record is <disk>.write, beside the SMART one.
bad_blocks_disk() { # <disk by-id name>
  need_root
  local name=$1 dev=/dev/disk/by-id/$1
  case "$name" in *-part[0-9]*) die "$name is a partition; the whole-disk test is of a disk (badblocks <label> for a partition)";; esac
  [ -b "$dev" ] || die "$dev is not a block device (ls /dev/disk/by-id)"
  dev=$(readlink -f "$dev")
  [ "$(lsblk -dno TYPE "$dev")" = disk ] || die "$dev is not a whole disk"
  local parts sig pt k
  parts=$(lsblk -nro NAME "$dev" | tail -n +2 | wc -l)
  [ "$parts" = 0 ] || die "$dev has $parts partition(s) or other devices on it; the whole-disk test runs only on a blank disk"
  pt=$(blkid -p -o value -s PTTYPE "$dev" 2>/dev/null || true)
  [ -z "$pt" ] || die "$dev holds a $pt partition table; the whole-disk test runs only on a blank disk"
  sig=$(blkid -p -o value -s TYPE "$dev" 2>/dev/null || true)
  [ -z "$sig" ] || die "$dev holds a $sig signature; a write test would destroy it"
  [ -z "$(wipefs -n "$dev" 2>/dev/null | tail -n +2)" ] || die "wipefs finds signatures on $dev; the whole-disk test runs only on a blank disk"
  findmnt -rn -S "$dev" > /dev/null && die "$dev is mounted"
  k=$(basename "$dev")
  [ -z "$(ls -A "/sys/block/$k/holders" 2>/dev/null)" ] || die "$dev is held by $(ls "/sys/block/$k/holders" | tr '\n' ' ')"
  self_test_running "$dev" && die "a SMART self-test is running on $dev; let disk-smart-long finish first"
  write_test "$dev" "$dev" "$STATE_ROOT/$name.write" "$name"
}

status() {
  [ -d "$STATE_ROOT" ] || { say "no runs yet ($STATE_ROOT)"; return 0; }
  local st name
  for st in "$STATE_ROOT"/*/; do
    [ -d "$st" ] || continue
    name=$(basename "$st")
    echo "== $name: $(cat "$st/state" 2>/dev/null || echo unknown), started $(cat "$st/started" 2>/dev/null || echo ?)"
    if [ -b "/dev/disk/by-id/$name" ]; then
      self_test_running "/dev/disk/by-id/$name" && echo "  running: $(test_progress "/dev/disk/by-id/$name")"
    fi
    [ -f "$st/badblocks.log" ] && echo "  last: $(tail -1 "$st/badblocks.log")"
    [ -f "$st/bad-blocks.txt" ] && echo "  bad blocks so far: $(grep -c . "$st/bad-blocks.txt" || true)"
    if [ -f "$st/attrs-after.txt" ]; then
      if attrs_steady "$st"; then echo "  key SMART attributes: unchanged"; fi
    fi
  done
}

case "${1:-}" in
  smart-long) smart_long "${2:?usage: disk-burnin.sh smart-long <disk by-id name>}" ;;
  badblocks)  bad_blocks "${2:?usage: disk-burnin.sh badblocks <partition label>}" ;;
  badblocks-disk) bad_blocks_disk "${2:?usage: disk-burnin.sh badblocks-disk <disk by-id name>}" ;;
  status)     status ;;
  *) echo "usage: disk-burnin.sh smart-long <disk by-id name> | badblocks <partition label> | badblocks-disk <disk by-id name> | status" >&2; exit 2 ;;
esac
