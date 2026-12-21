use std::{
    ffi::{c_char, CStr},
    fs::{File, OpenOptions},
    io::{self, BufReader, BufWriter, Read, Seek, SeekFrom, Write},
    os::unix::ffi::OsStrExt,
    path::Path,
    sync::OnceLock,
};

use symphonia::core::{
    audio::GenericAudioBufferRef,
    codecs::audio::well_known::CODEC_ID_OPUS,
    codecs::registry::CodecRegistry,
    formats::{probe::Hint, SeekMode, SeekTo, TrackType},
    io::{MediaSourceStream, MediaSourceStreamOptions},
    units::Time,
};

pub(crate) type AudioResult<T> = Result<T, Box<dyn std::error::Error>>;
pub(crate) type Cancel = Option<extern "C" fn() -> bool>;

pub(crate) fn path_from_c(path: &CStr) -> &Path {
    Path::new(std::ffi::OsStr::from_bytes(path.to_bytes()))
}

pub(crate) fn check_cancel(cancel: Cancel) -> io::Result<()> {
    if cancel.is_some_and(|check| check()) {
        Err(io::Error::from(io::ErrorKind::Interrupted))
    } else {
        Ok(())
    }
}

pub(crate) fn decode(
    source: &Path,
    mut receive: impl FnMut(u32, usize, &[f32]) -> AudioResult<bool>,
) -> AudioResult<()> {
    decode_at(source, 0.0, true, &mut receive)
}

fn decode_at(
    source: &Path,
    start_seconds: f64,
    try_seek: bool,
    receive: &mut dyn FnMut(u32, usize, &[f32]) -> AudioResult<bool>,
) -> AudioResult<()> {
    if source
        .extension()
        .is_some_and(|ext| ext.eq_ignore_ascii_case("wv"))
    {
        return decode_wavpack(source, start_seconds, receive);
    }
    static CODECS: OnceLock<CodecRegistry> = OnceLock::new();
    let codecs = CODECS.get_or_init(|| {
        let mut registry = CodecRegistry::new();
        symphonia::default::register_enabled_codecs(&mut registry);
        registry.register_audio_decoder::<symphonia_opus::OpusDecoder>();
        registry
    });
    let stream = MediaSourceStream::new(
        Box::new(File::open(source)?),
        MediaSourceStreamOptions::default(),
    );
    let mut format = symphonia::default::get_probe().probe(
        &Hint::new(),
        stream,
        Default::default(),
        Default::default(),
    )?;
    let track = format
        .default_track(TrackType::Audio)
        .ok_or("Missing audio track")?;
    let track_id = track.id;
    let params = track
        .codec_params
        .as_ref()
        .and_then(|params| params.audio())
        .ok_or("Missing codec parameters")?;
    let mut decoder = codecs.make_audio_decoder(params, &Default::default())?;
    let trim_opus = params.codec == CODEC_ID_OPUS;
    let mut opus_delay = track.delay.unwrap_or(0) as usize;
    let mut remaining = start_seconds;
    if try_seek && start_seconds >= 1.0 {
        if let Some(time_base) = track.time_base {
            let from = (start_seconds - 0.12).max(0.0);
            let origin = time_base.calc_time_saturating(track.start_ts).as_secs_f64();
            let position = Time::try_from_secs_f64(from + origin).ok_or("Invalid seek time")?;
            match format.seek(
                SeekMode::Accurate,
                SeekTo::Time {
                    time: position,
                    track_id: Some(track_id),
                },
            ) {
                Ok(seek) => {
                    let actual =
                        time_base.calc_time_saturating(seek.actual_ts).as_secs_f64() - origin;
                    if actual > start_seconds {
                        return decode_at(source, start_seconds, false, receive);
                    }
                    remaining = (start_seconds - actual).max(0.0);
                    // The demuxer's Opus granule clock includes pre-skip; our
                    // caller seeks in audible PCM (RFC 7845 §4.3). Keep the
                    // header delay in the discard budget even after a seek.
                }
                Err(_) => return decode_at(source, start_seconds, false, receive),
            }
        }
    }
    let mut skip_frames = None;
    let mut interleaved = Vec::<f32>::new();
    let mut found = false;
    while let Some(packet) = format.next_packet()? {
        if packet.track_id != track_id {
            continue;
        }
        let audio: GenericAudioBufferRef<'_> = decoder.decode(&packet)?;
        if audio.samples_interleaved() == 0 {
            continue;
        }
        let spec = audio.spec();
        let channels = spec.channels().count();
        interleaved.resize(audio.samples_interleaved(), 0.0);
        audio.copy_to_slice_interleaved(&mut interleaved);
        // The Vorbis decoder trims its own output. The Opus adapter exposes raw
        // packet samples and the demuxer provides the pre-skip and end padding.
        let (start, end) = if trim_opus {
            let skip = (packet.trim_start.get() as usize).max(opus_delay);
            let start = (skip * channels).min(interleaved.len());
            opus_delay = opus_delay.saturating_sub(start / channels);
            let end = interleaved
                .len()
                .saturating_sub(packet.trim_end.get() as usize * channels);
            (start, end.max(start))
        } else {
            (0, interleaved.len())
        };
        if start == end {
            continue;
        }
        found = true;
        let skip =
            skip_frames.get_or_insert_with(|| (remaining * f64::from(spec.rate())).round() as u64);
        let discard = (*skip).min(((end - start) / channels) as u64);
        *skip -= discard;
        let offset = start + discard as usize * channels;
        if !receive(spec.rate(), channels, &interleaved[offset..end])? {
            break;
        }
    }
    if found {
        Ok(())
    } else {
        Err("No decodable audio frames".into())
    }
}

