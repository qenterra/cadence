use std::{
    collections::{HashMap, HashSet},
    slice,
};

#[repr(C)]
pub struct CadenceTagTrack {
    album: usize,
    artist: usize,
    direct_start: usize,
    direct_count: usize,
    effective_start: usize,
    effective_count: usize,
}

#[repr(C)]
#[derive(Default)]
pub struct CadenceTagEvidence {
    album_tracks: usize,
    artist_tracks: usize,
    artist_albums: usize,
    paired_tracks: usize,
    seed: usize,
}

/// The tag IDs are assigned in the caller's localized evidence tie-break order.
///
/// # Safety
/// `tracks` contains `track_count` rows. `tags` contains `tag_count` entries.
/// All tag subranges must be within that array and all tag IDs must be less
/// than `output_count`. The output contains `output_count` writable entries.
#[no_mangle]
pub unsafe extern "C" fn cadence_track_tag_evidence(
    tracks: *const CadenceTagTrack,
    track_count: usize,
    target_index: usize,
    tags: *const usize,
    tag_count: usize,
    output: *mut CadenceTagEvidence,
    output_count: usize,
) {
    if target_index >= track_count || tag_count == 0 || output_count == 0 {
        return;
    }
    let tracks = unsafe { slice::from_raw_parts(tracks, track_count) };
    let tags = unsafe { slice::from_raw_parts(tags, tag_count) };
    let output = unsafe { slice::from_raw_parts_mut(output, output_count) };
    let target = &tracks[target_index];
    let target_tags =
        &tags[target.effective_start..target.effective_start + target.effective_count];
    let mut peers = 0;
    let mut artist_albums = HashSet::new();
    let mut carriers = HashMap::<usize, usize>::new();
    let mut pairs = HashMap::<(usize, usize), usize>::new();

    for (index, track) in tracks.iter().enumerate() {
        if index == target_index {
            continue;
        }
        let effective = &tags[track.effective_start..track.effective_start + track.effective_count];
        if target.album == track.album {
            peers += 1;
            let direct = &tags[track.direct_start..track.direct_start + track.direct_count];
            for &tag in direct {
                output[tag].album_tracks += 1;
            }
        } else if target.artist == track.artist {
            for &tag in effective {
                output[tag].artist_tracks += 1;
                if artist_albums.insert((tag, track.album)) {
                    output[tag].artist_albums += 1;
                }
            }
        }
        for &seed in target_tags
            .iter()
            .filter(|seed| effective.binary_search(seed).is_ok())
        {
            *carriers.entry(seed).or_default() += 1;
            for &tag in effective {
                *pairs.entry((seed, tag)).or_default() += 1;
            }
        }
    }

    for entry in output.iter_mut() {
        if entry.album_tracks < 2 || entry.album_tracks * 2 < peers {
            entry.album_tracks = 0;
        }
        if entry.artist_tracks < 3 || entry.artist_albums < 2 {
            entry.artist_tracks = 0;
        }
    }
    for ((seed, tag), support) in pairs {
        let entry = &mut output[tag];
        if support >= 3
            && support * 5 >= carriers[&seed] * 3
            && (entry.paired_tracks < support
                || (entry.paired_tracks == support && seed < entry.seed))
        {
            entry.paired_tracks = support;
            entry.seed = seed;
        }
    }
}

#[repr(C)]
pub struct CadenceTagAlbum {
    artist: usize,
    direct_start: usize,
    direct_count: usize,
}

/// # Safety
/// The inputs and output must hold their specified number of entries. Tag
/// subranges must be within `tags` and tag IDs must be less than `output_count`.
#[no_mangle]
pub unsafe extern "C" fn cadence_album_tag_evidence(
    tracks: *const CadenceTagTrack,
    track_count: usize,
    albums: *const CadenceTagAlbum,
    album_count: usize,
    target_index: usize,
    tags: *const usize,
    tag_count: usize,
    output: *mut CadenceTagEvidence,
    output_count: usize,
) {
    if track_count == 0 || target_index >= album_count || tag_count == 0 || output_count == 0 {
        return;
    }
    let tracks = unsafe { slice::from_raw_parts(tracks, track_count) };
    let albums = unsafe { slice::from_raw_parts(albums, album_count) };
    let tags = unsafe { slice::from_raw_parts(tags, tag_count) };
    let output = unsafe { slice::from_raw_parts_mut(output, output_count) };
    let mut peers = 0;
    for track in tracks.iter().filter(|track| track.album == target_index) {
        peers += 1;
        for &tag in &tags[track.direct_start..track.direct_start + track.direct_count] {
            output[tag].album_tracks += 1;
        }
    }
    let artist = albums[target_index].artist;
    for (index, album) in albums.iter().enumerate() {
        if index != target_index && album.artist == artist {
            for &tag in &tags[album.direct_start..album.direct_start + album.direct_count] {
                output[tag].artist_albums += 1;
            }
        }
    }
    for entry in output {
        if entry.album_tracks < 2 || entry.album_tracks * 5 < peers * 3 {
            entry.album_tracks = 0;
        }
        if entry.artist_albums < 2 {
            entry.artist_albums = 0;
        }
    }
}
