use std::ffi::{c_char, CStr, OsStr};
use std::fs::{File, OpenOptions};
use std::io::{self, BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;

struct Block {
    kind: u8,
    offset: u64,
    length: u32,
}

fn malformed() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "malformed FLAC metadata")
}

fn layout(input: &mut BufReader<File>) -> io::Result<(Vec<Block>, u64)> {
    let mut signature = [0; 4];
    input.read_exact(&mut signature)?;
    if &signature != b"fLaC" {
        return Err(malformed());
    }
    let file_size = input.get_ref().metadata()?.len();
    let mut blocks = Vec::new();
    loop {
        let mut header = [0; 4];
        input.read_exact(&mut header)?;
        let length = u32::from_be_bytes([0, header[1], header[2], header[3]]);
        let offset = input.stream_position()?;
        let end = offset
            .checked_add(u64::from(length))
            .ok_or_else(malformed)?;
        if end > file_size {
            return Err(malformed());
        }
        blocks.push(Block {
            kind: header[0] & 127,
            offset,
            length,
        });
        input.seek(SeekFrom::Start(end))?;
        if header[0] & 128 != 0 {
            return Ok((blocks, end));
        }
    }
}

fn take_bytes<'a>(input: &mut &'a [u8]) -> io::Result<&'a [u8]> {
    let length = take_u32(input)? as usize;
    let (value, rest) = input.split_at_checked(length).ok_or_else(malformed)?;
    *input = rest;
    Ok(value)
}

fn take_u32(input: &mut &[u8]) -> io::Result<u32> {
    let (value, rest) = input.split_first_chunk::<4>().ok_or_else(malformed)?;
    *input = rest;
    Ok(u32::from_le_bytes(*value))
}

fn put_bytes(output: &mut Vec<u8>, value: &[u8]) -> io::Result<()> {
    let length = u32::try_from(value.len()).map_err(|_| malformed())?;
    output.extend_from_slice(&length.to_le_bytes());
    output.extend_from_slice(value);
    Ok(())
}

fn new_comments(existing: Option<&[u8]>, edits: [&str; 3], year: i32) -> io::Result<Vec<u8>> {
    let mut values = Vec::new();
    let vendor = if let Some(mut input) = existing {
        let vendor = take_bytes(&mut input)?;
        let count = take_u32(&mut input)?;
        if count as usize > input.len() / 4 {
            return Err(malformed());
        }
        for _ in 0..count {
            let raw = take_bytes(&mut input)?;
            let text = std::str::from_utf8(raw).map_err(|_| malformed())?;
            let replaced = text.split_once('=').is_some_and(|(key, _)| {
                matches!(
                    key.to_uppercase().as_str(),
                    "TITLE" | "ARTIST" | "ALBUM" | "DATE" | "YEAR"
                )
            });
            if !replaced {
                values.push(raw);
            }
        }
        vendor
    } else {
        b"Cadence"
    };
    let mut output = Vec::new();
    put_bytes(&mut output, vendor)?;
    let count = u32::try_from(values.len()).map_err(|_| malformed())? + 3 + u32::from(year >= 0);
    output.extend_from_slice(&count.to_le_bytes());
    for value in values {
        put_bytes(&mut output, value)?;
    }
    for (field, value) in ["TITLE", "ARTIST", "ALBUM"].into_iter().zip(edits) {
        put_bytes(&mut output, format!("{field}={value}").as_bytes())?;
    }
    if year >= 0 {
        put_bytes(&mut output, format!("DATE={year}").as_bytes())?;
    }
    if output.len() > 0x00ff_ffff {
        return Err(malformed());
    }
    Ok(output)
}

fn write_header(output: &mut impl Write, kind: u8, last: bool, length: u32) -> io::Result<()> {
    let mut header = length.to_be_bytes();
    header[0] = kind | if last { 128 } else { 0 };
    output.write_all(&header)
}