fn decode_wavpack(
    source: &Path,
    start_seconds: f64,
    mut receive: impl FnMut(u32, usize, &[f32]) -> AudioResult<bool>,
) -> AudioResult<()> {
    let mut file = BufReader::new(File::open(source)?);
    let mut block = Vec::new();
    let mut pcm = Vec::new();
    let mut header_bytes = [0; 32];
    let mut frames = 0u64;
    let mut total_frames = None;
    let mut target_frame = None;
    loop {
        if file.read(&mut header_bytes[..1])? == 0 {
            break;
        }
        file.read_exact(&mut header_bytes[1..4])?;
        if frames > 0 && (&header_bytes[..4] == b"APET" || &header_bytes[..3] == b"TAG") {
            break;
        }
        file.read_exact(&mut header_bytes[4..])?;
        let header = wavicle::BlockHeader::parse(&header_bytes)?;
        if frames == 0 {
            total_frames = header.total_samples;
        }
        if let Some(rate) = header.flags.sample_rate() {
            let target = *target_frame
                .get_or_insert_with(|| (start_seconds * f64::from(rate)).round() as u64);
            let end = header.block_index + u64::from(header.block_samples);
            if header.block_samples > 0 && end <= target {
                if header.block_index != frames || header.flags.0 & 0x1800 != 0x1800 {
                    return Err("Unsupported WavPack channel layout or block sequence".into());
                }
                file.seek(SeekFrom::Current((header.block_len() - 32) as i64))?;
                frames = end;
                if !receive(rate, 0, &[])? {
                    return Ok(());
                }
                continue;
            }
        }
        block.resize(header.block_len(), 0);
        block[..32].copy_from_slice(&header_bytes);
        file.read_exact(&mut block[32..])?;
        if header.block_samples == 0 {
            continue;
        }
        if header.block_index != frames || header.flags.0 & 0x1800 != 0x1800 {
            return Err("Unsupported WavPack channel layout or block sequence".into());
        }
        let audio = wavicle::decode_stream(&block)?;
        pcm.clear();
        let scale = 2.0_f32.powi(1 - audio.bits_per_sample as i32);
        pcm.extend(audio.samples.into_iter().map(|sample| {
            if audio.is_float {
                f32::from_bits(sample as u32)
            } else {
                sample as f32 * scale
            }
        }));
        let target = *target_frame
            .get_or_insert_with(|| (start_seconds * f64::from(audio.sample_rate)).round() as u64);
        let offset = target
            .saturating_sub(frames)
            .min(u64::from(header.block_samples)) as usize
            * audio.channels as usize;
        frames += u64::from(header.block_samples);
        if !receive(audio.sample_rate, audio.channels as usize, &pcm[offset..])? {
            return Ok(());
        }
    }
    if frames > 0 && total_frames.is_none_or(|total| total == frames) {
        Ok(())
    } else {
        Err("Missing or incomplete WavPack audio".into())
    }
}

