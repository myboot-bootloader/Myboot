//! The cooperative boot-result marker (report §3.7). MyBoot follows the pattern
//! established by the systemd Boot Loader Interface / `systemd-bless-boot`: the
//! loader records which entry it is trying and how many attempts remain; the
//! booted OS, once healthy, "blesses" the boot as good. On the next boot MyBoot
//! reads the marker to decide commit vs rollback.
//!
//! This module owns ONLY the encode/decode of that marker in the vendor variable
//! namespace (SRP). The engine wires it to the transaction; the OS-side blessing
//! is done by the host CLI (`myboot bless`) or a small OS unit.
extern crate alloc;
use alloc::string::String;
use alloc::vec::Vec;
use graph::EntryId;
use ports::{IoError, IoResult, VarNamespace, VarStore};

/// Vendor variable holding the in-flight boot marker.
pub const VAR_BOOT_ATTEMPT: &str = "BootAttempt";

/// The marker persisted across the handoff. Encoded as
/// `"<confirmed>\t<entry-id>\t<attempt>\t<session-hex>"` — tiny and greppable.
/// The two trailing fields are optional on decode, so a marker written by an
/// older MyBoot (`"<confirmed>\t<entry-id>"`) still decodes, as attempt 1 /
/// session 0. An older `myboot bless` keeps the tail, because it rewrites only
/// the flag in front of the first tab.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Marker {
    pub entry: EntryId,
    pub confirmed: bool,
    /// Consecutive unconfirmed attempts of `entry`, including this one (>= 1).
    pub attempt: u8,
    /// Per-boot nonce, also published in the volatile `BootSession` variable,
    /// so the OS-side agent can tell that this boot really came through MyBoot.
    pub session: u64,
}

impl Marker {
    pub fn attempting(entry: EntryId, attempt: u8, session: u64) -> Self {
        Marker {
            entry,
            confirmed: false,
            attempt: attempt.max(1),
            session,
        }
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut s = String::new();
        s.push(if self.confirmed { '1' } else { '0' });
        s.push('\t');
        s.push_str(self.entry.as_str());
        s.push_str(&alloc::format!("\t{}\t{:016x}", self.attempt, self.session));
        s.into_bytes()
    }

    /// Total decode: malformed markers are treated as absent (Err::Corrupt).
    pub fn decode(bytes: &[u8]) -> Result<Marker, IoError> {
        let s = core::str::from_utf8(bytes).map_err(|_| IoError::Corrupt)?;
        let mut parts = s.split('\t');
        let flag = parts.next().ok_or(IoError::Corrupt)?;
        let id = parts
            .next()
            .filter(|i| !i.is_empty())
            .ok_or(IoError::Corrupt)?;
        let attempt = match parts.next() {
            Some(a) => a.parse::<u8>().map_err(|_| IoError::Corrupt)?.max(1),
            None => 1,
        };
        let session = match parts.next() {
            Some(h) => u64::from_str_radix(h, 16).map_err(|_| IoError::Corrupt)?,
            None => 0,
        };
        if parts.next().is_some() {
            return Err(IoError::Corrupt);
        }
        Ok(Marker {
            entry: EntryId::from_raw(id),
            confirmed: flag == "1",
            attempt,
            session,
        })
    }
}

/// Write the "attempting <entry>" marker before handoff (called at Stage).
/// This is the ONE non-volatile write MyBoot makes on an ordinary boot.
pub fn arm<V: VarStore>(vars: &mut V, entry: &EntryId, attempt: u8, session: u64) -> IoResult<()> {
    let m = Marker::attempting(entry.clone(), attempt, session);
    vars.set(VarNamespace::Vendor, VAR_BOOT_ATTEMPT, &m.encode())
}

/// Attempt number for `chosen`: consecutive if the previous boot attempted the
/// same entry and it never confirmed, otherwise a fresh first attempt.
pub fn next_attempt(prev: Option<&Marker>, chosen: &EntryId) -> u8 {
    match prev {
        Some(m) if !m.confirmed && &m.entry == chosen => m.attempt.saturating_add(1),
        _ => 1,
    }
}

