use std::{
    ffi::{c_char, CStr, OsStr},
    fs,
    os::unix::ffi::OsStrExt,
    path::{Component, Path},
    slice,
};

#[repr(C)]
pub struct CadenceRelocationFile {
    start: usize,
    length: usize,
    byte_count: u64,
}

/// Returns the index of the first invalid file, or `file_count` on success.
///
/// # Safety
/// `root` must be a C string, `paths` contains `path_length` bytes, and `files`
/// contains `file_count` entries. The arrays are borrowed for this call.
#[no_mangle]
pub unsafe extern "C" fn cadence_verify_relocation_sizes(
    root: *const c_char,
    paths: *const u8,
    path_length: usize,
    files: *const CadenceRelocationFile,
    file_count: usize,
) -> usize {
    if file_count == 0 || path_length == 0 {
        return 0;
    }
    let root = Path::new(OsStr::from_bytes(
        unsafe { CStr::from_ptr(root) }.to_bytes(),
    ));
    let paths = unsafe { slice::from_raw_parts(paths, path_length) };
    let files = unsafe { slice::from_raw_parts(files, file_count) };
    files
        .iter()
        .position(|file| {
            let Some(path) = paths
                .get(file.start..)
                .and_then(|tail| tail.get(..file.length))
            else {
                return true;
            };
            let path = Path::new(OsStr::from_bytes(path));
            if path.as_os_str().is_empty()
                || path
                    .components()
                    .any(|component| !matches!(component, Component::Normal(_)))
            {
                return true;
            }
            !matches!(fs::symlink_metadata(root.join(path)), Ok(metadata) if metadata.is_file() &&
            (file.byte_count == 0 || metadata.len() == file.byte_count))
        })
        .unwrap_or(file_count)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{
        ffi::CString,
        time::{SystemTime, UNIX_EPOCH},
    };

    #[test]
    fn preflight_computes_the_first_missing_or_truncated_file() {
        let nonce = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let root =
            std::env::temp_dir().join(format!("cadence-size-{}-{nonce}", std::process::id()));
        fs::create_dir(&root).unwrap();
        fs::write(root.join("first"), b"ok").unwrap();
        let root_c = CString::new(root.as_os_str().as_bytes()).unwrap();
        let paths = b"firstsecond";
        let entries = [
            CadenceRelocationFile {
                start: 0,
                length: 5,
                byte_count: 2,
            },
            CadenceRelocationFile {
                start: 5,
                length: 6,
                byte_count: 4,
            },
        ];
        let verify = || unsafe {
            cadence_verify_relocation_sizes(
                root_c.as_ptr(),
                paths.as_ptr(),
                paths.len(),
                entries.as_ptr(),
                entries.len(),
            )
        };
        assert_eq!(verify(), 1);
        fs::write(root.join("second"), b"OKAY").unwrap();
        assert_eq!(verify(), 2);
        fs::write(root.join("first"), b"wrong").unwrap();
        assert_eq!(verify(), 0);
        fs::remove_dir_all(root).unwrap();
    }
}
