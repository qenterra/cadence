mod audio_analysis;
mod audio_decode;
mod audio_tags;
mod bass;
mod flac;
mod integrity;
mod lrc;
mod palette;
mod particle;
mod rules;
mod table_diff;
mod tag_evidence;

use std::collections::{HashMap, HashSet};
use std::slice;

#[repr(C)]
pub struct CadenceSortKey {
    key: u64,
    number: i64,
    duration: f64,
    present: bool,
}

/// The input rows must already be ordered by the existing secondary sort key.
///
/// # Safety
/// `keys` and `order` must hold `count` entries and must not overlap.
#[no_mangle]
pub unsafe extern "C" fn cadence_sort(
    keys: *const CadenceSortKey,
    count: usize,
    field: u8,
    ascending: bool,
    order: *mut u32,
) {
    if count == 0 || count > u32::MAX as usize {
        return;
    }
    let keys = unsafe { slice::from_raw_parts(keys, count) };
    let order = unsafe { slice::from_raw_parts_mut(order, count) };
    for (index, row) in order.iter_mut().enumerate() {
        *row = index as u32;
    }
    order.sort_unstable_by(|left, right| {
        let lhs = &keys[*left as usize];
        let rhs = &keys[*right as usize];
        let comparison = lhs.present.cmp(&rhs.present).then_with(|| {
            if !lhs.present {
                return std::cmp::Ordering::Equal;
            }
            match field {
                1 => lhs.number.cmp(&rhs.number),
                2 => lhs.duration.total_cmp(&rhs.duration),
                _ => lhs.key.cmp(&rhs.key),
            }
        });
        let primary = if ascending {
            comparison
        } else {
            comparison.reverse()
        };
        primary.then_with(|| left.cmp(right))
    });
}

#[repr(C)]
pub struct CadenceDuplicateProbe {
    hash: u64,
    identity: u64,
    has_probe: bool,
    failed: bool,
    known_hash: bool,
    known_identity: bool,
}

/// # Safety
/// The arrays must hold `count` elements and must not overlap.
#[no_mangle]
pub unsafe extern "C" fn cadence_duplicates(
    probes: *const CadenceDuplicateProbe,
    count: usize,
    dispositions: *mut u8,
) {
    if count == 0 {
        return;
    }
    let probes = unsafe { slice::from_raw_parts(probes, count) };
    let dispositions = unsafe { slice::from_raw_parts_mut(dispositions, count) };
    let mut seen_hashes = HashSet::new();
    let mut earliest_identity_hash = HashMap::new();
    for (probe, disposition) in probes.iter().zip(dispositions) {
        *disposition = 0;
        if !probe.has_probe {
            continue;
        }
        let first = seen_hashes.insert(probe.hash);
        let previous = earliest_identity_hash
            .entry(probe.identity)
            .or_insert(probe.hash);
        if !probe.failed {
            *disposition = if probe.known_hash || !first {
                1
            } else if probe.known_identity || *previous != probe.hash {
                2
            } else {
                0
            };
        }
    }
}

#[repr(C)]
pub struct CadenceSidecarRange {
    start: usize,
    end: usize,
}

/// # Safety
/// The two audio arrays must hold `audio_count` entries and the lyric arrays
/// must hold `lyric_count` entries. The arrays must not overlap.
#[no_mangle]
pub unsafe extern "C" fn cadence_sidecars(
    audio_keys: *const u64,
    audio_count: usize,
    lyric_keys: *const u64,
    lyric_count: usize,
    lyric_order: *mut usize,
    matches: *mut CadenceSidecarRange,
) {
    if audio_count == 0 || lyric_count == 0 {
        return;
    }
    let audio_keys = unsafe { slice::from_raw_parts(audio_keys, audio_count) };
    let lyric_keys = unsafe { slice::from_raw_parts(lyric_keys, lyric_count) };
    let lyric_order = unsafe { slice::from_raw_parts_mut(lyric_order, lyric_count) };
    let matches = unsafe { slice::from_raw_parts_mut(matches, audio_count) };
    for (index, row) in lyric_order.iter_mut().enumerate() {
        *row = index;
    }
    lyric_order.sort_unstable_by_key(|index| (lyric_keys[*index], *index));
    let ranges: HashMap<_, _> = lyric_order
        .chunk_by(|a, b| lyric_keys[*a] == lyric_keys[*b])
        .scan(0, |start, indices| {
            let end = *start + indices.len();
            let range = (*start, end);
            *start = end;
            Some((lyric_keys[indices[0]], range))
        })
        .collect();
    for (key, result) in audio_keys.iter().zip(matches) {
        if let Some(&(start, end)) = ranges.get(key) {
            *result = CadenceSidecarRange { start, end };
        } else {
            *result = CadenceSidecarRange { start: 0, end: 0 };
        }
    }
}

