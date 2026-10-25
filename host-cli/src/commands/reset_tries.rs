//! `myboot reset-tries` — clear MyBoot's list of exhausted entries
//! (`BootExhausted`), so every entry may be chosen automatically again. The
//! manual escape hatch when an OS's confirm agent broke and its entries were
//! exhausted; `[transaction] confirm = false` stops counting altogether.
use super::CmdResult;
use crate::efivars::{EfiVars, VENDOR_GUID};

const VAR: &str = "BootExhausted";

pub fn run() -> CmdResult {
    run_with(&EfiVars::system())
}

fn run_with(vars: &EfiVars) -> CmdResult {
    if !vars.is_available() {
        return Err("efivarfs not available (need an EFI system and root)".into());
    }
    if vars.delete(VAR, VENDOR_GUID)? {
        println!("cleared exhausted entries");
    } else {
        println!("no exhausted entries");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn deletes_the_list_and_is_idempotent() {
        let dir = std::env::temp_dir().join(format!("myboot-reset-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let v = EfiVars::at(&dir);
        v.write(VAR, VENDOR_GUID, b"nixos:gen23@vol1").unwrap();
        run_with(&v).unwrap();
        assert_eq!(v.read(VAR, VENDOR_GUID).unwrap(), None);
        run_with(&v).unwrap(); // already absent: still Ok
        std::fs::remove_dir_all(dir).unwrap();
    }
}
