//! Minimal efivarfs access (report §3.10.3). Reads/writes UEFI variables via
//! `/sys/firmware/efi/efivars/<Name>-<GUID>`. The first 4 bytes of each file are
//! the attribute word; the payload follows. This is exactly the layout the Linux
//! kernel exposes and `efibootmgr` uses.
//!
//! Linux creates non-standard variables (MyBoot's vendor GUID) IMMUTABLE, so
//! rewriting or deleting one fails with EPERM until the flag is cleared; the
//! kernel's efivarfs documentation says `chattr -i` works. That is done here,
//! through the `chattr` tool, so this crate needs no `unsafe` and no dependency.
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

pub const GLOBAL_GUID: &str = "8be4df61-93ca-11d2-aa0d-00e098032b8c";
pub const VENDOR_GUID: &str = "6f4e0b2a-1c3d-4e5f-9a8b-0c1d2e3f4a5b";

const EFIVARS: &str = "/sys/firmware/efi/efivars";
/// Overrides the efivarfs root (tests, or a non-standard mount point).
pub const ROOT_ENV: &str = "MYBOOT_EFIVARS";

/// An efivarfs tree rooted at `root`.
pub struct EfiVars {
    root: PathBuf,
}

impl EfiVars {
    /// The system's efivarfs, or `$MYBOOT_EFIVARS` when set.
    pub fn system() -> Self {
        let root = std::env::var_os(ROOT_ENV).map(PathBuf::from).unwrap_or_else(|| PathBuf::from(EFIVARS));
        EfiVars { root }
    }

    /// An efivarfs-layout tree at an explicit path.
    #[cfg(test)]
    pub fn at(root: &Path) -> Self {
        EfiVars { root: root.to_path_buf() }
    }

    fn path(&self, name: &str, guid: &str) -> PathBuf {
        self.root.join(format!("{name}-{guid}"))
    }

    pub fn is_available(&self) -> bool {
        self.root.is_dir()
    }

    /// Read a variable's payload (attribute word stripped). None if it is absent.
    pub fn read(&self, name: &str, guid: &str) -> io::Result<Option<Vec<u8>>> {
        let p = self.path(name, guid);
        if !p.exists() {
            return Ok(None);
        }
        let mut f = std::fs::File::open(&p)?;
        let mut buf = Vec::new();
        f.read_to_end(&mut buf)?;
        // Strip the 4-byte attributes prefix.
        Ok(Some(if buf.len() >= 4 { buf[4..].to_vec() } else { Vec::new() }))
    }

    /// Write a variable payload with standard NV+BS+RT attributes.
    pub fn write(&self, name: &str, guid: &str, payload: &[u8]) -> io::Result<()> {
        // NON_VOLATILE | BOOTSERVICE_ACCESS | RUNTIME_ACCESS = 0x7
        let attrs: u32 = 0x0000_0007;
        let mut data = Vec::with_capacity(4 + payload.len());
        data.extend_from_slice(&attrs.to_le_bytes());
        data.extend_from_slice(payload);
        let p = self.path(name, guid);
        if p.exists() {
            clear_immutable(&p);
        }
        // Callers must run as root. Open with create+truncate, which efivarfs
        // handles specially.
        let mut f = std::fs::OpenOptions::new().write(true).create(true).truncate(true).open(&p)?;
        f.write_all(&data)
    }

    /// Delete a variable. Ok(false) if it was already absent.
    pub fn delete(&self, name: &str, guid: &str) -> io::Result<bool> {
        let p = self.path(name, guid);
        if !p.exists() {
            return Ok(false);
        }
        clear_immutable(&p);
        std::fs::remove_file(&p)?;
        Ok(true)
    }
}

/// Best effort `chattr -i`. If it is unavailable or fails, the following write
/// or delete reports the real error (EPERM on an immutable efivarfs file).
fn clear_immutable(p: &Path) {
    let _ = Command::new("chattr")
        .arg("-i")
        .arg(p)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
}

/// Read from the system efivarfs (see [`EfiVars::read`]).
pub fn read(name: &str, guid: &str) -> io::Result<Option<Vec<u8>>> {
    EfiVars::system().read(name, guid)
}

pub fn is_available() -> bool {
    EfiVars::system().is_available()
}