/// # Safety
/// `selected` and `visible` contain their respective counts of 16-byte UUIDs.
/// `output` holds `visible_count` bytes and does not overlap the input arrays.
#[no_mangle]
pub unsafe extern "C" fn cadence_selection(
    selected: *const u8,
    selected_count: usize,
    visible: *const u8,
    visible_count: usize,
    output: *mut u8,
) {
    if visible_count == 0 || selected_count == 0 {
        return;
    }
    let selected = unsafe { slice::from_raw_parts(selected.cast::<[u8; 16]>(), selected_count) };
    let visible = unsafe { slice::from_raw_parts(visible.cast::<[u8; 16]>(), visible_count) };
    let output = unsafe { slice::from_raw_parts_mut(output, visible_count) };
    let ids: HashSet<_> = selected.iter().collect();
    for (id, flag) in visible.iter().zip(output) {
        *flag = u8::from(ids.contains(id));
    }
}

/// The input rows must be sorted by identity. This compares ASCII catalog keys
/// with SQLite's byte order and keeps identity ascending in either direction.
///
/// # Safety
/// `keys` and `order` hold `count` entries. `text` holds `text_count` bytes.
/// Input arrays do not overlap the output.
#[no_mangle]
pub unsafe extern "C" fn cadence_sort_titles(
    keys: *const rules::CadenceRuleSpan,
    count: usize,
    text: *const u8,
    text_count: usize,
    ascending: bool,
    order: *mut u32,
) {
    if count == 0 || count > u32::MAX as usize {
        return;
    }
    let keys = unsafe { slice::from_raw_parts(keys, count) };
    let text = if text_count == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(text, text_count) }
    };
    let order = unsafe { slice::from_raw_parts_mut(order, count) };
    for (index, row) in order.iter_mut().enumerate() {
        *row = index as u32;
    }
    order.sort_unstable_by(|lhs, rhs| {
        let primary = keys[*lhs as usize]
            .get(text)
            .cmp(keys[*rhs as usize].get(text));
        let primary = if ascending {
            primary
        } else {
            primary.reverse()
        };
        primary.then_with(|| lhs.cmp(rhs))
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn album_and_year_orders_keep_identity_ties_ascending() {
        let keys = [
            (8, 1994, true),
            (2, 0, false),
            (8, 1994, true),
            (7, 2008, true),
        ]
        .map(|(key, number, present)| CadenceSortKey {
            key,
            number,
            present,
            duration: 0.0,
        });
        let mut order = [0; 4];
        unsafe { cadence_sort(keys.as_ptr(), keys.len(), 0, false, order.as_mut_ptr()) };
        assert_eq!(order, [0, 2, 3, 1]);
        unsafe { cadence_sort(keys.as_ptr(), keys.len(), 1, true, order.as_mut_ptr()) };
        assert_eq!(order, [1, 0, 2, 3]);
    }

    #[test]
    fn duplicate_review_preserves_batch_order_and_exact_precedence() {
        let probes =
            [(1, false), (2, false), (1, false), (3, true), (3, false)].map(|(hash, failed)| {
                CadenceDuplicateProbe {
                    hash,
                    identity: 5,
                    has_probe: true,
                    failed,
                    known_hash: false,
                    known_identity: false,
                }
            });
        let mut output = [0; 5];
        unsafe { cadence_duplicates(probes.as_ptr(), probes.len(), output.as_mut_ptr()) };
        assert_eq!(output, [0, 2, 1, 0, 1]);
    }

    #[test]
    fn sidecar_ranges_preserve_sorted_paths_and_ambiguity() {
        let audio = [2, 3, 4];
        let lyrics = [4, 2, 4];
        let mut order = [0; 3];
        let mut result =
            std::array::from_fn::<_, 3, _>(|_| CadenceSidecarRange { start: 0, end: 0 });
        unsafe {
            cadence_sidecars(
                audio.as_ptr(),
                audio.len(),
                lyrics.as_ptr(),
                lyrics.len(),
                order.as_mut_ptr(),
                result.as_mut_ptr(),
            )
        };
        assert_eq!(&order[result[0].start..result[0].end], [1]);
        assert!(order[result[1].start..result[1].end].is_empty());
        assert_eq!(&order[result[2].start..result[2].end], [0, 2]);
    }
}
