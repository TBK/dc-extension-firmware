#!/bin/sh
# Build and package the firmware.
#
# Usage: ./package.sh [debug|release]   (default: release)
# The profile applies to the application; the bootloader is always built
# release (it must stay small and has no debug logging).
#
# Produces:
#
#   jetkvm-dc-combined.uf2      - bootloader + application in one image, for
#                                 the one-time install of the embassy-boot
#                                 layout (BOOTSEL: `sudo picotool load -v -x`,
#                                 always with -v; or send dcfw-combined.bin
#                                 through the pre-bootloader 0.2.x FW_UPDATE,
#                                 which writes it verbatim at flash offset 0).
#
#   jetkvm-dc-extension.bin     - application-only wire image for regular
#                                 UART updates (tools/uart-fw-update.sh).
#                                 Written to the DFU partition and swapped in
#                                 by the bootloader, power-loss-safe, with
#                                 automatic revert if the new image fails to
#                                 confirm. CRC-32 (zlib) in the .crc32 sidecar.
#
# Flash layout: read from bootloader/memory.x, and checked against memory.x
# so the two linker scripts can't drift apart. The gap between the bootloader
# and the application (ACTIVE) is padded with 0xFF; that includes the
# BOOTLOADER_STATE sector, whose erased state means "boot normally".
set -eu
cd "$(dirname "$0")"

PROFILE=${1:-release}

case "$PROFILE" in
    release)
        cargo build --release
        APP_ELF=target/thumbv6m-none-eabi/release/jetkvm-dc-extension
        ;;
    debug)
        cargo build
        APP_ELF=target/thumbv6m-none-eabi/debug/jetkvm-dc-extension
        ;;
    *)
        echo "usage: $0 [debug|release]" >&2
        exit 1
        ;;
esac

(cd bootloader && cargo build --release)

rust-objcopy -O binary bootloader/target/thumbv6m-none-eabi/release/jetkvm-dc-bootloader bootloader.bin
rust-objcopy -O binary "$APP_ELF" jetkvm-dc-extension.bin

python3 - <<'EOF'
import re, sys, zlib

def regions(path):
    """MEMORY regions of a linker script as {name: (origin, length)}."""
    def size(expr):
        total = 0
        for sign, num, unit in re.findall(
                r'([+-]?)\s*(0x[0-9a-fA-F]+|\d+)\s*([KM]?)', expr):
            v = int(num, 0) * {'': 1, 'K': 1024, 'M': 1024 * 1024}[unit]
            total += -v if sign == '-' else v
        return total
    return {name: (int(org, 0), size(length)) for name, org, length in re.findall(
        r'^\s*(\w+)\s*:\s*ORIGIN\s*=\s*(0x[0-9a-fA-F]+)\s*,\s*LENGTH\s*=\s*([^\n]+)',
        open(path).read(), re.M)}

bl_mem, app_mem = regions('bootloader/memory.x'), regions('memory.x')
def check(app_name, bl_name):
    if app_mem[app_name] != bl_mem[bl_name]:
        fmt = lambda r: f"ORIGIN=0x{r[0]:x} LENGTH=0x{r[1]:x}"
        sys.exit(f"layout drift: memory.x {app_name} {fmt(app_mem[app_name])} != "
                 f"bootloader/memory.x {bl_name} {fmt(bl_mem[bl_name])}")
check('BOOT2', 'BOOT2')
check('BOOTLOADER_STATE', 'BOOTLOADER_STATE')
check('FLASH', 'ACTIVE')  # the application's FLASH is the ACTIVE partition
check('DFU', 'DFU')

base = bl_mem['BOOT2'][0]
state_offset = bl_mem['BOOTLOADER_STATE'][0] - base
app_offset = bl_mem['ACTIVE'][0] - base
active_size = bl_mem['ACTIVE'][1]

bl = open('bootloader.bin', 'rb').read()
app = open('jetkvm-dc-extension.bin', 'rb').read()
assert len(bl) <= state_offset, f"bootloader overlaps its state sector: {len(bl)} > {state_offset}"
assert len(app) <= active_size, f"application exceeds ACTIVE partition: {len(app)} > {active_size}"
# Tail-pad: BOOTSEL flashing has proven unreliable in the final pages of an
# image on some units (observed on both extension boards), and .data -
# carrying the RAM-resident flash routines - sits at the image tail. One
# padding sector keeps it out of the risky last pages.
combined = bl + b'\xff' * (app_offset - len(bl)) + app + b'\xff' * 4096
open('dcfw-combined.bin', 'wb').write(combined)
crc = zlib.crc32(app)
open('jetkvm-dc-extension.bin.crc32', 'w').write(f"{crc}\n")
print(f"bootloader {len(bl)} B + app {len(app)} B -> combined {len(combined)} B")
print(f"app wire image CRC32 (for uart-fw-update.sh): {crc}")
print(f"combined wire image CRC32 (for 0.2.x migration): {zlib.crc32(combined)}")
EOF

python3 tools/bin2uf2.py dcfw-combined.bin jetkvm-dc-combined.uf2
