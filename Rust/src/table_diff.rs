use std::{
    collections::{HashMap, HashSet},
    slice,
};

type Id = [u8; 16];

#[repr(C)]
pub struct CadenceTrackChange {
    previous: isize,
    insert: bool,
}

#[repr(C)]
pub struct CadenceTrackMove {
    source: usize,
    destination: usize,
}

fn single_move(mapping: &[isize]) -> Option<CadenceTrackMove> {
    let first = mapping
        .iter()
        .enumerate()
        .position(|(index, previous)| *previous != index as isize)?;
    let last = mapping
        .iter()
        .enumerate()
        .rposition(|(index, previous)| *previous != index as isize)?;
    if mapping[last] == first as isize
        && (first..last).all(|index| mapping[index] == index as isize + 1)
    {
        return Some(CadenceTrackMove {
            source: first,
            destination: last,
        });
    }
    if mapping[first] == last as isize
        && (first + 1..=last).all(|index| mapping[index] == index as isize - 1)
    {
        return Some(CadenceTrackMove {
            source: last,
            destination: first,
        });
    }
    None
}

fn retained_positions(mapping: &[isize]) -> impl Iterator<Item = (usize, usize)> + '_ {
    let mut tails = Vec::<usize>::new();
    let mut predecessors = vec![None; mapping.len()];
    for (index, &previous) in mapping
        .iter()
        .enumerate()
        .filter(|(_, position)| **position >= 0)
    {
        let slot = if tails.last().is_none_or(|&tail| mapping[tail] < previous) {
            tails.len()
        } else {
            tails.partition_point(|&tail| mapping[tail] < previous)
        };
        if slot > 0 {
            predecessors[index] = Some(tails[slot - 1]);
        }
        if slot == tails.len() {
            tails.push(index);
        } else {
            tails[slot] = index;
        }
    }
    std::iter::successors(tails.last().copied(), move |&index| predecessors[index])
        .map(|index| (index, mapping[index] as usize))
}

/// Returns 0 for no edit script (duplicates or a change larger than the edit
/// budget), 1 for removals/insertions, and 2 for a native single move.
///
/// # Safety
/// Both ID arrays contain their respective counts of 16-byte identifiers.
/// `removed` holds `old_count` flags, `current` holds `new_count` entries, and
/// `moved` is writable. None of the output buffers may overlap an input.
#[no_mangle]
pub unsafe extern "C" fn cadence_track_diff(
    old: *const u8,
    old_count: usize,
    new: *const u8,
    new_count: usize,
    edit_budget: usize,
    removed: *mut u8,
    current: *mut CadenceTrackChange,
    moved: *mut CadenceTrackMove,
) -> u8 {
    if old_count == 0
        || new_count == 0
        || old_count.max(new_count) > isize::MAX as usize
        || old_count.abs_diff(new_count) > edit_budget
    {
        return 0;
    }
    let old = unsafe { slice::from_raw_parts(old.cast::<Id>(), old_count) };
    let new = unsafe { slice::from_raw_parts(new.cast::<Id>(), new_count) };
    let removed = unsafe { slice::from_raw_parts_mut(removed, old_count) };
    let current = unsafe { slice::from_raw_parts_mut(current, new_count) };
    let positions: HashMap<_, _> = old
        .iter()
        .enumerate()
        .map(|(index, id)| (id, index))
        .collect();
    if positions.len() != old_count {
        return 0;
    }
    let mut mapping = Vec::with_capacity(new_count);
    removed.fill(1);
    let mut matched = 0;
    let mut inserted = HashSet::new();
    for id in new {
        if let Some(&index) = positions.get(id) {
            if removed[index] == 0 {
                return 0;
            }
            removed[index] = 0;
            matched += 1;
            mapping.push(index as isize);
        } else {
            if !inserted.insert(id) || inserted.len() > edit_budget {
                return 0;
            }
            mapping.push(-1);
        }
    }
    if old_count == new_count && matched == old_count && edit_budget > 0 {
        if let Some(edit) = single_move(&mapping) {
            unsafe { moved.write(edit) };
            for (&previous, entry) in mapping.iter().zip(current) {
                *entry = CadenceTrackChange {
                    previous,
                    insert: false,
                };
            }
            return 2;
        }
    }
    if old_count - matched + new_count - matched > edit_budget {
        return 0;
    }
    removed.fill(1);
    for (&previous, entry) in mapping.iter().zip(current.iter_mut()) {
        *entry = CadenceTrackChange {
            previous,
            insert: true,
        };
    }
    let mut retained = 0;
    for (new_index, old_index) in retained_positions(&mapping) {
        current[new_index].insert = false;
        removed[old_index] = 0;
        retained += 1;
    }
    if old_count - retained + new_count - retained <= edit_budget {
        1
    } else {
        0
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn difference(
        old: &[u8],
        new: &[u8],
        budget: usize,
    ) -> (u8, Vec<u8>, Vec<CadenceTrackChange>, CadenceTrackMove) {
        let old: Vec<_> = old.iter().map(|&id| [id; 16]).collect();
        let new: Vec<_> = new.iter().map(|&id| [id; 16]).collect();
        let mut removed = vec![0; old.len()];
        let mut current: Vec<_> = new
            .iter()
            .map(|_| CadenceTrackChange {
                previous: -1,
                insert: false,
            })
            .collect();
        let mut moved = CadenceTrackMove {
            source: 0,
            destination: 0,
        };
        let mode = unsafe {
            cadence_track_diff(
                old.as_ptr().cast(),
                old.len(),
                new.as_ptr().cast(),
                new.len(),
                budget,
                removed.as_mut_ptr(),
                current.as_mut_ptr(),
                &mut moved,
            )
        };
        (mode, removed, current, moved)
    }

    #[test]
    fn mixed_changes_reconstruct_new_order_with_old_and_new_coordinates() {
        let old = [1, 2, 3, 4, 5, 6, 8];
        let new = [2, 9, 1, 5, 3, 8, 7];
        let (mode, removed, current, _) = difference(&old, &new, 8);
        assert_eq!(mode, 1);
        let mut result: Vec<_> = old
            .iter()
            .zip(removed)
            .filter_map(|(&value, removed)| (removed == 0).then_some(value))
            .collect();
        for (index, entry) in current.iter().enumerate() {
            if entry.insert {
                result.insert(index, new[index]);
            }
            if entry.previous >= 0 {
                assert_eq!(old[entry.previous as usize], new[index]);
            }
        }
        assert_eq!(result, new);
    }

    #[test]
    fn single_moves_preserve_native_move_and_large_changes_fall_back() {
        let (mode, _, _, moved) = difference(&[1, 2, 3, 4], &[2, 3, 4, 1], 1);
        assert_eq!((mode, moved.source, moved.destination), (2, 0, 3));
        let (mode, _, _, moved) = difference(&[1, 2, 3, 4], &[4, 1, 2, 3], 1);
        assert_eq!((mode, moved.source, moved.destination), (2, 3, 0));
        assert_eq!(difference(&[1, 2, 3, 4], &[4, 3, 2, 1], 3).0, 0);
        assert_eq!(difference(&[1, 1], &[1, 2], 10).0, 0);
    }
}
