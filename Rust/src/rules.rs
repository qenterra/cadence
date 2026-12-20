use std::slice;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct CadenceRuleSpan {
    start: usize,
    length: usize,
}

impl CadenceRuleSpan {
    pub(crate) fn get<T>(self, values: &[T]) -> &[T] {
        values
            .get(self.start..)
            .and_then(|tail| tail.get(..self.length))
            .unwrap_or_default()
    }
}

#[repr(C)]
pub struct CadenceRuleTrack {
    artist: CadenceRuleSpan,
    album: CadenceRuleSpan,
    format: CadenceRuleSpan,
    tags: CadenceRuleSpan,
    year: i64,
    favorite: bool,
}

#[repr(C)]
pub struct CadenceRule {
    operation: u8,
    field: u8,
    negated: bool,
    span: CadenceRuleSpan,
    lower: i64,
    upper: i64,
}

fn matches(rule: &CadenceRule, track: &CadenceRuleTrack, text: &[u8], tags: &[u64]) -> bool {
    match rule.operation {
        1 | 2 => {
            let attribute = match rule.field {
                0 => track.artist,
                1 => track.album,
                _ => track.format,
            };
            let value = attribute.get(text);
            let needle = rule.span.get(text);
            !needle.is_empty()
                && if rule.operation == 1 {
                    value == needle
                } else {
                    value.windows(needle.len()).any(|part| part == needle)
                }
        }
        3 => track.year == rule.lower,
        4 => track.year > rule.lower,
        5 => track.year < rule.lower,
        6 => (rule.lower..=rule.upper).contains(&track.year),
        7 => track.favorite == (rule.lower != 0),
        8 => {
            let selected = rule.span.get(tags);
            track
                .tags
                .get(tags)
                .iter()
                .any(|tag| selected.binary_search(tag).is_ok())
        }
        _ => false,
    }
}

fn read_slice<'a, T>(pointer: *const T, count: usize) -> &'a [T] {
    if count == 0 {
        &[]
    } else {
        unsafe { slice::from_raw_parts(pointer, count) }
    }
}

/// # Safety
/// Inputs and output must hold the specified number of entries. The output
/// must hold `track_count` bytes and must not overlap any input.
#[no_mangle]
pub unsafe extern "C" fn cadence_filter_rules(
    tracks: *const CadenceRuleTrack,
    track_count: usize,
    rules: *const CadenceRule,
    rule_count: usize,
    text: *const u8,
    text_count: usize,
    tags: *const u64,
    tag_count: usize,
    output: *mut u8,
) {
    if track_count == 0 {
        return;
    }
    let (tracks, rules, text, tags) = (
        read_slice(tracks, track_count),
        read_slice(rules, rule_count),
        read_slice(text, text_count),
        read_slice(tags, tag_count),
    );
    let output = unsafe { slice::from_raw_parts_mut(output, track_count) };
    let mut stack = Vec::<bool>::with_capacity(rules.len());
    for (track, selected) in tracks.iter().zip(output) {
        stack.clear();
        for rule in rules {
            if rule.operation == 9 || rule.operation == 10 {
                let size = usize::try_from(rule.lower).unwrap_or(usize::MAX);
                let Some(start) = stack.len().checked_sub(size) else {
                    break;
                };
                let mut values = stack.drain(start..);
                let result = if rule.operation == 9 {
                    values.all(|value| value)
                } else {
                    values.any(|value| value)
                };
                drop(values);
                stack.push(result);
            } else {
                stack.push(matches(rule, track, text, tags) != rule.negated);
            }
        }
        *selected = u8::from(stack.len() == 1 && stack[0]);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nested_rules_combine_text_ranges_favorites_and_tags() {
        let range = |start, length| CadenceRuleSpan { start, length };
        let rule = |operation, negated, lower, upper, span| CadenceRule {
            operation,
            field: 0,
            negated,
            span,
            lower,
            upper,
        };
        let rules = [
            rule(2, false, 0, 0, range(1, 2)),
            rule(6, false, 1990, 2020, range(0, 0)),
            rule(7, true, 1, 0, range(0, 0)),
            rule(9, false, 3, 0, range(0, 0)),
            rule(8, false, 0, 0, range(1, 1)),
            rule(10, false, 2, 0, range(0, 0)),
        ];
        let tracks =
            [(false, 0, 1995), (true, 0, 1995), (true, 1, 1989)].map(|(favorite, tag, year)| {
                CadenceRuleTrack {
                    artist: range(0, 3),
                    album: range(0, 0),
                    format: range(0, 0),
                    tags: range(tag, 1),
                    year,
                    favorite,
                }
            });
        let text = b"abc";
        let tags = [1, 2];
        let mut output = [0; 3];
        unsafe {
            cadence_filter_rules(
                tracks.as_ptr(),
                tracks.len(),
                rules.as_ptr(),
                rules.len(),
                text.as_ptr(),
                text.len(),
                tags.as_ptr(),
                tags.len(),
                output.as_mut_ptr(),
            );
        }
        assert_eq!(output, [1, 0, 1]);
    }
}
