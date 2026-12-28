#!/usr/bin/env bash
#

set -e

build_one() {
	local outfile="$1"
	local build_params="$2"
	local extra="${3-}"

	rm -rf ./build
	rm -f .config
	make clean
	cat > .config << EOF
CONFIG_BOARD_EMULATION_QEMU_X86_Q35=y
# CONFIG_VPD is not set
CONFIG_EDK2_TAG_OR_REV="origin/uefipayload_rwl_2612"
CONFIG_EDK2_PATCHES="payloads/external/edk2/patches/orientation payloads/external/edk2/patches/rwl"
CONFIG_EDK2_DISABLE_TPM=y
# CONFIG_SMMSTORE is not set
# CONFIG_EDK2_HAVE_EFI_SHELL is not set
# CONFIG_EDK2_PRIORITIZE_INTERNAL is not set
# CONFIG_EDK2_CBFS_ASSETS is not set
CONFIG_EDK2_CUSTOM_BUILD_PARAMS="${build_params}"
${extra}
EOF

	if ! make olddefconfig || ! make -j"$(nproc)"; then
		echo "Error building ${outfile}"
		exit 1
	fi
	cp ./build/UEFIPAYLOAD.fd "./${outfile}"
}

# Stock firmware doesn't boot the payload itself, but looks for altfw/list in
# the CBFS found in the RW_LEGACY region. The CBFS master header contains the
# location of that region, so an image can only be used by boards with the same
# flash layout. Has to be called before building another payload, since that
# deletes cbfstool.
create_altfw_image() {
	local payload="$1"
	local fmd="$2"
	local outfile="$3"
	local cbfstool=./build/util/cbfstool/cbfstool
	local tmp

	tmp=$(mktemp -d)
	./build/util/cbfstool/fmaptool "$fmd" "$tmp/fmap"
	# 0 is the default entry. The parser only stops at the empty line.
	printf '%s\n' '0;altfw/edk2;edk2;edk2 UEFI bootloader;' \
		'1;altfw/edk2;edk2;edk2 UEFI bootloader;' '' > "$tmp/list"

	"$cbfstool" "$tmp/rom" create -M "$tmp/fmap" -r COREBOOT,RW_LEGACY
	# Stock firmware only supports LZMA
	"$cbfstool" "$tmp/rom" add-payload -r RW_LEGACY -n altfw/edk2 -f "$payload" -c lzma
	"$cbfstool" "$tmp/rom" add -r RW_LEGACY -n altfw/list -f "$tmp/list" -t raw
	# Has to be last, adding files clobbers the pointer to the header
	"$cbfstool" "$tmp/rom" add-master-header -r RW_LEGACY
	"$cbfstool" "$tmp/rom" read -r RW_LEGACY -f "$outfile"
	"$cbfstool" "$outfile" print
	rm -rf "$tmp"
}

# standard payload
build_one rwl_payload.fd ""
# image for Jasper Lake (dedede), see install-rwl.sh
create_altfw_image rwl_payload.fd \
	src/mainboard/google/dedede/chromeos-dedede-16MiB.fmd rwl_altfw-jsl.bin
# CML-specific payload with CPU timer library enabled
build_one rwl_payload_cml.fd "-DCPU_TIMER_LIB_ENABLE=TRUE"
# StoneyRidge-specific payload with LVGL renderer disabled
build_one rwl_payload_str.fd "" \
	"# CONFIG_EDK2_USE_LVGL_RENDERER is not set"
