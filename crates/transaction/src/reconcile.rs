//! Cross-boot reconciliation (report §3.7; TLA+ `triesLeft`/`lastGood`). One
//! job: turn what the previous boot left in NVRAM into this boot's tries map,
//! and the MINIMAL set of NVRAM writes. Pure; the engine applies `writes`.
//!
//! Counting is "consecutive unconfirmed attempts of the same entry" (like
//! U-Boot's bootcount). It only applies to entries whose FAMILY has confirmed
//! at least once (`BlessSeen`), so an OS with no confirm agent (e.g. Windows
//! before its agent exists) is never exhausted by a missing signal.
extern crate alloc;
use crate::idlist::push_capped;
use crate::marker::Marker;
use alloc::collections::BTreeMap;
use alloc::string::String;
use alloc::vec::Vec;
use graph::EntryId;

/// What the previous boot left behind (all read once at boot start).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Persisted {
    pub marker: Option<Marker>,
    pub last_good: Option<EntryId>,
    pub exhausted: Vec<String>,
    pub bless_seen: Vec<String>,
}

/// A non-volatile write the engine must apply. Each is emitted only when the
/// stored value actually changes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Write {
    LastGood(EntryId),
    Exhausted(Vec<String>),
    BlessSeen(Vec<String>),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Reconciled {
    pub last_good: Option<EntryId>,
    /// Entries EXCLUDED from automatic selection this boot. Empty when counting
    /// is off (the kill switch), even if NVRAM still lists exhausted entries.
    pub exhausted: Vec<String>,
    /// Seed for `Transaction::new` (absent entries default to max_tries).
    pub tries_left: BTreeMap<EntryId, u8>,
    pub writes: Vec<Write>,
}

/// The family of an entry: `<kind>@<volume>`, or `<kind>` for volume-less
/// (firmware-variable) entries. NixOS generations on one ESP share a family.
pub fn family(id: &EntryId) -> String {
    let s = id.as_str();
    let kind = s.split(':').next().unwrap_or("");
    match s.rsplit_once('@') {
        Some((_, vol)) => alloc::format!("{kind}@{vol}"),
        None => String::from(kind),
    }
}

