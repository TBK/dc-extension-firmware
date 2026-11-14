//! Board support shared by the JetKVM DC extension application and its
//! bootloader.
//!
//! Both run on the same board and drive the same flash chip, crystal and
//! watchdog, so the workarounds and constants for them live here once instead
//! of being copied into each crate.

#![no_std]

pub mod direct_flash;

use embassy_time::Duration;

/// Address envelope the flash driver enforces: the full 2 MiB part (the
/// settings sector at 0x80000 and the DFU partition at 0x100000 both live
/// within it).
pub const FLASH_SIZE: u32 = 2 * 1024 * 1024;

/// The flash driver, bounded to [`FLASH_SIZE`].
pub type Flash = direct_flash::DirectFlash<FLASH_SIZE>;

/// Hardware watchdog timeout. The bootloader arms the watchdog, the flash
/// driver feeds it on every erase/program, and the application's main loop
/// takes it over.
pub const WATCHDOG_TIMEOUT: Duration = Duration::from_secs(8);

// The RP2040 watchdog counts down a 24-bit LOAD value twice per microsecond
// (erratum RP2040-E1), so this is the longest timeout it can hold. embassy-rp's
// `Watchdog::feed` panics past it; check it at compile time instead.
const _: () = assert!(WATCHDOG_TIMEOUT.as_micros() <= 0xFF_FFFF / 2);

/// Start the crystal oscillator using the pico-SDK's exact sequence, before
/// embassy's clock init runs.
///
/// embassy's `start_xosc` writes FREQ_RANGE and ENABLE to XOSC.CTRL in a single
/// register write; on this board's crystal that sequence fails to start the
/// oscillator on a cold power-on, hanging clock init at the PLL lock. The
/// pico-SDK writes FREQ_RANGE first, then ENABLE separately, which starts it
/// reliably, so embassy finds an already-stable crystal. Re-writing CTRL on a
/// running XOSC has no effect, so this is safe on warm boots too, and when the
/// application runs it again after the bootloader.
pub fn prestart_xosc() {
    const XOSC_CTRL: *mut u32 = 0x4002_4000 as *mut u32;
    const XOSC_STATUS: *const u32 = 0x4002_4004 as *const u32;
    const XOSC_STARTUP: *mut u32 = 0x4002_400c as *mut u32;
    const FREQ_RANGE_1_15MHZ: u32 = 0xaa0;
    const ENABLE: u32 = 0xfab << 12;
    const STABLE: u32 = 1 << 31;
    // ~128 ms at 12 MHz - 2x the C firmware's 64x multiplier, ample for a slow
    // crystal. delay = ((12000 * 128) + 128) / 256.
    const STARTUP_DELAY: u32 = 6000;
    unsafe {
        core::ptr::write_volatile(XOSC_CTRL, FREQ_RANGE_1_15MHZ); // freq range first
        core::ptr::write_volatile(XOSC_STARTUP, STARTUP_DELAY);
        core::ptr::write_volatile(XOSC_CTRL, FREQ_RANGE_1_15MHZ | ENABLE); // then enable
        while core::ptr::read_volatile(XOSC_STATUS) & STABLE == 0 {
            core::hint::spin_loop();
        }
    }
}