fn rewrite(
    original: &Path,
    output: &mut impl Write,
    edits: [&str; 3],
    year: i32,
) -> io::Result<()> {
    let mut input = BufReader::new(File::open(original)?);
    let (blocks, audio_offset) = layout(&mut input)?;
    let existing_index = blocks.iter().position(|block| block.kind == 4);
    let comment_index = existing_index.unwrap_or(1);
    let existing = if let Some(index) = existing_index {
        let block = &blocks[index];
        input.seek(SeekFrom::Start(block.offset))?;
        let mut bytes = vec![0; block.length as usize];
        input.read_exact(&mut bytes)?;
        Some(bytes)
    } else {
        None
    };
    let comments = new_comments(existing.as_deref(), edits, year)?;
    let count = blocks.len() + usize::from(existing_index.is_none());
    let mut source = blocks.iter();
    output.write_all(b"fLaC")?;
    for index in 0..count {
        let last = index + 1 == count;
        if index == comment_index {
            write_header(output, 4, last, comments.len() as u32)?;
            output.write_all(&comments)?;
            if existing_index.is_some() {
                source.next();
            }
        } else {
            let block = source.next().ok_or_else(malformed)?;
            write_header(output, block.kind, last, block.length)?;
            input.seek(SeekFrom::Start(block.offset))?;
            if io::copy(&mut (&mut input).take(u64::from(block.length)), output)?
                != u64::from(block.length)
            {
                return Err(malformed());
            }
        }
    }
    input.seek(SeekFrom::Start(audio_offset))?;
    io::copy(&mut input, output)?;
    Ok(())
}

struct VerifyOutput {
    input: BufReader<File>,
    buffer: [u8; 8192],
}

