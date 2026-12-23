#!/usr/bin/env bash
# partition-split.sh <disk by-id name> [--apply] - splits a disk's free space after its one existing partition into
# two new, empty, equal GPT partitions labelled business_storage and home_storage, ready for disk-badblocks@ and then
# their filesystems (README.md here).
#
# Without --apply it only prints the plan. With --apply it first saves the partition table to
# /var/lib/disk-burnin/<disk>/gpt-before-<time>.bin (restore: sgdisk --load-backup=<file> <disk>), then adds the two
# partitions. It never moves, resizes or writes inside an existing partition, and refuses unless the disk holds
# exactly one partition, labelled EXPECT_LABEL, with the new labels absent and at least MIN_FREE_TB free after it.
set -Eeuo pipefail

EXPECT_LABEL=${EXPECT_LABEL:-retro_archive}
NEW_LABELS=(business_storage home_storage)
MIN_FREE_TB=${MIN_FREE_TB:-11}
STATE_ROOT=${DISK_BURNIN_STATE:-/var/lib/disk-burnin}

die() { echo "partition-split: $*" >&2; exit 2; }
[ "$(id -u)" = 0 ] || die "run as root"
name=${1:?usage: partition-split.sh <disk by-id name> [--apply]}
apply=${2:-}
case "$name" in *-part[0-9]*) die "$name is a partition; name the whole disk";; esac
dev=$(readlink -f "/dev/disk/by-id/$name")
[ -b "$dev" ] || die "/dev/disk/by-id/$name is not a block device"
base=$(basename "$dev")

parts=$(lsblk -nr -o NAME,TYPE "$dev" | awk '$2 == "part"' | wc -l)
[ "$parts" = 1 ] || die "$dev holds $parts partitions, not 1; nothing done (lsblk $dev)"
p1=$(lsblk -nr -o NAME,TYPE "$dev" | awk '$2 == "part" { print $1 }')
label=$(lsblk -no PARTLABEL "/dev/$p1")
[ "$label" = "$EXPECT_LABEL" ] || die "its partition is labelled '$label', not '$EXPECT_LABEL'; nothing done"
for l in "${NEW_LABELS[@]}"; do [ ! -e "/dev/disk/by-partlabel/$l" ] || die "a partition labelled $l already exists"; done
sgdisk -p "$dev" > /dev/null 2>&1 || die "$dev has no readable GPT (sgdisk -p $dev)"

sector=$(cat "/sys/block/$base/queue/logical_block_size")
p1_start=$(cat "/sys/block/$base/$p1/start")
p1_size=$(cat "/sys/block/$base/$p1/size")
last=$(sgdisk -E "$dev" | tail -1)          # the last usable sector, before the backup GPT
align=$((1048576 / sector))                 # 1 MiB
start=$(( ( (p1_start + p1_size + align - 1) / align ) * align ))
free=$(( last - start + 1 ))
[ "$free" -gt 0 ] || die "no free space after $p1"
tb() { awk -v s="$1" -v b="$sector" 'BEGIN { printf "%.3f TB", s * b / 1e12 }'; }
min=$(awk -v t="$MIN_FREE_TB" -v b="$sector" 'BEGIN { printf "%d", t * 1e12 / b }')
[ "$free" -ge "$min" ] || die "only $(tb "$free") free after $p1, under $MIN_FREE_TB TB; nothing done"
half=$(( (free / 2 / align) * align ))
s2=$start; e2=$(( start + half - 1 ))
s3=$(( e2 + 1 )); e3=$last

echo "disk $name ($dev), $(tb "$(cat "/sys/block/$base/size")"), GPT"
echo "  keep  $p1  $EXPECT_LABEL  sectors $p1_start-$((p1_start + p1_size - 1))  $(tb "$p1_size")  (untouched)"
echo "  new   2  ${NEW_LABELS[0]}  sectors $s2-$e2  $(tb $((e2 - s2 + 1)))"
echo "  new   3  ${NEW_LABELS[1]}  sectors $s3-$e3  $(tb $((e3 - s3 + 1)))"
[ "$apply" = --apply ] || { echo "plan only; run again with --apply to create them"; exit 0; }

mkdir -p "$STATE_ROOT/$name"
backup="$STATE_ROOT/$name/gpt-before-$(date -u +%Y%m%dT%H%M%SZ).bin"
sgdisk --backup="$backup" "$dev" > /dev/null
echo "partition table saved to $backup"
sgdisk -n "2:$s2:$e2" -t 2:8300 -c "2:${NEW_LABELS[0]}" -n "3:$s3:$e3" -t 3:8300 -c "3:${NEW_LABELS[1]}" "$dev"
partprobe "$dev" || true
udevadm settle || true
lsblk -o NAME,SIZE,FSTYPE,PARTLABEL "$dev"
