#!/usr/bin/env bash
#

set -e

# Optional: ./build-rwl_payload.sh cml
# CML/hatch stock ChromeOS leaves FADT PmTmrBlk at 0; enable CpuTimerLib for
# that family only. Default shared RWL keeps AcpiTimerLib (KBL/APL safe).
VARIANT="${1:-}"
OUT_FD=./rwl_payload.fd
EXTRA_PARAMS=""
case "$VARIANT" in
"" )
	;;
cml)
	EXTRA_PARAMS=" -D CPU_TIMER_LIB_ENABLE=TRUE"
	OUT_FD=./rwl_payload_cml.fd
	;;
*)
	echo "Usage: $0 [cml]" >&2
	exit 1
	;;
esac

rm -rf ./build || true
rm -f .config || true
# After wiping build/, recreate dirs before kconfig host tools compile
mkdir -p build/util/kconfig
cat > .config << EOF
CONFIG_BOARD_EMULATION_QEMU_X86_Q35=y
# CONFIG_VPD is not set
CONFIG_EDK2_TAG_OR_REV="origin/uefipayload_rwl_2609"
CONFIG_EDK2_PATCHES="payloads/external/edk2/patches/orientation payloads/external/edk2/patches/rwl"
CONFIG_EDK2_DISABLE_TPM=y
# CONFIG_SMMSTORE is not set
# CONFIG_EDK2_HAVE_EFI_SHELL is not set
# CONFIG_EDK2_PRIORITIZE_INTERNAL is not set
# CONFIG_EDK2_DEBUG is not set
# CONFIG_EDK2_SERIAL_SUPPORT is not set
CONFIG_EDK2_CUSTOM_BUILD_PARAMS="-DPS2_MOUSE_ENABLE=FALSE${EXTRA_PARAMS}"
EOF

make olddefconfig
if ! make -j"$(nproc)"; then
        echo -e "Error building RWL payload"
        exit 1
fi
cp ./build/UEFIPAYLOAD.fd "$OUT_FD"
ls -la "$OUT_FD"
file "$OUT_FD"

# Stock firmware doesn't boot the payload itself, but looks for altfw/list in
# the CBFS found in the RW_LEGACY region. The CBFS master header contains the
# location of that region, so an image can only be used by boards with the same
# flash layout. Create the one for Jasper Lake (dedede), see install-rwl.sh.
if [ -z "$VARIANT" ]; then
	OUT_IMG=./rwl_altfw-jsl.bin
	CBFSTOOL=./build/util/cbfstool/cbfstool
	TMP=$(mktemp -d)
	trap 'rm -rf "$TMP"' EXIT

	./build/util/cbfstool/fmaptool src/mainboard/google/dedede/chromeos-dedede-16MiB.fmd "$TMP/fmap"
	# 0 is the default entry. The parser only stops at the empty line.
	printf '%s\n' '0;altfw/edk2;edk2;edk2 UEFI bootloader;' \
		'1;altfw/edk2;edk2;edk2 UEFI bootloader;' '' > "$TMP/list"

	"$CBFSTOOL" "$TMP/rom" create -M "$TMP/fmap" -r COREBOOT,RW_LEGACY
	# Stock firmware only supports LZMA
	"$CBFSTOOL" "$TMP/rom" add-payload -r RW_LEGACY -n altfw/edk2 -f "$OUT_FD" -c lzma
	"$CBFSTOOL" "$TMP/rom" add -r RW_LEGACY -n altfw/list -f "$TMP/list" -t raw
	# Has to be last, adding files clobbers the pointer to the header
	"$CBFSTOOL" "$TMP/rom" add-master-header -r RW_LEGACY
	"$CBFSTOOL" "$TMP/rom" read -r RW_LEGACY -f "$OUT_IMG"
	"$CBFSTOOL" "$OUT_IMG" print
fi
