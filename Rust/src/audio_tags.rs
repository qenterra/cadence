use std::{
    ffi::{c_char, CStr},
    path::Path,
    ptr,
};

use lofty::{
    config::ParseOptions,
    file::{AudioFile, FileType, TaggedFileExt},
    picture::PictureType,
    probe::Probe,
    tag::{Accessor, ItemKey, Tag},
};
use serde::Serialize;

use crate::audio_decode::{self, AudioResult};

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct AudioTags<'a> {
    codec: &'static str,
    duration: f64,
    sample_rate: Option<u32>,
    channels: Option<u8>,
    bit_depth: Option<u8>,
    bitrate: Option<u32>,
    title: Option<String>,
    album: Option<String>,
    artists: Vec<&'a str>,
    album_artist: Option<&'a str>,
    track: Option<u32>,
    disc: Option<u32>,
    year: Option<u32>,
    lyrics: Vec<&'a str>,
    replay_gain: Option<&'a str>,
    replay_peak: Option<&'a str>,
    album_replay_gain: Option<&'a str>,
    album_replay_peak: Option<&'a str>,
}

#[repr(C)]
pub struct CadenceAudioProbe {
    json: *mut u8,
    json_count: usize,
    artwork: *mut u8,
    artwork_count: usize,
}

pub(crate) fn into_ffi_bytes(bytes: Vec<u8>) -> (*mut u8, usize) {
    if bytes.is_empty() {
        return (ptr::null_mut(), 0);
    }
    let bytes = bytes.into_boxed_slice();
    let count = bytes.len();
    (Box::into_raw(bytes).cast::<u8>(), count)
}

fn audio_probe(path: &Path, properties: bool, cover: bool) -> AudioResult<(Vec<u8>, Vec<u8>)> {
    let file = Probe::open(path)?
        .guess_file_type()?
        .options(
            ParseOptions::new()
                .read_properties(properties)
                .read_cover_art(cover),
        )
        .read()?;
    let tag = file.primary_tag().or_else(|| file.first_tag());
    let codec = match file.file_type() {
        FileType::Vorbis => "Vorbis",
        FileType::Opus => "Opus",
        FileType::WavPack => "WavPack",
        FileType::Mpeg => "MP3",
        FileType::Aac => "AAC",
        FileType::Flac => "FLAC",
        _ => "",
    };
    let stream = file.properties();
    let (mut rate, mut channels) = (stream.sample_rate(), stream.channels());
    if properties
        && matches!(
            file.file_type(),
            FileType::Vorbis | FileType::Opus | FileType::WavPack
        )
    {
        audio_decode::decode(path, |sample_rate, channel_count, _| {
            rate = Some(sample_rate);
            channels = Some(u8::try_from(channel_count)?);
            Ok(false)
        })?;
    }
    let data = AudioTags {
        codec,
        duration: stream.duration().as_secs_f64(),
        sample_rate: rate,
        channels,
        bit_depth: stream.bit_depth(),
        bitrate: stream
            .audio_bitrate()
            .and_then(|rate| rate.checked_mul(1000)),
        title: tag.and_then(Tag::title).map(|value| value.into_owned()),
        album: tag.and_then(Tag::album).map(|value| value.into_owned()),
        artists: tag
            .map(|value| value.get_strings(ItemKey::TrackArtist).take(32).collect())
            .unwrap_or_default(),
        album_artist: tag.and_then(|value| value.get_string(ItemKey::AlbumArtist)),
        track: tag.and_then(Tag::track),
        disc: tag.and_then(Tag::disk),
        year: tag.and_then(Tag::date).map(|date| u32::from(date.year)),
        lyrics: tag
            .map(|value| value.get_strings(ItemKey::Lyrics).take(8).collect())
            .unwrap_or_default(),
        replay_gain: tag.and_then(|value| value.get_string(ItemKey::ReplayGainTrackGain)),
        replay_peak: tag.and_then(|value| value.get_string(ItemKey::ReplayGainTrackPeak)),
        album_replay_gain: tag.and_then(|value| value.get_string(ItemKey::ReplayGainAlbumGain)),
        album_replay_peak: tag.and_then(|value| value.get_string(ItemKey::ReplayGainAlbumPeak)),
    };
    let artwork = tag
        .and_then(|value| {
            value
                .pictures()
                .iter()
                .find(|picture| picture.pic_type() == PictureType::CoverFront)
                .or_else(|| value.pictures().first())
        })
        .map(|picture| picture.data())
        .filter(|data| data.len() <= 16 * 1024 * 1024)
        .unwrap_or_default();
    Ok((serde_json::to_vec(&data)?, artwork.to_vec()))
}

/// # Safety
/// `source` points to a live NUL-terminated path. `output` points to one
/// writable probe. Both returned byte buffers are owned by the caller.
#[no_mangle]
pub unsafe extern "C" fn cadence_probe_audio(
    source: *const c_char,
    properties: bool,
    cover: bool,
    output: *mut CadenceAudioProbe,
) -> bool {
    if source.is_null() || output.is_null() {
        return false;
    }
    let path = audio_decode::path_from_c(unsafe { CStr::from_ptr(source) });
    let Ok(Ok((json, artwork))) = std::panic::catch_unwind(|| audio_probe(path, properties, cover))
    else {
        return false;
    };
    let (json, json_count) = into_ffi_bytes(json);
    let (artwork, artwork_count) = into_ffi_bytes(artwork);
    unsafe {
        output.write(CadenceAudioProbe {
            json,
            json_count,
            artwork,
            artwork_count,
        })
    };
    true
}
