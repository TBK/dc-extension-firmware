#!/bin/sh
# Update the DC extension firmware over its UART - no BOOTSEL button needed.
#
# The JetKVM app has its own updater (the extension dialog); this script is
# the manual fallback. It runs ON the JetKVM (busybox sh). The vendor app must
# not be holding the serial port while this runs; stop it first (it is
# restarted by init on reboot, or resume it with kill -CONT):
#
#   for p in $(pgrep jetkvm_app); do kill -STOP $p; done
#   ./uart-fw-update.sh firmware.bin <crc32>
#   for p in $(pgrep jetkvm_app); do kill -CONT $p; done
#
# Keep the stop short: the app also feeds the JetKVM's own watchdog, which
# reboots the JetKVM after about 100 s. A maximum-size image takes about 25 s
# to send, plus up to 60 s waiting for the device to come back.
#
# <crc32> is the decimal zlib CRC-32 of the image, computed on the host:
#   python3 -c "import sys,zlib;print(zlib.crc32(open(sys.argv[1],'rb').read()))" firmware.bin
#
# The image is the application-only wire binary produced by package.sh
# (jetkvm-dc-extension.bin, CRC in the .crc32 sidecar), NOT the UF2.
#
# Protocol (see src/fw_update.rs): FW_UPDATE -> OK -> len(LE32) -> RECV ->
# 4 KiB chunks each ACKed -> crc(LE32) -> CRCOK + FLASH -> device reboots and
# its bootloader installs the image -> VERSION -> EXTVER. That last exchange
# matters: the new firmware only confirms itself on the first command it
# receives, and is rolled back if it resets before then.

set -eu

IMG=$1
CRC=$2
TTY=${3:-/dev/ttyS3}

LEN=$(wc -c < "$IMG")
[ "$LEN" -gt 0 ] || { echo "empty image" >&2; exit 1; }

stty -F "$TTY" 115200 raw -echo
exec 3<"$TTY" 4>"$TTY"

# Wait up to $2 seconds (default 10) for a line containing $1, leaving it in
# $line; die on ERR. Interleaved telemetry lines are skipped. Bounded by
# time, not line count, so the deadline doesn't depend on how much telemetry
# arrives meanwhile.
# Returns 1 on timeout. Sets the globals end, left and line - callers keep
# their own deadlines in other names.
await_line() {
    end=$(($(date +%s) + ${2:-10}))
    while left=$((end - $(date +%s))); [ "$left" -gt 0 ]; do
        read -r -t "$left" line <&3 || break
        case "$line" in
            *"$1"*) return 0 ;;
            *ERR*) echo "device error: $line" >&2; exit 1 ;;
        esac
    done
    return 1
}

# Like await_line, but a timeout fails the transfer. The device aborts
# cleanly on its side when the stream stops.
wait_for() {
    await_line "$@" || { echo "timeout waiting for $1" >&2; exit 1; }
}

# Write a u32 as 4 little-endian raw bytes.
le32() {
    v=$1
    # shellcheck disable=SC2059
    printf "$(printf '\\%03o\\%03o\\%03o\\%03o' \
        $((v & 255)) $(((v >> 8) & 255)) $(((v >> 16) & 255)) $(((v >> 24) & 255)))"
}

echo "requesting update (image: $LEN bytes)"
printf 'FW_UPDATE\n' >&4
wait_for OK
le32 "$LEN" >&4
wait_for RECV

off=0
while [ "$off" -lt "$LEN" ]; do
    dd if="$IMG" bs=4096 skip=$((off / 4096)) count=1 2>/dev/null >&4
    wait_for ACK
    off=$((off + 4096))
    [ "$off" -le "$LEN" ] || off=$LEN
    printf '\r%d/%d' "$off" "$LEN" >&2
done
printf '\n' >&2

le32 "$CRC" >&4
wait_for CRCOK
wait_for FLASH
echo "update verified and applied - device is rebooting into the new firmware"

# The bootloader now swaps the image in (the whole partition, page by page)
# and ignores the UART meanwhile. Ask for the version until the new firmware
# answers; that first command is also what confirms it.
echo "waiting for the device to come back"
give_up_at=$(($(date +%s) + 60))
until await_line EXTVER 2; do
    [ "$(date +%s)" -lt "$give_up_at" ] || {
        echo "device did not answer VERSION within 60 s. If the new firmware" >&2
        echo "is running, it is not confirmed yet: it reverts to the previous" >&2
        echo "image on its next reset unless it receives a command first." >&2
        exit 1
    }
    printf '\nVERSION\n' >&4
done
# A new image that crashed before answering has already been rolled back,
# in which case this is the previous version.
echo "device reports: $line"
