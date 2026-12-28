#!/usr/bin/env bash
#
# Install the RW_LEGACY payload on a Chromebook running stock firmware.
#
# Only the RW_LEGACY region of the flash is written. It's not used for booting
# ChromeOS and not covered by write protection.
#
# Messages are in English, since the ChromeOS console (VT2) lacks other fonts.

set -euo pipefail

REGION=RW_LEGACY
DEFAULT_IMAGE=rwl_altfw-jsl.bin
# Can be overridden to test this script using flashrom's dummy programmer
read -ra FLASHROM <<< "${FLASHROM:-flashrom -p internal}"

usage() {
	cat <<-USAGE
	Usage: sudo bash $0 [-y] [IMAGE]
	       sudo bash $0 [-y] --restore BACKUP

	Install IMAGE (default: ${DEFAULT_IMAGE} next to this script) to the
	${REGION} region. The previous content is saved next to the image.

	  -y         Don't ask for confirmation
	  --restore  Write back a backup created by this script
	USAGE
}

die() {
	echo "ERROR: $*" >&2
	exit 1
}

# Print a little or big endian 32-bit value: u32le|u32be <file> <offset>
u32le() {
	local b
	read -ra b < <(od -An -v -tu1 -j "$2" -N 4 "$1")
	[ ${#b[@]} -eq 4 ] || return 1
	echo $((b[0] | b[1] << 8 | b[2] << 16 | b[3] << 24))
}

u32be() {
	local b
	read -ra b < <(od -An -v -tu1 -j "$2" -N 4 "$1")
	[ ${#b[@]} -eq 4 ] || return 1
	echo $((b[0] << 24 | b[1] << 16 | b[2] << 8 | b[3]))
}

# Print a string: str <file> <offset> <maximum length>
str() {
	tail -c +$(($2 + 1)) "$1" | head -c "$3" | tr -d '\0'
}

checksum() {
	sha256sum < "$1" | cut -d' ' -f1
}

# Read a flash region: read_region <name> <file>
read_region() {
	rm -f "$2"
	"${FLASHROM[@]}" --fmap -i "$1:$2" -r "$TMP/full" > "$TMP/log" 2>&1 && [ -s "$2" ]
}

# Set REGION_OFFSET and REGION_SIZE using the FMAP stored in the flash
find_region() {
	local fmap=$TMP/fmap count area i

	read_region FMAP "$fmap" || {
		cat "$TMP/log" >&2
		die "Can't read the flash. If this isn't ChromeOS, try booting with iomem=relaxed."
	}
	[ "$(str "$fmap" 0 8)" = "__FMAP__" ] || die "The flash doesn't contain a valid FMAP."

	# Header: 56 bytes, number of areas at 54. Area: offset, size, name[32], flags
	count=$(($(u32le "$fmap" 52) >> 16))
	for ((i = 0; i < count; i++)); do
		area=$((56 + i * 42))
		if [ "$(str "$fmap" $((area + 8)) 32)" = "$REGION" ]; then
			REGION_OFFSET=$(u32le "$fmap" "$area")
			REGION_SIZE=$(u32le "$fmap" $((area + 4)))
			return
		fi
	done
	die "There's no ${REGION} region. Is this device running stock firmware?"
}

# Make sure that the stock firmware is going to find the bootloader
check_image() {
	local image=$1 size header offset end

	size=$(stat -c %s "$image")
	[ "$size" -eq "$REGION_SIZE" ] ||
		die "$image is $size bytes, but this device needs $REGION_SIZE. It's for a different device."

	# The last 4 bytes point to the CBFS master header, relative to the end
	header=$(($(u32le "$image" $((size - 4))) + size - (1 << 32)))
	if [ "$header" -lt 0 ] || [ "$header" -gt $((size - 32)) ] ||
	   [ "$(str "$image" "$header" 4)" != "ORBC" ]; then
		die "$image isn't a valid ${REGION} image. Don't use the .fd file, it can't be booted directly."
	fi

	end=$(u32be "$image" $((header + 8)))
	offset=$(u32be "$image" $((header + 20)))
	if [ "$offset" -ne "$REGION_OFFSET" ] || [ "$end" -ne $((REGION_OFFSET + REGION_SIZE)) ]; then
		die "$(printf '%s is for a device with %s at 0x%x, but here it is at 0x%x.' \
			"$image" "$REGION" "$offset" "$REGION_OFFSET")"
	fi

	grep -qa "altfw/list" "$image" || die "$image doesn't contain a bootloader."
}

check_checksum() {
	local expected

	if [ ! -f "$1.sha256" ]; then
		echo "NOTE: $1.sha256 not found, can't check for a corrupted download."
		return
	fi
	read -r expected _ < "$1.sha256"
	[ "$(checksum "$1")" = "$expected" ] || die "The checksum of $1 doesn't match, download it again."
}

enable_altfw() {
	if ! command -v crossystem > /dev/null; then
		echo "NOTE: This isn't ChromeOS. If booting alternate firmware isn't enabled yet, run"
		echo "      this in ChromeOS: sudo crossystem dev_boot_altfw=1 dev_boot_legacy=1"
		return
	fi

	# Depending on its age, the firmware only knows one of them
	crossystem dev_boot_altfw=1 > /dev/null 2>&1 || true
	crossystem dev_boot_legacy=1 > /dev/null 2>&1 || true
	if [ "$(crossystem dev_boot_altfw 2> /dev/null)" != 1 ] &&
	   [ "$(crossystem dev_boot_legacy 2> /dev/null)" != 1 ]; then
		die "The payload is installed, but booting it couldn't be enabled (crossystem dev_boot_altfw=1)."
	fi
}

YES=0
RESTORE=0
IMAGE=
while [ $# -gt 0 ]; do
	case "$1" in
	-h|--help) usage; exit 0;;
	-y) YES=1;;
	--restore) RESTORE=1;;
	-*) usage >&2; exit 1;;
	*) [ -z "$IMAGE" ] || { usage >&2; exit 1; }; IMAGE=$1;;
	esac
	shift