impl Write for VerifyOutput {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        for chunk in data.chunks(self.buffer.len()) {
            let read = &mut self.buffer[..chunk.len()];
            self.input.read_exact(read)?;
            if read != chunk {
                return Err(malformed());
            }
        }
        Ok(data.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Returns 0 on success, 1 for an invalid input container, 2 for an I/O error,
/// and 3 for a verification failure. The caller owns the temporary file.
///
/// # Safety
/// All pointers must refer to valid null-terminated strings for this call.
#[no_mangle]
pub unsafe extern "C" fn cadence_rewrite_flac(
    original: *const c_char,
    temporary: *const c_char,
    title: *const c_char,
    artist: *const c_char,
    album: *const c_char,
    year: i32,
) -> u8 {
    let original = Path::new(OsStr::from_bytes(
        unsafe { CStr::from_ptr(original) }.to_bytes(),
    ));
    let temporary = Path::new(OsStr::from_bytes(
        unsafe { CStr::from_ptr(temporary) }.to_bytes(),
    ));
    let edits = [title, artist, album].map(|value| unsafe { CStr::from_ptr(value) }.to_str());
    let [Ok(title), Ok(artist), Ok(album)] = edits else {
        return 1;
    };
    let edits = [title, artist, album];
    let result = (|| {
        let mut output = BufWriter::new(
            OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(temporary)?,
        );
        rewrite(original, &mut output, edits, year)?;
        output.flush()
    })();
    if let Err(error) = result {
        return match error.kind() {
            io::ErrorKind::InvalidData | io::ErrorKind::UnexpectedEof => 1,
            _ => 2,
        };
    }
    let verified = (|| {
        let mut verifier = VerifyOutput {
            input: BufReader::new(File::open(temporary)?),
            buffer: [0; 8192],
        };
        rewrite(original, &mut verifier, edits, year)?;
        let mut extra = [0];
        Ok::<_, io::Error>(verifier.input.read(&mut extra)? == 0)
    })();
    if matches!(verified, Ok(true)) {
        0
    } else {
        3
    }
}

fn picture_payload(block: &[u8]) -> Option<&[u8]> {
    let mut remaining = block.get(4..)?;
    for _ in 0..2 {
        let (header, content) = remaining.split_first_chunk::<4>()?;
        remaining = content.get(u32::from_be_bytes(*header) as usize..)?;
    }
    let (header, content) = remaining.get(16..)?.split_first_chunk::<4>()?;
    let size = u32::from_be_bytes(*header) as usize;
    content.get(..size).filter(|data| !data.is_empty())
}

fn read_picture(path: &Path) -> Result<Option<Vec<u8>>, u8> {
    let mut input = BufReader::new(File::open(path).map_err(|_| 5u8)?);
    let size = input.get_ref().metadata().map_err(|_| 5u8)?.len();
    let mut signature = [0; 4];
    input.read_exact(&mut signature).map_err(|_| 1u8)?;
    if &signature != b"fLaC" {
        return Err(1);
    }
    loop {
        let mut header = [0; 4];
        input.read_exact(&mut header).map_err(|_| 2u8)?;
        let length = u32::from_be_bytes([0, header[1], header[2], header[3]]);
        let offset = input.stream_position().map_err(|_| 5u8)?;
        let end = offset.checked_add(u64::from(length)).ok_or(3u8)?;
        if end > size {
            return Err(3);
        }
        if header[0] & 127 == 6 {
            let mut payload = vec![0; length as usize];
            input.read_exact(&mut payload).map_err(|_| 3u8)?;
            return picture_payload(&payload)
                .map(|data| Some(data.to_vec()))
                .ok_or(4);
        }
        if header[0] & 128 != 0 {
            return Ok(None);
        }
        input.seek(SeekFrom::Start(end)).map_err(|_| 5u8)?;
    }
}

/// # Safety
/// `path` is a valid C string and `count` and `error` are writable pointers.
/// Free any non-null result once with `cadence_free_bytes`.
#[no_mangle]
pub unsafe extern "C" fn cadence_flac_picture(
    path: *const c_char,
    count: *mut usize,
    error: *mut u8,
) -> *mut u8 {
    let path = Path::new(OsStr::from_bytes(
        unsafe { CStr::from_ptr(path) }.to_bytes(),
    ));
    match read_picture(path) {
        Ok(data) => {
            unsafe { error.write(0) };
            let Some(data) = data else {
                return std::ptr::null_mut();
            };
            let data = data.into_boxed_slice();
            unsafe { count.write(data.len()) };
            Box::into_raw(data).cast()
        }
        Err(code) => {
            unsafe { error.write(code) };
            std::ptr::null_mut()
        }
    }
}

/// # Safety
/// `data` must come from `cadence_flac_picture` with the original count. Free once.
#[no_mangle]
pub unsafe extern "C" fn cadence_free_bytes(data: *mut u8, count: usize) {
    drop(unsafe { Box::from_raw(std::ptr::slice_from_raw_parts_mut(data, count)) });
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn streaming_flac_edit_preserves_audio_and_unrelated_metadata() {
        let suffix = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let original =
            std::env::temp_dir().join(format!("cadence-flac-{}-{suffix}", std::process::id()));
        let edited = original.with_extension("edited");
        let mut bytes = b"fLaC\x00\x00\x00\x01S\x81\x00\x00\x04keep".to_vec();
        let audio = [221, 12, 0, 11];
        bytes.extend_from_slice(&audio);
        std::fs::write(&original, &bytes).unwrap();
        let mut changed = Vec::new();
        rewrite(&original, &mut changed, ["Song", "Artist", "Album"], 2026).unwrap();
        std::fs::write(&edited, &changed).unwrap();
        let mut second_pass = Vec::new();
        rewrite(&edited, &mut second_pass, ["Song", "Artist", "Album"], 2026).unwrap();
        assert_eq!(changed, second_pass);
        assert!(changed.ends_with(&audio));
        assert!(changed.windows(4).any(|window| window == b"keep"));
        assert_eq!(std::fs::read(&original).unwrap(), bytes);
        std::fs::remove_file(original).unwrap();
        std::fs::remove_file(edited).unwrap();
    }
}
