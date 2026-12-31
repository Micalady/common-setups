#!/usr/bin/env bash
# disk-burnin.sh - test a disk before trusting it with long-term storage, as systemd services, so a run of a day or
# more can be checked on with `systemctl status` and `journalctl` instead of a terminal left open.
#
#   disk-burnin.sh smart-long <disk by-id name>     SMART extended self-test of the whole disk (reads only; ~27 h on 20 TB);
#                                                   ATA (ata-...) or NVMe (nvme-..., a drive that lists Self_Test)
#   disk-burnin.sh smart-short <disk by-id name>    SMART short self-test (about 2 minutes; the drive stays usable),
#                                                   run in the terminal: the final check after the write tests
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
# self-test runs on the same disk. A test interrupted mid-way is resumed by starting it again (its record must match:
# the same block size and segments); to start a write test over, remove its record directory. The whole-disk test refuses a disk with any partition, any partition table or other
# signature, anything mounted or holding it open, and a disk mid self-test: only a disk as blank as it came.
set -Eeuo pipefail

STATE_ROOT=${DISK_BURNIN_STATE:-/var/lib/disk-burnin}
POLL_SECONDS=${DISK_BURNIN_POLL:-600}
# A write test runs in segments of this size, each written then read back on its own, and records each one that passes:
# an interrupted test (a reboot, a stop, a power cut) resumes at the segment it was in, losing at most one segment.
SEGMENT_GIB=${DISK_BURNIN_SEGMENT_GIB:-512}
# The partitions a write test may touch: new, empty ones only. Add a label here deliberately, never by pattern.
WRITE_TEST_LABELS=(business_storage home_storage)
# The SMART attributes that say a disk is failing: reallocated sectors (5), reported uncorrectable (187), command
# timeouts (188), pending sectors (197), offline uncorrectable (198), interface CRC errors (199, usually the cable).
KEY_ATTRS=(5 187 188 197 198 199)
# NVMe drives have no numbered attributes; their failure signs, from the health log: the critical warning bits, media
# and data integrity errors, and spare blocks used up (100 - Available Spare). "Error Information Log Entries" is left
# out: it counts rejected commands too, and rises on healthy drives.

die() { echo "disk-burnin: $*" >&2; exit 2; }
need_root() { [ "$(id -u)" = 0 ] || die "run as root (the services do)"; }
say() { echo "disk-burnin: $*"; }

# smartctl's exit status is a bitmask of findings, not a failure of the command, so its output is what is read:
# every call goes through smart(), which never fails, so pipefail and errexit see only real errors.
smart() { smartctl "$@" 2>/dev/null || true; }

# True for an NVMe device (by-id names resolve to /dev/nvmeXnY).
is_nvme() { [[ $(basename "$(readlink -f "$1")") == nvme* ]]; }