struct StreamChunk {
    rate: u32,
    channels: usize,
    samples: Vec<f32>,
}

pub struct CadencePCMStream {
    receiver: std::sync::mpsc::Receiver<Option<StreamChunk>>,
    cancelled: std::sync::Arc<std::sync::atomic::AtomicBool>,
}

const STREAM_FRAMES: usize = 8192;

fn send_pcm(
    source: &Path,
    start_seconds: f64,
    sender: &std::sync::mpsc::SyncSender<Option<StreamChunk>>,
    cancelled: &std::sync::atomic::AtomicBool,
) -> AudioResult<()> {
    let mut format = None;
    let mut pending = Vec::new();
    let mut connected = true;
    decode_at(
        source,
        start_seconds,
        true,
        &mut |rate, channels, samples| {
            if cancelled.load(std::sync::atomic::Ordering::Relaxed) {
                connected = false;
                return Ok(false);
            }
            if samples.is_empty() {
                return Ok(true);
            }
            if !(8000..=768000).contains(&rate) || !(1..=8).contains(&channels) {
                return Err("Unsupported PCM format".into());
            }
            let format = format.get_or_insert((rate, channels));
            if *format != (rate, channels) {
                return Err("Audio format changed during decoding".into());
            }
            let mut samples = samples;
            while !samples.is_empty() {
                let count = (STREAM_FRAMES * channels - pending.len()).min(samples.len());
                pending.extend(samples[..count].iter().map(|&sample| {
                    if sample.is_finite() {
                        sample
                    } else {
                        0.0
                    }
                }));
                samples = &samples[count..];
                if pending.len() == STREAM_FRAMES * channels
                    && sender
                        .send(Some(StreamChunk {
                            rate,
                            channels,
                            samples: std::mem::take(&mut pending),
                        }))
                        .is_err()
                {
                    connected = false;
                    return Ok(false);
                }
            }
            Ok(true)
        },
    )?;
    if connected && !pending.is_empty() {
        let (rate, channels) = format.ok_or("Missing PCM format")?;
        let _ = sender.send(Some(StreamChunk {
            rate,
            channels,
            samples: pending,
        }));
    }
    Ok(())
}

/// # Safety
/// `source` must be a live nul-terminated string. Close the returned handle once after the last read.
#[no_mangle]
pub unsafe extern "C" fn cadence_pcm_stream_open(
    source: *const c_char,
    start_seconds: f64,
) -> *mut CadencePCMStream {
    if source.is_null() || !start_seconds.is_finite() {
        return std::ptr::null_mut();
    }
    let source = path_from_c(unsafe { CStr::from_ptr(source) }).to_owned();
    let (sender, receiver) = std::sync::mpsc::sync_channel(4);
    let cancelled = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let worker_cancelled = cancelled.clone();
    if std::thread::Builder::new()
        .name("cadence-pcm".into())
        .spawn(move || {
            let decoded = std::panic::catch_unwind(|| {
                send_pcm(&source, start_seconds, &sender, &worker_cancelled)
            });
            if !matches!(decoded, Ok(Ok(()))) {
                let _ = sender.send(None);
            }
        })
        .is_err()
    {
        return std::ptr::null_mut();
    }
    Box::into_raw(Box::new(CadencePCMStream {
        receiver,
        cancelled,
    }))
}

