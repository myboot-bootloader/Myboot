//! `myboot bless` — the OS side of the transactional confirm protocol
//! (report §3.7). After the system has booted and is deemed healthy (run after
//! `boot-complete.target`), this marks the pending boot as confirmed so MyBoot
//! commits it instead of counting it as a failure. Mirrors `systemd-bless-boot good`.
//!
//! The pending `BootAttempt` marker is `"<confirmed>\t<entry>\t<attempt>\t<session>"`.
//! Only the flag is rewritten; everything after the first tab is kept. Before
//! blessing, the volatile `BootSession` (`"<entry>\t<session>"`, set by MyBoot
//! at handoff, gone after any reset) must match the marker. Otherwise this boot
//! did not come through MyBoot — e.g. the OS was started from the firmware menu —
//! and blessing would wrongly confirm an earlier, failed attempt.
use super::CmdResult;
use crate::efivars::{EfiVars, VENDOR_GUID};

const VAR: &str = "BootAttempt";
const SESSION_VAR: &str = "BootSession";

pub fn run(args: &[String]) -> CmdResult {
    run_with(&EfiVars::system(), args)
}

fn run_with(vars: &EfiVars, args: &[String]) -> CmdResult {
    if !vars.is_available() {
        return Err("efivarfs not available (need an EFI system and root)".into());
    }

    // Explicit `--entry <id>`: confirm that entry (it becomes last-good).
    if let Some(id) = flag_value(args, "--entry") {
        let marker = format!("1\t{id}");
        vars.write(VAR, VENDOR_GUID, marker.as_bytes())?;
        println!("blessed: {id}");
        return Ok(());
    }

    let marker = match vars.read(VAR, VENDOR_GUID)? {
        Some(bytes) => String::from_utf8(bytes).map_err(|_| "corrupt BootAttempt marker")?,
        None => {
            // Normal when MyBoot has never booted this machine (or the marker
            // was never armed): nothing to confirm, not a failure.
            println!("nothing to bless: no pending boot marker found");
            return Ok(());
        }
    };
    let (flag, tail) = marker.split_once('\t').ok_or("corrupt BootAttempt marker")?;
    let mut fields = tail.split('\t');
    let entry = fields.next().filter(|e| !e.is_empty()).ok_or("corrupt BootAttempt marker")?;
    let marker_session = fields.nth(1);

    if !args.iter().any(|a| a == "--force") {
        let session = match vars.read(SESSION_VAR, VENDOR_GUID)? {
            Some(bytes) => String::from_utf8(bytes).map_err(|_| "corrupt BootSession")?,
            None => {
                // Normal when the OS was started without MyBoot: not an error.
                println!("not blessing: this boot did not come through MyBoot (no BootSession)");
                return Ok(());
            }
        };
        let (s_entry, s_nonce) = session.split_once('\t').ok_or("corrupt BootSession")?;
        if s_entry != entry || Some(s_nonce) != marker_session {
            return Err(format!(
                "not blessing: BootSession ({s_entry} {s_nonce}) does not match the pending \
                 marker ({entry} {}); use --force to override",
                marker_session.unwrap_or("-")
            )
            .into());
        }
    }

    if flag == "1" {
        // Already confirmed: rewriting would only wear NVRAM.
        println!("already blessed: {entry}");
        return Ok(());
    }
    vars.write(VAR, VENDOR_GUID, format!("1\t{tail}").as_bytes())?;
    println!("blessed: {entry}");
    Ok(())
}

fn flag_value(args: &[String], flag: &str) -> Option<String> {
    let mut it = args.iter();
    while let Some(a) = it.next() {
        if a == flag {
            return it.next().cloned();
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    const E: &str = "nixos:gen23@vol0c550065d826754e";

    /// A fresh efivarfs-layout directory per test.
    fn tree(name: &str) -> (PathBuf, EfiVars) {
        let dir = std::env::temp_dir().join(format!("myboot-bless-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let vars = EfiVars::at(&dir);
        (dir, vars)
    }

    fn put(vars: &EfiVars, name: &str, payload: &str) {
        vars.write(name, VENDOR_GUID, payload.as_bytes()).unwrap();
    }

    fn get(vars: &EfiVars, name: &str) -> String {
        String::from_utf8(vars.read(name, VENDOR_GUID).unwrap().unwrap()).unwrap()
    }

    fn args(a: &[&str]) -> Vec<String> {
        a.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn blesses_only_the_flag_when_the_session_matches() {
        let (dir, v) = tree("ok");
        put(&v, VAR, &format!("0\t{E}\t2\t00000000000000ab"));
        put(&v, SESSION_VAR, &format!("{E}\t00000000000000ab"));
        run_with(&v, &[]).unwrap();
        assert_eq!(get(&v, VAR), format!("1\t{E}\t2\t00000000000000ab"));
        // The file keeps efivarfs's 4-byte NV|BS|RT attribute prefix.
        let raw = std::fs::read(dir.join(format!("{VAR}-{VENDOR_GUID}"))).unwrap();
        assert_eq!(&raw[..4], &7u32.to_le_bytes());
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn refuses_without_a_session_and_leaves_the_marker() {
        let (dir, v) = tree("nosession");
        put(&v, VAR, &format!("0\t{E}\t2\t00000000000000ab"));
        run_with(&v, &[]).expect("not an error: booted without MyBoot");
        assert_eq!(get(&v, VAR), format!("0\t{E}\t2\t00000000000000ab"));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn refuses_on_a_session_mismatch() {
        let (dir, v) = tree("mismatch");
        put(&v, VAR, &format!("0\t{E}\t2\t00000000000000ab"));
        put(&v, SESSION_VAR, &format!("{E}\t00000000000000cd"));
        assert!(run_with(&v, &[]).is_err());
        assert_eq!(get(&v, VAR), format!("0\t{E}\t2\t00000000000000ab"));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn force_skips_the_session_check() {
        let (dir, v) = tree("force");
        put(&v, VAR, &format!("0\t{E}\t1\t0000000000000001"));
        run_with(&v, &args(&["--force"])).unwrap();
        assert_eq!(get(&v, VAR), format!("1\t{E}\t1\t0000000000000001"));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn already_blessed_marker_is_not_rewritten() {
        let (dir, v) = tree("again");
        put(&v, VAR, &format!("1\t{E}\t1\t0000000000000001"));
        put(&v, SESSION_VAR, &format!("{E}\t0000000000000001"));
        let path = dir.join(format!("{VAR}-{VENDOR_GUID}"));
        let before = std::fs::metadata(&path).unwrap().modified().unwrap();
        std::thread::sleep(std::time::Duration::from_millis(20));
        run_with(&v, &[]).unwrap();
        assert_eq!(std::fs::metadata(&path).unwrap().modified().unwrap(), before);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn explicit_entry_is_confirmed_directly() {
        let (dir, v) = tree("entry");
        run_with(&v, &args(&["--entry", E])).unwrap();
        assert_eq!(get(&v, VAR), format!("1\t{E}"));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn missing_marker_is_not_an_error() {
        // Booted without MyBoot ever arming a marker: the unit must not fail.
        let (dir, v) = tree("nomarker");
        run_with(&v, &[]).unwrap();
        assert_eq!(v.read(VAR, VENDOR_GUID).unwrap(), None, "nothing written");
        std::fs::remove_dir_all(dir).unwrap();
    }
}