/// `counting` = config `[transaction] confirm` (false when the config is
/// missing or rejected). When false nothing is counted or excluded, but
/// confirmations are still recorded (last-good, un-exhaust, learn family).
pub fn reconcile(p: &Persisted, max_tries: u8, counting: bool) -> Reconciled {
    let max = max_tries.max(1);
    let mut last_good = p.last_good.clone();
    let mut stored = p.exhausted.clone();
    let mut seen = p.bless_seen.clone();
    let mut writes = Vec::new();
    let mut tries_left = BTreeMap::new();

    if let Some(m) = &p.marker {
        let id_str = String::from(m.entry.as_str());
        if m.confirmed {
            if last_good.as_ref() != Some(&m.entry) {
                last_good = Some(m.entry.clone());
                writes.push(Write::LastGood(m.entry.clone()));
            }
            if let Some(i) = stored.iter().position(|e| e == &id_str) {
                stored.remove(i);
                writes.push(Write::Exhausted(stored.clone()));
            }
            let fam = family(&m.entry);
            if !seen.contains(&fam) {
                push_capped(&mut seen, fam);
                writes.push(Write::BlessSeen(seen.clone()));
            }
        } else if counting && seen.contains(&family(&m.entry)) {
            let left = max.saturating_sub(m.attempt.min(max));
            tries_left.insert(m.entry.clone(), left);
            if left == 0 && !stored.contains(&id_str) {
                push_capped(&mut stored, id_str);
                writes.push(Write::Exhausted(stored.clone()));
            }
        }
    }

    let exhausted = if counting { stored } else { Vec::new() };
    for e in &exhausted {
        tries_left.insert(EntryId::from_raw(e.clone()), 0);
    }
    Reconciled {
        last_good,
        exhausted,
        tries_left,
        writes,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const GEN: &str = "nixos:gen23@vol0c550065d826754e";
    const WIN: &str = "windows:default:/efi/microsoft/boot/bootmgfw.efi@vol1111";

    fn id(s: &str) -> EntryId {
        EntryId::from_raw(s)
    }

    fn pending(s: &str, attempt: u8) -> Option<Marker> {
        Some(Marker::attempting(id(s), attempt, 7))
    }

    fn confirmed(s: &str) -> Option<Marker> {
        let mut m = Marker::attempting(id(s), 1, 7);
        m.confirmed = true;
        Some(m)
    }

    fn seen(fams: &[&str]) -> Vec<String> {
        fams.iter().map(|f| String::from(*f)).collect()
    }

    #[test]
    fn family_groups_generations_by_volume() {
        assert_eq!(family(&id(GEN)), "nixos@vol0c550065d826754e");
        assert_eq!(
            family(&id("nixos:gen22@vol0c550065d826754e")),
            family(&id(GEN))
        );
        assert_eq!(
            family(&id("windows:default")),
            "windows",
            "volume-less entry"
        );
    }

    #[test]
    fn unconfirmed_attempts_count_down_then_exhaust_once() {
        let fam = family(&id(GEN));
        let mut p = Persisted {
            bless_seen: seen(&[&fam]),
            ..Default::default()
        };
        p.marker = pending(GEN, 1);
        let r = reconcile(&p, 3, true);
        assert_eq!(r.tries_left.get(&id(GEN)), Some(&2));
        assert!(r.writes.is_empty(), "no NV write while tries remain");

        p.marker = pending(GEN, 3);
        let r = reconcile(&p, 3, true);
        assert_eq!(r.tries_left.get(&id(GEN)), Some(&0));
        assert_eq!(r.exhausted, seen(&[GEN]));
        assert_eq!(r.writes, alloc::vec![Write::Exhausted(seen(&[GEN]))]);

        // Re-reading the same state (e.g. a reset before the next handoff) must
        // not write again.
        p.exhausted = r.exhausted.clone();
        let again = reconcile(&p, 3, true);
        assert!(again.writes.is_empty(), "exhaustion is written once");
        assert_eq!(again.tries_left.get(&id(GEN)), Some(&0));
    }

    #[test]
    fn confirmation_records_last_good_unexhausts_and_learns_family() {
        let p = Persisted {
            marker: confirmed(GEN),
            exhausted: seen(&[GEN]),
            ..Default::default()
        };
        let r = reconcile(&p, 3, true);
        assert_eq!(r.last_good, Some(id(GEN)));
        assert!(r.exhausted.is_empty());
        assert_eq!(
            r.writes,
            alloc::vec![
                Write::LastGood(id(GEN)),
                Write::Exhausted(Vec::new()),
                Write::BlessSeen(seen(&[&family(&id(GEN))])),
            ]
        );
    }

    #[test]
    fn unchanged_last_good_is_not_rewritten() {
        let p = Persisted {
            marker: confirmed(GEN),
            last_good: Some(id(GEN)),
            bless_seen: seen(&[&family(&id(GEN))]),
            ..Default::default()
        };
        assert!(
            reconcile(&p, 3, true).writes.is_empty(),
            "steady state writes nothing"
        );
    }

    #[test]
    fn os_without_confirm_agent_is_never_exhausted() {
        // Windows never confirmed, so its family is not in BlessSeen.
        let p = Persisted {
            marker: pending(WIN, 9),
            bless_seen: seen(&[&family(&id(GEN))]),
            ..Default::default()
        };
        let r = reconcile(&p, 3, true);
        assert!(r.exhausted.is_empty());
        assert!(r.tries_left.is_empty());
        assert!(r.writes.is_empty());
    }

    #[test]
    fn kill_switch_disables_counting_and_exclusion() {
        let p = Persisted {
            marker: pending(GEN, 9),
            exhausted: seen(&["nixos:gen1@vol0c550065d826754e"]),
            bless_seen: seen(&[&family(&id(GEN))]),
            ..Default::default()
        };
        let r = reconcile(&p, 3, false);
        assert!(
            r.exhausted.is_empty(),
            "nothing excluded while counting is off"
        );
        assert!(r.tries_left.is_empty());
        assert!(r.writes.is_empty(), "stored list left untouched");
    }

    #[test]
    fn kill_switch_still_records_confirmations() {
        let p = Persisted {
            marker: confirmed(GEN),
            ..Default::default()
        };
        let r = reconcile(&p, 3, false);
        assert_eq!(r.last_good, Some(id(GEN)));
        assert!(r.writes.contains(&Write::LastGood(id(GEN))));
    }

    #[test]
    fn max_tries_zero_is_treated_as_one() {
        let p = Persisted {
            marker: pending(GEN, 1),
            bless_seen: seen(&[&family(&id(GEN))]),
            ..Default::default()
        };
        assert_eq!(reconcile(&p, 0, true).tries_left.get(&id(GEN)), Some(&0));
    }
}
