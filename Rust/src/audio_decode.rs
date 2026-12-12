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
    formats::{probe::Hint, TrackType},
    io::{MediaSourceStream, MediaSourceStreamOptions},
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
    if source
        .extension()
        .is_some_and(|ext| ext.eq_ignore_ascii_case("wv"))
    {
        return decode_wavpack(source, receive);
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
        if !receive(spec.rate(), channels, &interleaved[start..end])? {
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
    mut receive: impl FnMut(u32, usize, &[f32]) -> AudioResult<bool>,
) -> AudioResult<()> {
    let mut file = BufReader::new(File::open(source)?);
    let mut block = Vec::new();
    let mut pcm = Vec::new();
    let mut header_bytes = [0; 32];
    let mut frames = 0u64;
    let mut total_frames = None;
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
        frames += u64::from(header.block_samples);
        if !receive(audio.sample_rate, audio.channels as usize, &pcm)? {
            return Ok(());
        }
    }
    if frames > 0 && total_frames.is_none_or(|total| total == frames) {
        Ok(())
    } else {
        Err("Missing or incomplete WavPack audio".into())
    }
}

const WAV_HEADER_BYTES: u32 = 44;
const MAX_PCM_BYTES: u32 = 2 * 1024 * 1024 * 1024;

fn wav_header(rate: u32, channels: u16, bytes: u32) -> [u8; WAV_HEADER_BYTES as usize] {
    let mut header = [0; WAV_HEADER_BYTES as usize];
    header[..4].copy_from_slice(b"RIFF");
    header[4..8].copy_from_slice(&(bytes + WAV_HEADER_BYTES - 8).to_le_bytes());
    header[8..16].copy_from_slice(b"WAVEfmt ");
    header[16..20].copy_from_slice(&16u32.to_le_bytes());
    header[20..22].copy_from_slice(&3u16.to_le_bytes());
    header[22..24].copy_from_slice(&channels.to_le_bytes());
    header[24..28].copy_from_slice(&rate.to_le_bytes());
    header[28..32].copy_from_slice(&(rate * u32::from(channels) * 4).to_le_bytes());
    header[32..34].copy_from_slice(&(channels * 4).to_le_bytes());
    header[34..36].copy_from_slice(&32u16.to_le_bytes());
    header[36..40].copy_from_slice(b"data");
    header[40..44].copy_from_slice(&bytes.to_le_bytes());
    header
}

pub(crate) fn render_wav(source: &Path, target: &Path, cancel: Cancel) -> AudioResult<()> {
    check_cancel(cancel)?;
    let file = OpenOptions::new()
        .create_new(true)
        .write(true)
        .open(target)?;
    let mut output = BufWriter::new(file);
    output.write_all(&[0; WAV_HEADER_BYTES as usize])?;
    let mut format = None;
    let mut byte_count = 0u32;
    decode(source, |rate, channels, samples| {
        check_cancel(cancel)?;
        if !(8000..=768000).contains(&rate) || !(1..=8).contains(&channels) {
            return Err("Unsupported PCM format".into());
        }
        if *format.get_or_insert((rate, channels)) != (rate, channels) {
            return Err("Audio format changed during decoding".into());
        }
        byte_count = byte_count
            .checked_add(u32::try_from(
                samples.len().checked_mul(4).ok_or("PCM overflow")?,
            )?)
            .filter(|&value| value <= MAX_PCM_BYTES)
            .ok_or("Decoded PCM exceeds the playback cache limit")?;
        for sample in samples {
            let finite = if sample.is_finite() { *sample } else { 0.0 };
            output.write_all(&finite.to_le_bytes())?;
        }
        Ok(true)
    })?;
    let (rate, channels) = format.ok_or("Missing decoded PCM")?;
    output.seek(SeekFrom::Start(0))?;
    output.write_all(&wav_header(rate, channels as u16, byte_count))?;
    output.flush()?;
    Ok(())
}

/// # Safety
/// Both paths point to live NUL-terminated strings. The target must be a new
/// temporary file. The optional callback may be called on the calling thread.
#[no_mangle]
pub unsafe extern "C" fn cadence_render_pcm(
    source: *const c_char,
    target: *const c_char,
    cancel: Cancel,
) -> bool {
    if source.is_null() || target.is_null() {
        return false;
    }
    let source = path_from_c(unsafe { CStr::from_ptr(source) });
    let target = path_from_c(unsafe { CStr::from_ptr(target) });
    std::panic::catch_unwind(|| render_wav(source, target, cancel).is_ok()).unwrap_or(false)
}
