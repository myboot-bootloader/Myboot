//! UEFI boot-services watchdog. One job: disarm/arm it. The UEFI spec has the
//! firmware boot manager arm a 5-minute watchdog before starting a boot option
//! (MyBoot is one), disable it when control returns to the boot manager, and
//! ExitBootServices disables it. So it guards a loader's pre-EBS phase only.
use uefi::boot;

/// uefi 0.33 `set_watchdog_timer` docs: codes 0..=0xFFFF are reserved for
/// firmware; higher values are free for applications.
const MYBOOT_WATCHDOG_CODE: u64 = 0x1_0000;

/// Stop the firmware's timer while MyBoot waits for the user. Without this an
/// idle menu resets the machine after 5 minutes (reproduced on OVMF).
pub fn disarm() {
    if let Err(e) = boot::set_watchdog_timer(0, MYBOOT_WATCHDOG_CODE, None) {
        log::info!("myboot: watchdog disarm unsupported ({:?})", e.status());
    }
}

/// Give the chosen loader `seconds` before a reset, as firmware would give a
/// boot option it started itself. 0 leaves the watchdog disarmed.
pub fn arm(seconds: u32) {
    if seconds == 0 {
        return;
    }
    if let Err(e) = boot::set_watchdog_timer(seconds as usize, MYBOOT_WATCHDOG_CODE, None) {
        log::info!("myboot: watchdog arm unsupported ({:?})", e.status());
    }
}
