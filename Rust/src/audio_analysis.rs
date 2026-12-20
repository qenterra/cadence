use std::{
    collections::HashSet,
    ffi::{c_char, c_void, CStr},
    ptr, slice,
};

use ebur128::{EbuR128, Mode};
use rusty_chromaprint::{match_fingerprints, Configuration, Fingerprinter};
use serde::Serialize;

use crate::{
    audio_decode::{self, AudioResult, Cancel},
    audio_tags::into_ffi_bytes,
    bass::CadenceBassFilter,
};

const FINGERPRINT_SECONDS: usize = 45;
const WAVEFORM_BINS: usize = 512;
const BASS_LEVEL_LIMIT: usize = 60 * 60 * 30;
const MIN_FINGERPRINT_WORDS: usize = 55;

pub struct CadenceAudioAnalysis {
    sample_rate: u32,
    channels: usize,
    frames: u64,
    approximate_total_frames: u64,
    fingerprint_only: bool,
    fingerprint: Option<Fingerprinter>,
    fingerprint_pcm: Vec<i16>,
    interleaved: Vec<f32>,
    measurement: Option<EbuR128>,
    peaks: Vec<f32>,
    bass: Option<BassEnvelope>,
}

struct BassEnvelope {
    filter: CadenceBassFilter,
    frames_per_level: usize,
    frames_pending: usize,
    energy: f32,
    levels: Vec<f32>,
}

impl BassEnvelope {
    fn new(rate: u32, channels: usize) -> Self {
        Self {
            filter: CadenceBassFilter::new(f64::from(rate), channels),
            frames_per_level: (rate as usize).div_ceil(60),
            frames_pending: 0,
            energy: 0.0,
            levels: Vec::new(),
        }
    }

    fn flush(&mut self, channels: usize) {
        if self.frames_pending == 0 {
            return;
        }
        let rms = (self.energy / (self.frames_pending * channels) as f32).sqrt();
        self.levels
            .push(self.filter.level(rms, self.frames_pending));
        self.frames_pending = 0;
        self.energy = 0.0;
    }