/// # Safety
/// `output` must contain `channels` nonoverlapping writable planes of `capacity` samples.
/// The handle must remain live and reads on it must be serialized.
/// Returns the number of frames written, zero at EOF, or a negative error status.
#[no_mangle]
pub unsafe extern "C" fn cadence_pcm_stream_read_planar(
    stream: *mut CadencePCMStream,
    output: *const std::ffi::c_void,
    capacity: usize,
    rate: u32,
    channels: usize,
) -> i32 {
    if stream.is_null() || output.is_null() || !(1..=8).contains(&channels) {
        return -1;
    }
    let stream = unsafe { &*stream };
    let chunk = match stream.receiver.recv() {
        Ok(Some(chunk)) if chunk.rate == rate && chunk.channels == channels => chunk,
        Err(_) => return 0,
        _ => return -1,
    };
    let frames = chunk.samples.len() / channels;
    if frames > capacity || !chunk.samples.len().is_multiple_of(channels) {
        return -1;
    }
    let planes = unsafe { std::slice::from_raw_parts(output.cast::<*mut f32>(), channels) };
    if planes.iter().any(|plane| plane.is_null()) {
        return -1;
    }
    for (channel, &plane) in planes.iter().enumerate() {
        let target = unsafe { std::slice::from_raw_parts_mut(plane, frames) };
        let source = chunk.samples.iter().skip(channel).step_by(channels);
        for (frame, sample) in target.iter_mut().zip(source) {
            *frame = *sample;
        }
    }
    frames as i32
}

/// # Safety
/// The handle must remain live while cancellation is signalled.
#[no_mangle]
pub unsafe extern "C" fn cadence_pcm_stream_cancel(stream: *mut CadencePCMStream) {
    if let Some(stream) = unsafe { stream.as_ref() } {
        stream
            .cancelled
            .store(true, std::sync::atomic::Ordering::Relaxed);
    }
}

/// # Safety
/// Close only a handle from cadence_pcm_stream_open, after all reads finish.
#[no_mangle]
pub unsafe extern "C" fn cadence_pcm_stream_close(stream: *mut CadencePCMStream) {
    if !stream.is_null() {
        drop(unsafe { Box::from_raw(stream) });
    }
}

#[cfg(test)]
mod streaming_tests {
    use super::*;

    #[test]
    fn planar_stream_keeps_channel_order_and_reports_eof() {
        let (sender, receiver) = std::sync::mpsc::sync_channel(1);
        sender
            .send(Some(StreamChunk {
                rate: 44_100,
                channels: 2,
                samples: vec![0.1, 0.4, 0.2, 0.5, 0.3, 0.6],
            }))
            .unwrap();
        drop(sender);
        let mut stream = CadencePCMStream {
            receiver,
            cancelled: std::sync::Arc::default(),
        };
        let (mut left, mut right) = ([0.0_f32; 3], [0.0_f32; 3]);
        let planes = [left.as_mut_ptr(), right.as_mut_ptr()];
        let output = planes.as_ptr().cast();
        assert_eq!(
            unsafe { cadence_pcm_stream_read_planar(&mut stream, output, 3, 44_100, 2) },
            3
        );
        assert_eq!(left, [0.1, 0.2, 0.3]);
        assert_eq!(right, [0.4, 0.5, 0.6]);
        assert_eq!(
            unsafe { cadence_pcm_stream_read_planar(&mut stream, output, 3, 44_100, 2) },
            0
        );
    }
}

fn caf_header(rate: u32, channels: u32, bytes: i64) -> [u8; 68] {
    let mut header = [0; 68];
    header[..4].copy_from_slice(b"caff");
    header[4..6].copy_from_slice(&1u16.to_be_bytes());
    header[8..12].copy_from_slice(b"desc");
    header[12..20].copy_from_slice(&32i64.to_be_bytes());
    header[20..28].copy_from_slice(&f64::from(rate).to_be_bytes());
    header[28..32].copy_from_slice(b"lpcm");
    header[32..36].copy_from_slice(&3u32.to_be_bytes());
    header[36..40].copy_from_slice(&(channels * 4).to_be_bytes());
    header[40..44].copy_from_slice(&1u32.to_be_bytes());
    header[44..48].copy_from_slice(&channels.to_be_bytes());
    header[48..52].copy_from_slice(&32u32.to_be_bytes());
    header[52..56].copy_from_slice(b"data");
    header[56..64].copy_from_slice(&bytes.to_be_bytes());
    header
}

