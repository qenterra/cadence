use std::{ptr, slice};

#[repr(C)]
pub struct CadenceLyricLine {
    offset: usize,
    length: usize,
    timestamp: f64,
    kind: u8,
}

fn integer(bytes: &[u8]) -> Option<u32> {
    bytes.iter().try_fold(0, |value, &byte| {
        byte.is_ascii_digit()
            .then(|| value * 10 + u32::from(byte - b'0'))
    })
}

fn timestamp(line: &[u8]) -> Option<(usize, f64, bool)> {
    let body = line.strip_prefix(b"[")?;
    let end = body.iter().take(11).position(|&byte| byte == b']')?;
    let colon = body[..end].iter().position(|&byte| byte == b':')?;
    if !(1..=3).contains(&colon) {
        return None;
    }
    let minutes = integer(&body[..colon])?;
    let time = &body[colon + 1..end];
    let seconds = integer(time.get(..2)?)?;
    let fraction = match time.get(2..) {
        Some([]) => 0.0,
        Some([b'.' | b':', digits @ ..]) if (1..=3).contains(&digits.len()) => {
            f64::from(integer(digits)?) / f64::from(10_u32.pow(digits.len() as u32))
        }
        _ => return None,
    };
    Some((
        end + 2,
        f64::from(minutes * 60 + seconds) + fraction,
        seconds < 60,
    ))
}

fn parse(input: &[u8]) -> Option<Vec<CadenceLyricLine>> {
    const MAX_LINES: usize = 100_000;
    const MAX_TIMESTAMPS_PER_LINE: usize = 128;
    if !input.is_ascii() || input.is_empty() {
        return None;
    }
    let mut result = Vec::new();
    let mut offset = 0;
    while offset < input.len() {
        if result.len() >= MAX_LINES {
            return None;
        }
        let length = input[offset..]
            .iter()
            .position(|&byte| matches!(byte, b'\r' | b'\n'))
            .unwrap_or(input.len() - offset);
        let line = &input[offset..offset + length];
        let body = line.strip_prefix(b"[").unwrap_or_default();
        let prefix_length = body
            .iter()
            .take_while(|byte| byte.is_ascii_alphabetic())
            .count();
        let metadata =
            prefix_length > 0 && body.get(prefix_length) == Some(&b':') && body.ends_with(b"]");
        if metadata {
            if line.iter().any(|&byte| matches!(byte, b'\x0b' | b'\x0c')) {
                return None;
            }
            result.push(CadenceLyricLine {
                offset,
                length,
                timestamp: 0.0,
                kind: 2,
            });
        } else {
            let start = result.len();
            let mut cursor = 0;
            while let Some((consumed, timestamp, valid)) = timestamp(&line[cursor..]) {
                if !valid
                    || result.len() >= MAX_LINES
                    || result.len() - start >= MAX_TIMESTAMPS_PER_LINE
                {
                    return None;
                }
                result.push(CadenceLyricLine {
                    offset: 0,
                    length: 0,
                    timestamp,
                    kind: 1,
                });
                cursor += consumed;
            }
            if start == result.len() {
                let digits = body.iter().take_while(|byte| byte.is_ascii_digit()).count();
                if (1..=3).contains(&digits) && body.get(digits) == Some(&b':') {
                    return None;
                }
                result.push(CadenceLyricLine {
                    offset,
                    length,
                    timestamp: 0.0,
                    kind: 0,
                });
            }
            if cursor > 0 {
                for lyric in &mut result[start..] {
                    lyric.offset = offset + cursor;
                    lyric.length = length - cursor;
                }
            }
        }
        offset += length;
        if input.get(offset..offset + 2) == Some(b"\r\n") {
            offset += 2;
        } else {
            offset += 1;
        }
    }
    Some(result)
}

/// Returns a Rust-owned array or null if Swift should handle the input.
///
/// # Safety
/// `bytes` must hold `length` bytes and `count` must be a writable usize.
#[no_mangle]
pub unsafe extern "C" fn cadence_prepare_lrc(
    bytes: *const u8,
    length: usize,
    count: *mut usize,
) -> *mut CadenceLyricLine {
    if bytes.is_null() || count.is_null() || length == 0 || length > 1024 * 1024 {
        return ptr::null_mut();
    }
    let Some(lines) = parse(unsafe { slice::from_raw_parts(bytes, length) }) else {
        return ptr::null_mut();
    };
    let lines = lines.into_boxed_slice();
    unsafe { count.write(lines.len()) };
    Box::into_raw(lines).cast()
}

/// # Safety
/// `lines` must come from `cadence_prepare_lrc` with the original count. Free once.
#[no_mangle]
pub unsafe extern "C" fn cadence_free_lrc(lines: *mut CadenceLyricLine, count: usize) {
    drop(unsafe { Box::from_raw(ptr::slice_from_raw_parts_mut(lines, count)) });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preserves_metadata_blank_lines_and_repeated_timestamps() {
        let input = b"[ar:Artist]\r\n[00:02.03][01:02]line\r\n\r\nplain\n";
        let lines = parse(input).unwrap();
        assert_eq!(lines.len(), 5);
        assert_eq!(lines[0].kind, 2);
        assert_eq!(lines[1].timestamp, 2.03);
        assert_eq!(lines[2].timestamp, 62.0);
        assert_eq!(
            &input[lines[2].offset..lines[2].offset + lines[2].length],
            b"line"
        );
        assert_eq!(lines[3].length, 0);
    }

    #[test]
    fn rejects_invalid_seconds_even_after_a_valid_timestamp() {
        assert!(parse(b"[01:02][01:88]fallback").is_none());
        assert!(parse("[00:01]текст".as_bytes()).is_none());
    }
}