    fn add(&mut self, frame: &[f32]) {
        if self.levels.len() >= BASS_LEVEL_LIMIT {
            return;
        }
        for (index, &sample) in frame.iter().enumerate() {
            self.energy += self.filter.energy(index, sample.clamp(-8.0, 8.0));
        }
        self.frames_pending += 1;
        if self.frames_pending == self.frames_per_level {
            self.flush(frame.len());
        }
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct AnalysisResult {
    duration: f64,
    loudness_lufs: Option<f64>,
    true_peak: Option<f64>,
    waveform: Vec<f32>,
    bass_levels: Vec<f32>,
    bass_rate: f64,
    fingerprint: Vec<u32>,
}

impl CadenceAudioAnalysis {
    fn new(rate: u32, channels: usize, expected: u64, fingerprint_only: bool) -> Option<Self> {
        if !(8000..=768000).contains(&rate) || !(1..=8).contains(&channels) {
            return None;
        }
        let mut fingerprinter = Fingerprinter::new(&Configuration::preset_test2());
        let fingerprint = (channels <= 2 && fingerprinter.start(rate, channels as u32).is_ok())
            .then_some(fingerprinter);
        let measurement = if !fingerprint_only && channels <= 2 {
            EbuR128::new(channels as u32, rate, Mode::I | Mode::TRUE_PEAK).ok()
        } else {
            None
        };
        Some(Self {
            sample_rate: rate,
            channels,
            frames: 0,
            approximate_total_frames: expected.max(1),
            fingerprint_only,
            fingerprint,
            fingerprint_pcm: Vec::new(),
            interleaved: Vec::new(),
            measurement,
            peaks: if fingerprint_only {
                Vec::new()
            } else {
                vec![0.0; WAVEFORM_BINS]
            },
            bass: (!fingerprint_only).then(|| BassEnvelope::new(rate, channels)),
        })
    }

    fn add(&mut self, samples: &[f32]) {
        let frames = samples.len() / self.channels;
        let fingerprint_frames = (self.sample_rate as usize * FINGERPRINT_SECONDS)
            .saturating_sub(self.frames as usize)
            .min(frames);
        if let Some(fingerprinter) = &mut self.fingerprint {
            if fingerprint_frames > 0 {
                self.fingerprint_pcm.clear();
                self.fingerprint_pcm.extend(
                    samples[..fingerprint_frames * self.channels]
                        .iter()
                        .map(|&sample| (sample.clamp(-1.0, 1.0) * 32767.0) as i16),
                );
                fingerprinter.consume(&self.fingerprint_pcm);
            }
        }
        if !self.fingerprint_only {
            if let Some(measurement) = &mut self.measurement {
                if measurement.add_frames_f32(samples).is_err() {
                    self.measurement = None;
                }
            }
            if let Some(bass) = &mut self.bass {
                for (offset, frame) in samples.chunks_exact(self.channels).enumerate() {
                    let position =
                        (self.frames + offset as u64).min(self.approximate_total_frames - 1);
                    let bin = (u128::from(position) * WAVEFORM_BINS as u128
                        / u128::from(self.approximate_total_frames))
                        as usize;
                    for &sample in frame {
                        self.peaks[bin] = self.peaks[bin].max(sample.abs().min(1.0));
                    }
                    bass.add(frame);
                }
            }
        }
        self.frames += frames as u64;
    }

    fn read_planar(&mut self, buffers: &[*const f32], frames: usize) {
        let mut samples = std::mem::take(&mut self.interleaved);
        samples.clear();
        samples.reserve(frames * self.channels);
        for frame in 0..frames {
            for &channel in buffers {
                // Buffer lifetime and sample counts are guaranteed by cadence_analysis_add.
                let input = unsafe { *channel.add(frame) };
                samples.push(if input.is_finite() { input } else { 0.0 });
            }
        }
        self.add(&samples);
        self.interleaved = samples;
    }

    fn finish(&mut self) -> AnalysisResult {
        let fingerprint = self
            .fingerprint
            .take()
            .map(|mut fingerprinter| {
                fingerprinter.finish();
                let words = fingerprinter.fingerprint();
                if usable_fingerprint(words) {
                    words.to_vec()
                } else {
                    Vec::new()
                }
            })
            .unwrap_or_default();
        let (bass_levels, bass_rate) = self
            .bass
            .take()
            .map(|mut bass| {
                bass.flush(self.channels);
                (
                    bass.levels,
                    f64::from(self.sample_rate) / bass.frames_per_level as f64,
                )
            })
            .unwrap_or_default();
        let loudness_lufs = self
            .measurement
            .as_ref()
            .and_then(|measurement| measurement.loudness_global().ok())
            .filter(|value| value.is_finite());
        let true_peak = self.measurement.as_ref().and_then(|measurement| {
            (0..self.channels as u32)
                .filter_map(|channel| measurement.true_peak(channel).ok())
                .filter(|value| value.is_finite())
                .reduce(f64::max)
        });
        AnalysisResult {
            duration: self.frames as f64 / f64::from(self.sample_rate),
            loudness_lufs,
            true_peak,
            waveform: std::mem::take(&mut self.peaks),
            bass_levels,
            bass_rate,
            fingerprint,
        }
    }
}

fn usable_fingerprint(words: &[u32]) -> bool {
    words.len() >= MIN_FINGERPRINT_WORDS && words.iter().collect::<HashSet<_>>().len() >= 12
}

fn fingerprints_match(first: &[u32], second: &[u32]) -> bool {
    let count = first.len().min(second.len());
    if count < MIN_FINGERPRINT_WORDS || first.len().max(second.len()) > 512 {
        return false;
    }
    match_fingerprints(first, second, &Configuration::preset_test2()).is_ok_and(|segments| {
        segments.iter().any(|segment| {
            segment.items_count >= (count * 2 / 3).max(MIN_FINGERPRINT_WORDS)
                && segment.score <= 5.0
        })
    })
}

fn from_path(
    path: &std::path::Path,
    seconds: f64,
    fingerprint_only: bool,
    cancel: Cancel,
) -> AudioResult<AnalysisResult> {
    let mut analysis = None;
    audio_decode::decode(path, |rate, channels, samples| {
        audio_decode::check_cancel(cancel)?;
        let state = match analysis.as_mut() {
            Some(state) => state,
            None => analysis.insert(
                CadenceAudioAnalysis::new(
                    rate,
                    channels,
                    (seconds * f64::from(rate)) as u64,
                    fingerprint_only,
                )
                .ok_or("Unsupported analysis format")?,
            ),
        };
        if state.sample_rate != rate || state.channels != channels {
            return Err("Audio format changed during analysis".into());
        }
        let end = if fingerprint_only {
            let remaining =
                (rate as usize * FINGERPRINT_SECONDS).saturating_sub(state.frames as usize);
            samples.len().min(remaining * channels)
        } else {
            samples.len()
        };
        state.add(&samples[..end]);
        Ok(!fingerprint_only || state.frames < u64::from(rate) * FINGERPRINT_SECONDS as u64)
    })?;
    analysis
        .map(|mut state| state.finish())
        .ok_or_else(|| "No audio analyzed".into())
}

#[no_mangle]
pub extern "C" fn cadence_analysis_create(
    rate: u32,
    channels: usize,
    frames: u64,
    fingerprint_only: bool,
) -> *mut CadenceAudioAnalysis {
    CadenceAudioAnalysis::new(rate, channels, frames, fingerprint_only)
        .map_or(ptr::null_mut(), |state| Box::into_raw(Box::new(state)))
}

/// # Safety
/// `state` is live and exclusively owned. Each of its Float32 channel
/// pointers is valid for `frames` entries.
#[no_mangle]
pub unsafe extern "C" fn cadence_analysis_add(
    state: *mut CadenceAudioAnalysis,
    buffers: *const c_void,
    frames: usize,
) {
    if state.is_null() || buffers.is_null() || !(1..=16384).contains(&frames) {
        return;
    }
    let state = unsafe { &mut *state };
    let channels = unsafe { slice::from_raw_parts(buffers.cast::<*const f32>(), state.channels) };
    state.read_planar(channels, frames);
}

/// # Safety
/// `state` is live and exclusive. `count` points to a writable length.
/// The returned buffer is owned by the caller.
#[no_mangle]
pub unsafe extern "C" fn cadence_analysis_finish(
    state: *mut CadenceAudioAnalysis,
    count: *mut usize,
) -> *mut u8 {
    if state.is_null() || count.is_null() {
        return ptr::null_mut();
    }
    let result = unsafe { &mut *state }.finish();
    encode_result(&result, count)
}

fn encode_result(result: &AnalysisResult, count: *mut usize) -> *mut u8 {
    let (bytes, length) = into_ffi_bytes(serde_json::to_vec(result).unwrap_or_default());
    unsafe { count.write(length) };
    bytes
}

/// # Safety
/// A non-null `state` comes from `cadence_analysis_create` and is freed once.
#[no_mangle]
pub unsafe extern "C" fn cadence_analysis_free(state: *mut CadenceAudioAnalysis) {
    if !state.is_null() {
        drop(unsafe { Box::from_raw(state) });
    }
}

/// # Safety
/// `path` points to a live NUL-terminated string. `count` is a writable length.
/// The returned buffer is owned by the caller.
#[no_mangle]
pub unsafe extern "C" fn cadence_analysis_file(
    path: *const c_char,
    duration: f64,
    fingerprint_only: bool,
    count: *mut usize,
    cancel: Cancel,
) -> *mut u8 {
    if path.is_null() || count.is_null() {
        return ptr::null_mut();
    }
    let path = audio_decode::path_from_c(unsafe { CStr::from_ptr(path) });
    let Ok(Ok(result)) =
        std::panic::catch_unwind(|| from_path(path, duration, fingerprint_only, cancel))
    else {
        return ptr::null_mut();
    };
    encode_result(&result, count)
}

/// # Safety
/// Both pointers describe borrowed arrays of the stated lengths.
#[no_mangle]
pub unsafe extern "C" fn cadence_fingerprints_match(
    first: *const u32,
    first_count: usize,
    second: *const u32,
    second_count: usize,
) -> bool {
    if first.is_null() || second.is_null() || first_count > 512 || second_count > 512 {
        return false;
    }
    fingerprints_match(
        unsafe { slice::from_raw_parts(first, first_count) },
        unsafe { slice::from_raw_parts(second, second_count) },
    )
}

/// # Safety
/// `state` must point to a live analysis, or be null.
#[no_mangle]
pub unsafe extern "C" fn cadence_analysis_bass_count(state: *const CadenceAudioAnalysis) -> usize {
    unsafe { state.as_ref() }
        .and_then(|state| state.bass.as_ref())
        .map_or(0, |bass| bass.levels.len())
}

/// # Safety
/// `state` must point to a live analysis. `output` must have room for `count`
/// Float32 values and must not alias `state`.
#[no_mangle]
pub unsafe extern "C" fn cadence_analysis_copy_bass(
    state: *const CadenceAudioAnalysis,
    output: *mut f32,
    count: usize,
) -> f64 {
    let Some(state) = (unsafe { state.as_ref() }) else {
        return 0.0;
    };
    let Some(bass) = state.bass.as_ref() else {
        return 0.0;
    };
    if output.is_null() || count != bass.levels.len() {
        return 0.0;
    }
    unsafe { ptr::copy_nonoverlapping(bass.levels.as_ptr(), output, count) };
    f64::from(state.sample_rate) / bass.frames_per_level as f64
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f32::consts::TAU;

    #[test]
    fn one_pass_measures_loudness_peak_waveform_and_bass() {
        let rate = 16000;
        let frames = rate * 2;
        let mut analysis = CadenceAudioAnalysis::new(rate, 1, u64::from(frames), false).unwrap();
        let samples: Vec<_> = (0..frames)
            .map(|frame| (frame as f32 * TAU * 80.0 / rate as f32).sin() * 0.25)
            .collect();
        for buffer in samples.chunks(4096) {
            analysis.add(buffer);
        }
        let result = analysis.finish();
        assert_eq!(result.duration, 2.0);
        assert!(result
            .loudness_lufs
            .is_some_and(|level| (-23.0..-9.0).contains(&level)));
        assert!(result
            .true_peak
            .is_some_and(|peak| (0.24..0.26).contains(&peak)));
        assert_eq!(result.waveform.len(), WAVEFORM_BINS);
        assert!(result
            .waveform
            .iter()
            .all(|&peak| peak > 0.15 && peak <= 0.25));
        assert_eq!(
            result.bass_levels.len(),
            (frames as usize).div_ceil((rate as usize).div_ceil(60))
        );
        assert!(result.bass_levels.iter().any(|&value| value > 0.1));
        assert!(result.fingerprint.is_empty());
    }
}
