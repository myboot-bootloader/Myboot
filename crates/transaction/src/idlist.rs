//! A bounded, newline-separated list of short strings kept in ONE vendor
//! variable (report §3.9: NVRAM is scarce). One job: encode/decode + cap.
//! Used for `BootExhausted` (entry ids) and `BlessSeen` (confirm-capable
//! families). Decode is total: invalid UTF-8 or empty data yields an empty list.
extern crate alloc;
use alloc::string::String;
use alloc::vec::Vec;

/// Hard cap on items, so the variable can never grow without bound.
pub const MAX_ITEMS: usize = 16;

pub fn encode(items: &[String]) -> Vec<u8> {
    items.join("\n").into_bytes()
}

pub fn decode(bytes: &[u8]) -> Vec<String> {
    match core::str::from_utf8(bytes) {
        Ok(s) => s
            .lines()
            .filter(|l| !l.is_empty())
            .take(MAX_ITEMS)
            .map(String::from)
            .collect(),
        Err(_) => Vec::new(),
    }
}

/// Append `item` (no duplicates); when full, drop the OLDEST item.
pub fn push_capped(items: &mut Vec<String>, item: String) {
    if items.contains(&item) {
        return;
    }
    if items.len() >= MAX_ITEMS {
        items.remove(0);
    }
    items.push(item);
}

#[cfg(test)]
mod tests {
    use super::*;
    use alloc::format;

    #[test]
    fn roundtrip_and_total_decode() {
        let items = alloc::vec![String::from("a"), String::from("b@vol1")];
        assert_eq!(decode(&encode(&items)), items);
        assert!(decode(b"").is_empty());
        assert!(
            decode(&[0xFF, 0xFE]).is_empty(),
            "invalid utf8 is empty, not an error"
        );
        assert_eq!(
            decode(b"a\n\nb\n"),
            alloc::vec![String::from("a"), String::from("b")]
        );
    }

    #[test]
    fn push_dedupes_and_evicts_oldest_at_cap() {
        let mut items = Vec::new();
        for i in 0..MAX_ITEMS {
            push_capped(&mut items, format!("e{i}"));
        }
        push_capped(&mut items, String::from("e3"));
        assert_eq!(items.len(), MAX_ITEMS, "duplicate not added");
        push_capped(&mut items, String::from("new"));
        assert_eq!(items.len(), MAX_ITEMS);
        assert_eq!(items[0], "e1", "oldest (e0) evicted");
        assert_eq!(items.last().unwrap(), "new");
    }

    #[test]
    fn decode_caps_oversized_input() {
        let many: Vec<String> = (0..40).map(|i| format!("x{i}")).collect();
        assert_eq!(decode(&encode(&many)).len(), MAX_ITEMS);
    }
}