/// Read the marker at the start of the next boot to decide commit vs rollback.
/// Returns None if there is no marker (a clean boot).
pub fn read<V: VarStore>(vars: &V) -> IoResult<Option<Marker>> {
    match vars.get(VarNamespace::Vendor, VAR_BOOT_ATTEMPT) {
        Ok(bytes) => Marker::decode(&bytes).map(Some),
        Err(IoError::NotFound) => Ok(None),
        Err(e) => Err(e),
    }
}

/// Clear the marker after it has been acted upon (commit or rollback complete).
pub fn clear<V: VarStore>(vars: &mut V) -> IoResult<()> {
    vars.delete(VarNamespace::Vendor, VAR_BOOT_ATTEMPT)
}

#[cfg(test)]
mod tests {
    use super::*;
    use graph::{EntryId, EntryRole, OsKind};
    use ports::mock::MockVarStore;

    fn id() -> EntryId {
        EntryId::derive(OsKind::NixOs, &EntryRole::Generation(128), None)
    }

    #[test]
    fn arm_read_clear_cycle() {
        let mut vs = MockVarStore::new();
        assert_eq!(read(&vs).unwrap(), None);
        arm(&mut vs, &id(), 1, 0xabc).unwrap();
        let m = read(&vs).unwrap().unwrap();
        assert_eq!(m.entry, id());
        assert!(!m.confirmed, "freshly armed marker is unconfirmed");
        assert_eq!((m.attempt, m.session), (1, 0xabc));
        clear(&mut vs).unwrap();
        assert_eq!(read(&vs).unwrap(), None);
    }

    #[test]
    fn marker_roundtrips_and_decode_is_total() {
        let m = Marker {
            entry: id(),
            confirmed: true,
            attempt: 3,
            session: u64::MAX,
        };
        assert_eq!(Marker::decode(&m.encode()).unwrap(), m);
        assert!(Marker::decode(b"no-tab-here").is_err());
        assert!(Marker::decode(&[0xFF, 0xFE]).is_err()); // invalid utf8
        assert!(Marker::decode(b"0\t").is_err(), "empty entry id");
        assert!(Marker::decode(b"0\tid\tx").is_err(), "non-numeric attempt");
        assert!(Marker::decode(b"0\tid\t1\tzz").is_err(), "non-hex session");
        assert!(
            Marker::decode(b"0\tid\t1\t0\textra").is_err(),
            "too many fields"
        );
    }

    #[test]
    fn legacy_two_field_marker_still_decodes() {
        // Written by MyBoot builds before marker v2.
        let m = Marker::decode(b"0\tnixos:gen128").unwrap();
        assert_eq!(m.entry.as_str(), "nixos:gen128");
        assert!(!m.confirmed);
        assert_eq!((m.attempt, m.session), (1, 0));
    }

    #[test]
    fn old_bless_rewrite_keeps_attempt_and_session() {
        // host-cli's bless (before R7) rewrites "1\t" + everything after the
        // first tab. That must keep the v2 tail intact.
        let armed = Marker::attempting(id(), 2, 0x1234).encode();
        let s = core::str::from_utf8(&armed).unwrap();
        let blessed = alloc::format!("1\t{}", s.splitn(2, '\t').nth(1).unwrap());
        let m = Marker::decode(blessed.as_bytes()).unwrap();
        assert!(m.confirmed);
        assert_eq!((m.attempt, m.session), (2, 0x1234));
    }

    #[test]
    fn next_attempt_counts_only_the_same_unconfirmed_entry() {
        let other = EntryId::derive(OsKind::NixOs, &EntryRole::Generation(127), None);
        let pending = Marker::attempting(id(), 2, 1);
        assert_eq!(next_attempt(None, &id()), 1);
        assert_eq!(next_attempt(Some(&pending), &id()), 3);
        assert_eq!(
            next_attempt(Some(&pending), &other),
            1,
            "different entry starts over"
        );
        let mut confirmed = pending.clone();
        confirmed.confirmed = true;
        assert_eq!(next_attempt(Some(&confirmed), &id()), 1, "confirmed resets");
        let maxed = Marker::attempting(id(), u8::MAX, 1);
        assert_eq!(next_attempt(Some(&maxed), &id()), u8::MAX, "saturates");
    }
}