fn render_caf(source: &Path, target: &Path, cancel: Cancel) -> AudioResult<()> {
    check_cancel(cancel)?;
    let mut output = BufWriter::new(
        OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(target)?,
    );
    output.write_all(&[0; 68])?;
    let mut format = None;
    let mut data_bytes = 4i64;
    let mut bytes = Vec::new();
    decode(source, |rate, channels, samples| {
        check_cancel(cancel)?;
        if !(8000..=768000).contains(&rate) || !(1..=8).contains(&channels) {
            return Err("Unsupported PCM format".into());
        }
        if *format.get_or_insert((rate, channels)) != (rate, channels) {
            return Err("Audio format changed during decoding".into());
        }
        bytes.clear();
        bytes.extend(
            samples
                .iter()
                .flat_map(|&sample| (if sample.is_finite() { sample } else { 0.0 }).to_le_bytes()),
        );
        data_bytes = data_bytes
            .checked_add(bytes.len() as i64)
            .ok_or("PCM overflow")?;
        output.write_all(&bytes)?;
        Ok(true)
    })?;
    let (rate, channels) = format.ok_or("Missing decoded PCM")?;
    output.seek(SeekFrom::Start(0))?;
    output.write_all(&caf_header(rate, channels as u32, data_bytes))?;
    output.flush()?;
    Ok(())
}

/// # Safety
/// Both paths point to live NUL-terminated strings. The target must be a new temporary file.
#[no_mangle]
pub unsafe extern "C" fn cadence_render_caf(
    source: *const c_char,
    target: *const c_char,
    cancel: Cancel,
) -> bool {
    if source.is_null() || target.is_null() {
        return false;
    }
    let source = path_from_c(unsafe { CStr::from_ptr(source) });
    let target = path_from_c(unsafe { CStr::from_ptr(target) });
    std::panic::catch_unwind(|| render_caf(source, target, cancel).is_ok()).unwrap_or(false)
}

#[cfg(test)]
mod opus_seek_tests {
    use super::*;

    fn samples(path: &Path, seconds: f64) -> Vec<f32> {
        let mut audio = Vec::new();
        decode_at(path, seconds, true, &mut |rate, channels, pcm| {
            assert_eq!((rate, channels), (48000, 1));
            audio.extend_from_slice(pcm);
            Ok(true)
        })
        .unwrap();
        audio
    }

    #[test]
    fn seeks_keep_the_audible_frame_origin_for_opus() {
        // Original 2.375 s mono chirp, libopus 12 kb/s, 48 kHz, pre-skip 312.
        // Generated with FFmpeg's aevalsrc, not taken from a music recording.
        let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/seek-chirp.opus");
        let all = samples(&path, 0.0);
        assert_eq!(all.len(), 114000);
        for frame in [1, 23760, 47999, 48000, 54000, 94800, 113700, 113999] {
            let tail = samples(&path, frame as f64 / 48000.0);
            assert_eq!(
                tail.len(),
                all.len() - frame,
                "seek to audible frame {frame}"
            );
            // Opus is stateful; preroll converges but does not promise identical
            // floating samples. Compare waveform alignment after the warm-up.
            if tail.len() >= 8192 && frame >= 48000 {
                let error = |index: usize| {
                    (4096..8192)
                        .map(|i| (tail[i] - all[index + i]).abs())
                        .sum::<f32>()
                };
                assert!(
                    error(frame) < error(frame - 120) && error(frame) < error(frame - 312),
                    "decoded waveform is shifted at frame {frame}"
                );
            }
        }
    }
}
