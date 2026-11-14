//! embassy-boot bootloader for the JetKVM DC Power Extension.
//!
//! Owns the power-loss-safe firmware swap: the application stages a new image
//! in the DFU partition and marks it; on the next boot this bootloader swaps
//! DFU into ACTIVE page by page, tracking progress in BOOTLOADER_STATE so an
//! interrupted swap resumes on the following boot. If the new application
//! resets for any reason (crash, hang caught by the watchdog, power loss)
//! before confirming itself (`mark_booted`), the swap is reverted - a broken
//! update rolls back automatically.
//!
//! This bootloader is installed once and never rewritten by updates.

#![no_std]
#![no_main]

use core::cell::RefCell;

use common::{Flash, WATCHDOG_TIMEOUT, prestart_xosc};
use cortex_m_rt::{entry, exception};
use embassy_boot_rp::*;
use embassy_sync::blocking_mutex::Mutex;
use embassy_sync::blocking_mutex::raw::NoopRawMutex;

#[entry]
fn main() -> ! {
    prestart_xosc();

    let p = embassy_rp::init(Default::default());

    // The watchdog stays armed across the jump into the application: an app
    // that never feeds it (hung, or too broken to reach its main loop) resets
    // the chip, and an unconfirmed update is then reverted by the swap logic.
    // The flash driver feeds it during its own erase/program operations.
    let mut watchdog = embassy_rp::watchdog::Watchdog::new(p.WATCHDOG);
    watchdog.start(WATCHDOG_TIMEOUT);
    let flash: Mutex<NoopRawMutex, _> = Mutex::new(RefCell::new(Flash::new()));

    let config = BootLoaderConfig::from_linkerfile_blocking(&flash, &flash, &flash);
    let active_offset = config.active.offset();
    let bl: BootLoader = BootLoader::prepare(config);

    unsafe { bl.load(embassy_rp::flash::FLASH_BASE as u32 + active_offset) }
}

#[unsafe(no_mangle)]
#[cfg_attr(target_os = "none", unsafe(link_section = ".HardFault.user"))]
unsafe extern "C" fn HardFault() {
    cortex_m::peripheral::SCB::sys_reset();
}

#[exception]
unsafe fn DefaultHandler(_: i16) -> ! {
    cortex_m::peripheral::SCB::sys_reset();
}

#[panic_handler]
fn panic(_info: &core::panic::PanicInfo) -> ! {
    cortex_m::peripheral::SCB::sys_reset();
}