snapshot() { # <device> <state dir> <label>
  smart -x "$1" > "$2/smart-$3.txt"
  if is_nvme "$1"; then
    smart -A "$1" | awk -F: '
      function num(v) { gsub(/[ ,%]/, "", v); return v }
      function hex(v,  i, n) { v = tolower(num(v)); sub(/^0x/, "", v); n = 0
        for (i = 1; i <= length(v); i++) n = n * 16 + index("0123456789abcdef", substr(v, i, 1)) - 1; return n }
      /^Critical Warning:/                 { print "nvme_cw Critical_Warning", hex($2) }
      /^Media and Data Integrity Errors:/  { print "nvme_media Media_Data_Integrity_Errors", num($2) }
      /^Available Spare:/                  { print "nvme_spare_used Spare_Used_Percent", 100 - num($2) }' > "$2/attrs-$3.txt" || true
  else
    smart -A "$1" | awk -v want=" ${KEY_ATTRS[*]} " '$1 ~ /^[0-9]+$/ && index(want, " " $1 " ") { print $1, $2, $10 }' > "$2/attrs-$3.txt" || true
  fi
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

# A stop (systemctl stop, a reboot, Ctrl-C) records "interrupted", when, and the last progress line, so the record never
# claims a run that no longer exists. A power cut leaves no chance to write: status() then reports the stale "running"
# (nothing holds the record's lock), and starting the test again resumes it.
CUR_ST=""
on_stop() {
  [ -n "$CUR_ST" ] || exit 143
  echo interrupted > "$CUR_ST/state"
  { echo "at $(date -u +%FT%TZ)"
    [ -f "$CUR_ST/segment-current" ] && echo "in segment $(( $(cat "$CUR_ST/segment-current") + 1 ))"
    [ -f "$CUR_ST/badblocks.log" ] && echo "last: $(tail -1 "$CUR_ST/badblocks.log")"
  } > "$CUR_ST/interrupted"
  say "interrupted; the record is $CUR_ST (start it again to resume)"
  exit 143
}
# Takes the record's lock for the rest of the run; refuses if another run holds it.
take_lock() { # <state dir> <name>
  exec 9> "$1/lock"
  flock -n 9 || die "a test of $2 is already running (its record is locked)"
}

# badblocks counts blocks in 32 bits, so a device of 2^32 blocks or more is refused ("Value too large"): 4096-byte blocks
# reach 16 TiB, and a 20 TB disk is 18.2 TiB. The block size doubles until the count fits (8192 for 16-32 TiB).
block_size_for() { # <device>
  local bytes bs=4096
  bytes=$(blockdev --getsize64 "$1")
  while [ $(( bytes / bs )) -ge 4294967296 ]; do bs=$(( bs * 2 )); done
  echo "$bs"
}

# ATA reports a running test in its capabilities ("Self-test routine in progress"); NVMe in its self-test log
# ("Self-test status: Extended self-test in progress (37% completed)"; smartctl 7.5, nvmeprint.cpp).
self_test_running() {
  if is_nvme "$1"; then grep -q -E "^Self-test status: (Short|Extended|Vendor specific) self-test in progress" <<< "$(smart -l selftest "$1")"
  else grep -q "Self-test routine in progress" <<< "$(smart -c "$1")"; fi
}
# The drive's own line on its running test, e.g. "90% of test remaining." (ATA) or "37% completed" (NVMe).
test_progress() {
  if is_nvme "$1"; then smart -l selftest "$1" | sed -n 's/^Self-test status: .*(\([0-9]*% completed\)).*/\1/p' || true
  else smart -c "$1" | grep -A1 "Self-test execution status" | tail -1 | sed 's/^[[:space:]]*//' || true; fi
}
# The newest self-test log entry: ATA's "# 1" line, NVMe's entry 0 under its "Num  Test_Description" header.
latest_self_test() {
  if is_nvme "$1"; then smart -l selftest "$1" | awk '/^Num +Test_Description/ { getline; sub(/^ *0 +/, ""); print; exit }'
  else smart -l selftest "$1" | awk '/^# 1 / { sub(/^# 1 +/, ""); print; exit }'; fi
}

smart_long() { smart_test long "$1"; }
smart_short() { smart_test short "$1"; }

# A SMART self-test of <kind> long (extended) or short. The long test's record is <disk>, the short one's <disk>.short.
smart_test() { # <long|short> <disk by-id name>
  need_root
  local kind=$1 name=$2 dev=/dev/disk/by-id/$2 st word poll
  if [ "$kind" = long ]; then st=$STATE_ROOT/$name; word=Extended; poll=$POLL_SECONDS
  else st=$STATE_ROOT/$name.short; word=Short; poll=15; fi
  case "$name" in *-part[0-9]*) die "$name is a partition; the SMART test is of the whole disk";; esac
  [ -b "$dev" ] || die "$dev is not a block device (ls /dev/disk/by-id)"
  if is_nvme "$dev"; then
    grep -q -E "^Optional Admin Commands.* Self_Test" <<< "$(smart -c "$dev")" \
      || die "$name does not support NVMe self-tests (no Self_Test in smartctl -c's Optional Admin Commands)"
  fi
  mkdir -p "$st"; take_lock "$st" "$name"
  CUR_ST=$st; trap on_stop TERM INT HUP
  if [ "$(cat "$st/state" 2>/dev/null)" = interrupted ] || [ "$(cat "$st/state" 2>/dev/null)" = running ]; then
    say "the last run of $name was interrupted; starting the drive's test again (a power cycle aborts it)"
  else
    date -u +%FT%TZ > "$st/started"; snapshot "$dev" "$st" before
  fi
  echo running > "$st/state"; rm -f "$st/interrupted"
  if self_test_running "$dev"; then
    say "a self-test is already running on $name; following it"
  else
    smart -t "$kind" "$dev" > /dev/null
    sleep 2
    self_test_running "$dev" || [ "$kind" = short ] || { echo failed > "$st/state"; die "the drive did not start its $kind self-test (smartctl -c $dev)"; }
  fi
  local minutes
  minutes=$(smart -c "$dev" | awk -v w="$word" '$0 ~ w " self-test routine" { getline; if (match($0, /\(([ 0-9]+)\)/)) { print substr($0, RSTART + 1, RLENGTH - 2) + 0 }; exit }')
  say "$kind self-test of $name running; the drive estimates ${minutes:-?} minutes; checking every ${poll}s"
  while self_test_running "$dev"; do
    say "$(test_progress "$dev")"
    sleep "$poll"
  done
  snapshot "$dev" "$st" after
  local result
  result=$(latest_self_test "$dev")
  say "latest self-test: $result"
  if [[ $result == *"$word"*"Completed without error"* ]] && attrs_steady "$st"; then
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
  # A resumed test's partition holds its own random pattern, so only a new test checks for signatures.
  if ! resumable "$st"; then
    sig=$(blkid -p -o value -s TYPE "$dev" 2>/dev/null || true)
    [ -z "$sig" ] || die "$dev holds a $sig signature; a write test would destroy it"
  fi
  disk=/dev/$(lsblk -no PKNAME "$dev")
  self_test_running "$disk" && die "a SMART self-test is running on $disk; let disk-smart-long finish first"
  write_test "$dev" "$disk" "$st" "$label"
}

