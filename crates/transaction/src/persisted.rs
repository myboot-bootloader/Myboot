//! NVRAM I/O for cross-boot reconciliation. One job: read the state `reconcile`
//! needs, apply the writes it returns, and publish the per-boot session. Pure
//! over the `VarStore` port, so whole boot cycles are host-tested with the mock.
extern crate alloc;
use crate::reconcile::{Persisted, Write};
use crate::{idlist, marker};
use alloc::string::String;
use alloc::vec::Vec;
use graph::EntryId;
use ports::{IoError, VarNamespace, VarStore};

/// Entries excluded from automatic selection (`idlist`, ≤16 ids).
pub const VAR_EXHAUSTED: &str = "BootExhausted";
/// OS families that have confirmed at least once (`idlist`, ≤16 keys).
pub const VAR_BLESS_SEEN: &str = "BlessSeen";
/// VOLATILE `"<entry>\t<session-hex>"`: proof for the OS-side agent that the
/// current boot came through MyBoot. Gone after any reset.
pub const VAR_SESSION: &str = "BootSession";

fn list<V: VarStore>(vars: &V, name: &str) -> Vec<String> {
    vars.get(VarNamespace::Vendor, name)
        .map(|b| idlist::decode(&b))
        .unwrap_or_default()
}

/// Everything the previous boot left behind. Total: unreadable or corrupt
/// values read as absent, so a damaged variable can never stop a boot.
pub fn read<V: VarStore>(vars: &V) -> Persisted {
    Persisted {
        marker: marker::read(vars).ok().flatten(),
        last_good: persistence::nvram::read_last_good(vars).ok().flatten(),
        exhausted: list(vars, VAR_EXHAUSTED),
        bless_seen: list(vars, VAR_BLESS_SEEN),
    }
}

/// Apply `reconcile`'s writes. Every write is attempted; the failures are
/// returned for the caller to log (a failed write must not stop the boot).
pub fn apply<V: VarStore>(vars: &mut V, writes: &[Write]) -> Vec<(Write, IoError)> {
    let mut failed = Vec::new();
    for w in writes {
        let r = match w {
            Write::LastGood(id) => persistence::nvram::StateStore::new(vars).set_last_good(id),
            Write::Exhausted(l) => {
                vars.set(VarNamespace::Vendor, VAR_EXHAUSTED, &idlist::encode(l))
            }
            Write::BlessSeen(l) => {
                vars.set(VarNamespace::Vendor, VAR_BLESS_SEEN, &idlist::encode(l))
            }
        };
        if let Err(e) = r {
            failed.push((w.clone(), e));
        }
    }
    failed
}

/// Publish the volatile session marker for `entry` (no flash write).
pub fn publish_session<V: VarStore>(
    vars: &mut V,
    entry: &EntryId,
    session: u64,
) -> Result<(), IoError> {
    let payload = alloc::format!("{}\t{session:016x}", entry.as_str());
    vars.set_volatile(VarNamespace::Vendor, VAR_SESSION, payload.as_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::reconcile::reconcile;
    use ports::mock::MockVarStore;

    const A: &str = "nixos:gen23@vol0c550065d826754e";

    /// One MyBoot boot: read, reconcile, apply, arm `chosen`, publish session.
    /// Returns the NV writes MyBoot itself made during this boot.
    fn boot(vs: &mut MockVarStore, chosen: &str, session: u64, counting: bool) -> usize {
        let before = vs.nv_writes();
        let p = read(vs);
        let r = reconcile(&p, 3, counting);
        assert!(apply(vs, &r.writes).is_empty());
        let id = EntryId::from_raw(chosen);
        let attempt = marker::next_attempt(p.marker.as_ref(), &id);
        marker::arm(vs, &id, attempt, session).unwrap();
        publish_session(vs, &id, session).unwrap();
        vs.nv_writes() - before
    }

    /// What the OS-side agent does: flip only the flag of the pending marker.
    fn bless(vs: &mut MockVarStore) {
        let bytes = vs
            .get(VarNamespace::Vendor, marker::VAR_BOOT_ATTEMPT)
            .unwrap();
        let s = core::str::from_utf8(&bytes).unwrap();
        let blessed = alloc::format!("1\t{}", s.split_once('\t').unwrap().1);
        vs.set(
            VarNamespace::Vendor,
            marker::VAR_BOOT_ATTEMPT,
            blessed.as_bytes(),
        )
        .unwrap();
    }

    #[test]
    fn ordinary_confirmed_boots_make_one_nv_write_each() {
        let mut vs = MockVarStore::new();
        assert_eq!(boot(&mut vs, A, 1, true), 1, "first boot: only the marker");
        bless(&mut vs);
        vs.reset();
        // First confirmation seen: LastGood + BlessSeen are learned once.
        assert_eq!(boot(&mut vs, A, 2, true), 3);
        bless(&mut vs);
        vs.reset();
        for s in 3..6 {
            assert_eq!(
                boot(&mut vs, A, s, true),
                1,
                "steady state: one write per boot"
            );
            bless(&mut vs);
            vs.reset();
        }
        assert_eq!(read(&vs).last_good, Some(EntryId::from_raw(A)));
    }

    #[test]
    fn unconfirmed_boots_of_a_known_family_exhaust_after_max_tries() {
        let mut vs = MockVarStore::new();
        boot(&mut vs, A, 1, true);
        bless(&mut vs);
        vs.reset();
        boot(&mut vs, A, 2, true); // learns BlessSeen for A's family
        vs.reset(); // ...and this boot never confirms
        boot(&mut vs, A, 3, true); // attempt 2
        vs.reset();
        boot(&mut vs, A, 4, true); // attempt 3
        vs.reset();
        let r = reconcile(&read(&vs), 3, true);
        assert_eq!(r.exhausted, alloc::vec![String::from(A)]);
        assert_eq!(r.tries_left.get(&EntryId::from_raw(A)), Some(&0));
    }

    #[test]
    fn session_is_volatile_and_names_the_armed_entry() {
        let mut vs = MockVarStore::new();
        boot(&mut vs, A, 0xabc, true);
        let s = vs.get(VarNamespace::Vendor, VAR_SESSION).unwrap();
        assert_eq!(s, alloc::format!("{A}\t0000000000000abc").into_bytes());
        vs.reset();
        assert!(
            vs.get(VarNamespace::Vendor, VAR_SESSION).is_err(),
            "gone after reset"
        );
    }

    #[test]
    fn corrupt_state_reads_as_absent() {
        let mut vs = MockVarStore::new();
        vs.set(VarNamespace::Vendor, marker::VAR_BOOT_ATTEMPT, &[0xFF])
            .unwrap();
        vs.set(VarNamespace::Vendor, VAR_EXHAUSTED, &[0xFE, 0xFF])
            .unwrap();
        let p = read(&vs);
        assert_eq!(p.marker, None);
        assert!(p.exhausted.is_empty());
    }
}