done

if [ -z "$IMAGE" ]; then
	[ $RESTORE -eq 0 ] || { usage >&2; exit 1; }
	IMAGE=$(cd "$(dirname "$0")" && pwd)/$DEFAULT_IMAGE
fi

[ "$(id -u)" -eq 0 ] || die "Run this as root: sudo bash $0"
command -v "${FLASHROM[0]}" > /dev/null || die "${FLASHROM[0]} not found."
[ -f "$IMAGE" ] || die "$IMAGE not found."
if command -v crossystem > /dev/null && [ "$(crossystem devsw_boot 2> /dev/null)" = 0 ]; then
	die "Developer mode is disabled. The payload can only be booted in developer mode."
fi

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

echo "Checking the device..."
find_region
if [ $RESTORE -eq 1 ]; then
	[ "$(stat -c %s "$IMAGE")" -eq "$REGION_SIZE" ] ||
		die "$IMAGE isn't a backup of this device, its size doesn't match."
else
	check_checksum "$IMAGE"
	check_image "$IMAGE"
fi

read_region "$REGION" "$TMP/old" || { cat "$TMP/log" >&2; die "Can't read ${REGION}."; }
[ "$(stat -c %s "$TMP/old")" -eq "$REGION_SIZE" ] || die "Can't read ${REGION}, its size doesn't match."

if [ "$(checksum "$TMP/old")" = "$(checksum "$IMAGE")" ]; then
	echo "$IMAGE is installed already."
	[ $RESTORE -eq 1 ] || enable_altfw
	exit 0
fi

BACKUP=$(dirname "$IMAGE")/rw_legacy-backup-$(date +%Y%m%d-%H%M%S).bin
cp "$TMP/old" "$BACKUP"
sync
[ "$(checksum "$BACKUP")" = "$(checksum "$TMP/old")" ] || die "Can't save the backup to $BACKUP."
echo "Saved the current content to $BACKUP"

printf 'About to write %s to %s (0x%x-0x%x).\n' "$IMAGE" "$REGION" \
	"$REGION_OFFSET" $((REGION_OFFSET + REGION_SIZE - 1))
if [ $YES -eq 0 ]; then
	read -rp "Continue? [y/N] " REPLY
	[[ $REPLY = [yY] ]] || die "Aborted, nothing has been written."
fi

echo "Writing, don't turn off the device..."
WRITTEN=1
"${FLASHROM[@]}" --fmap -i "$REGION:$IMAGE" -N -w "$TMP/full" > "$TMP/log" 2>&1 || WRITTEN=0
if [ $WRITTEN -eq 0 ] || ! read_region "$REGION" "$TMP/new" ||
   [ "$(checksum "$TMP/new")" != "$(checksum "$IMAGE")" ]; then
	cat "$TMP/log" >&2
	die "Writing failed. ChromeOS isn't affected. To undo this, run:
  sudo bash $0 --restore $BACKUP"
fi

if [ $RESTORE -eq 1 ]; then
	echo "Done, the backup has been restored."
	exit 0
fi

enable_altfw
cat <<-DONE

	Done. To boot it, restart the device and press Ctrl+L at the developer mode
	screen. Select "edk2" if there's a list.

	To undo this, run:
	  sudo bash $0 --restore $BACKUP
DONE