# True when <state dir> holds a write test that started and did not finish (interrupted, or "running" after a power cut).
resumable() { # <state dir>
  [ -f "$1/plan" ] || return 1
  case "$(cat "$1/state" 2>/dev/null)" in interrupted|running) return 0;; *) return 1;; esac
}

# One random-pattern pass, write then read back, over <device> (destructive; the callers have refused anything in use),
# in segments of SEGMENT_GIB: each segment is written and read back on its own, and recorded in segments-done when it
# is through. Starting it again resumes at the first segment not done; every block is still written and read back once.
write_test() { # <device> <its disk> <state dir> <name for the record>
  local dev=$1 disk=$2 st=$3 label=$4 bs total seg nseg plan i first last rc nbad done_n
  mkdir -p "$st"; take_lock "$st" "$label"
  bs=$(block_size_for "$dev")
  total=$(( $(blockdev --getsize64 "$dev") / bs ))
  seg=$(( SEGMENT_GIB * 1073741824 / bs ))
  nseg=$(( (total + seg - 1) / seg ))
  plan="block_size=$bs blocks=$total segment_blocks=$seg segments=$nseg"
  if [ -f "$st/plan" ]; then
    case "$(cat "$st/state" 2>/dev/null)" in
      passed|failed) die "the write test of $label already $(cat "$st/state"); remove $st to run it again";;
    esac
    [ "$(cat "$st/plan")" = "$plan" ] || die "$st was made with another plan ($(cat "$st/plan")); remove $st to start over"
    done_n=$(grep -c . "$st/segments-done" 2>/dev/null) || true
    say "resuming the write test of $label: ${done_n:-0} of $nseg segment(s) already through"
  else
    echo "$plan" > "$st/plan"; : > "$st/segments-done"; date -u +%FT%TZ > "$st/started"
    snapshot "$disk" "$st" before
  fi
  CUR_ST=$st; trap on_stop TERM INT HUP
  echo running > "$st/state"; rm -f "$st/interrupted"
  say "write test of $label ($dev, ${bs}-byte blocks, $nseg segment(s) of ${SEGMENT_GIB} GiB): random pattern, write then read back; progress in $st/badblocks.log"
  for (( i = 0; i < nseg; i++ )); do
    grep -qx "$i" "$st/segments-done" && continue
    first=$(( i * seg )); last=$(( first + seg - 1 )); [ "$last" -lt "$total" ] || last=$(( total - 1 ))
    echo "$i" > "$st/segment-current"
    say "segment $(( i + 1 ))/$nseg: blocks $first-$last"
    # -w writes and reads back (destructive); -t random one pattern; -s progress; -o the bad-block list;
    # the last two arguments are the segment's last and first block.
    set +e
    badblocks -b "$bs" -c 1024 -w -s -v -t random -o "$st/bad-blocks.$i.txt" "$dev" "$last" "$first" 2>&1 \
      | stdbuf -o0 tr '\b' '\n' | grep --line-buffered -v '^[[:space:]]*$' > "$st/badblocks.log"
    rc=${PIPESTATUS[0]}
    set -e
    # Killed by a signal the trap did not see (it runs after the pipeline): an interruption, not a disk failure.
    [ "$rc" -lt 128 ] || on_stop
    if [ "$rc" != 0 ]; then
      snapshot "$disk" "$st" after
      echo failed > "$st/state"; say "FAILED: $label: badblocks exited $rc in segment $(( i + 1 )) ($st/badblocks.log)"; exit 1
    fi
    nbad=$(grep -c . "$st/bad-blocks.$i.txt" 2>/dev/null) || true
    [ "${nbad:-0}" = 0 ] || { echo "$i ${nbad}" >> "$st/segments-bad"; say "segment $(( i + 1 )): ${nbad} bad block(s)"; }
    echo "$i" >> "$st/segments-done"
  done
  rm -f "$st/segment-current"
  cat "$st"/bad-blocks.*.txt 2>/dev/null > "$st/bad-blocks.txt" || true
  snapshot "$disk" "$st" after
  local bad
  bad=$(grep -c . "$st/bad-blocks.txt" 2>/dev/null) || true
  bad=${bad:-0}
  say "all $nseg segment(s) through: $bad bad block(s) (block size $bs)"
  if [ "$bad" = 0 ] && attrs_steady "$st"; then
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
  # A resumed test's disk holds its own random pattern, so only a new test checks for signatures; partitions,
  # mounts and holders are refused either way.
  if ! resumable "$STATE_ROOT/$name.write"; then
    pt=$(blkid -p -o value -s PTTYPE "$dev" 2>/dev/null || true)
    [ -z "$pt" ] || die "$dev holds a $pt partition table; the whole-disk test runs only on a blank disk"
    sig=$(blkid -p -o value -s TYPE "$dev" 2>/dev/null || true)
    [ -z "$sig" ] || die "$dev holds a $sig signature; a write test would destroy it"
    [ -z "$(wipefs -n "$dev" 2>/dev/null | tail -n +2)" ] || die "wipefs finds signatures on $dev; the whole-disk test runs only on a blank disk"
  fi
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
    local state; state=$(cat "$st/state" 2>/dev/null || echo unknown)
    # "running" with nobody holding the lock is a run that ended without recording it (a power cut).
    if [ "$state" = running ] && [ -f "$st/lock" ] && flock -n "$st/lock" true 2>/dev/null; then
      state="interrupted (no process; the machine likely lost power): start it again to resume"
    fi
    echo "== $name: $state, started $(cat "$st/started" 2>/dev/null || echo ?)"
    [ -f "$st/interrupted" ] && sed 's/^/  interrupted /' "$st/interrupted"
    if [ -f "$st/plan" ]; then
      local nd; nd=$(grep -c . "$st/segments-done" 2>/dev/null) || true
      echo "  segments through: ${nd:-0} of $(sed -n 's/.*segments=\([0-9]*\).*/\1/p' "$st/plan")$([ -f "$st/segment-current" ] && echo ", in segment $(( $(cat "$st/segment-current") + 1 ))")"
    fi
    if [ -b "/dev/disk/by-id/$name" ]; then
      self_test_running "/dev/disk/by-id/$name" && echo "  running: $(test_progress "/dev/disk/by-id/$name")"
    fi
    [ -f "$st/badblocks.log" ] && echo "  last: $(tail -1 "$st/badblocks.log")"
    if compgen -G "$st/bad-blocks.*.txt" > /dev/null; then echo "  bad blocks so far: $(cat "$st"/bad-blocks.*.txt | grep -c . || true)"; fi
    if [ -f "$st/attrs-after.txt" ]; then
      if attrs_steady "$st"; then echo "  key SMART attributes: unchanged"; fi
    fi
  done
}

# Sourced (tests), only the functions load; run, the command is carried out.
[[ ${BASH_SOURCE[0]} == "$0" ]] || return 0
case "${1:-}" in
  smart-long) smart_long "${2:?usage: disk-burnin.sh smart-long <disk by-id name>}" ;;
  smart-short) smart_short "${2:?usage: disk-burnin.sh smart-short <disk by-id name>}" ;;
  badblocks)  bad_blocks "${2:?usage: disk-burnin.sh badblocks <partition label>}" ;;
  badblocks-disk) bad_blocks_disk "${2:?usage: disk-burnin.sh badblocks-disk <disk by-id name>}" ;;
  status)     status ;;
  *) echo "usage: disk-burnin.sh smart-long <disk by-id name> | smart-short <disk by-id name> | badblocks <partition label> | badblocks-disk <disk by-id name> | status" >&2; exit 2 ;;
esac
