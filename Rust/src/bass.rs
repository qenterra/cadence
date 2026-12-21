//! Offline PCM bass analysis adapted from QenTerraAudioAnalysis v1.0.2.
//! Copyright (c) 2026 Nikita Melnychenko (QenTerra), MIT License.

use std::{ffi::c_void, ptr, slice};

struct Biquad {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
    z1: f32,
    z2: f32,
}

impl Biquad {
    fn new(rate: f64, cutoff: f64, high_pass: bool) -> Self {
        let omega = 2.0 * std::f64::consts::PI * cutoff.min(rate * 0.45) / rate;
        let cosine = omega.cos();
        let alpha = omega.sin() / (2.0 * 0.5_f64.sqrt());
        let a0 = 1.0 + alpha;
        let (outer, middle) = if high_pass {
            let sum = 1.0 + cosine;
            (sum / 2.0, -sum)
        } else {
            let difference = 1.0 - cosine;
            (difference / 2.0, difference)
        };
        Self {
            b0: (outer / a0) as f32,
            b1: (middle / a0) as f32,
            b2: (outer / a0) as f32,
            a1: (-2.0 * cosine / a0) as f32,
            a2: ((1.0 - alpha) / a0) as f32,
            z1: 0.0,
            z2: 0.0,
        }
    }

    fn sample(&mut self, input: f32) -> f32 {
        let output = input * self.b0 + self.z1;
        self.z1 = input * self.b1 - output * self.a1 + self.z2;
        self.z2 = input * self.b2 - output * self.a2;
        output
    }
}

pub struct CadenceBassFilter {
    filters: Vec<(Biquad, Biquad)>,
    rate: f64,
    reference: Option<f32>,
    envelope: f32,
}

impl CadenceBassFilter {
    pub(crate) fn new(rate: f64, channels: usize) -> Self {
        Self {
            filters: (0..channels)
                .map(|_| {
                    (
                        Biquad::new(rate, 32.0, true),
                        Biquad::new(rate, 160.0, false),
                    )
                })
                .collect(),
            rate,
            reference: None,
            envelope: 0.0,
        }
    }

    pub(crate) fn energy(&mut self, channel: usize, input: f32) -> f32 {
        let (high_pass, low_pass) = &mut self.filters[channel];
        low_pass.sample(high_pass.sample(input)).powi(2)
    }

    pub(crate) fn level(&mut self, rms: f32, frames: usize) -> f32 {
        let mut normalized = 0.0;
        if rms.is_finite() && rms > 0.002 {
            let reference = if let Some(previous) = self.reference {
                let duration = if rms > previous { 2.0 } else { 4.0 };
                let smoothing = (1.0 - (-(frames as f64) / self.rate / duration).exp()) as f32;
                (previous + (rms - previous) * smoothing).max(0.006)
            } else {
                (rms * 0.65).max(0.006)
            };
            self.reference = Some(reference);
            normalized = ((rms / reference - 0.45) / 1.3).clamp(0.0, 1.0);
        }
        let smoothing = if normalized > self.envelope {
            0.72
        } else {
            0.12
        };
        self.envelope += (normalized - self.envelope) * smoothing;
        self.envelope
    }
}

#[no_mangle]
pub extern "C" fn cadence_bass_create(rate: f64, channels: usize) -> *mut CadenceBassFilter {
    if !(1..=64).contains(&channels) || !rate.is_finite() || rate <= 0.0 {
        return ptr::null_mut();
    }
    Box::into_raw(Box::new(CadenceBassFilter::new(rate.max(1.0), channels)))
}

/// # Safety
/// `state` is an exclusive live filter. `channel_buffers` points to one buffer
/// pointer per channel; each channel has `frames` Float32 samples. The output
/// has `capacity` entries and does not overlap input.
#[no_mangle]
pub unsafe extern "C" fn cadence_bass_levels(
    state: *mut CadenceBassFilter,
    channel_buffers: *const c_void,
    frames: usize,
    frames_per_level: usize,
    levels: *mut f32,
    capacity: usize,
) -> usize {
    if frames_per_level == 0 || frames == 0 || capacity == 0 {
        return 0;
    }
    let state = unsafe { &mut *state };
    let channels =
        unsafe { slice::from_raw_parts(channel_buffers.cast::<*const f32>(), state.filters.len()) };
    let levels = unsafe { slice::from_raw_parts_mut(levels, capacity) };
    let count = frames.div_ceil(frames_per_level).min(capacity);
    for (index, level) in levels[..count].iter_mut().enumerate() {
        let begin = index * frames_per_level;
        let end = begin.saturating_add(frames_per_level).min(frames);
        let mut sum = 0.0_f32;
        for frame in begin..end {
            for (&channel, (high_pass, low_pass)) in channels.iter().zip(&mut state.filters) {
                let input = unsafe { *channel.add(frame) };
                let sample = low_pass.sample(high_pass.sample(input));
                sum += sample * sample;
            }
        }
        let rms = (sum / ((end - begin) * channels.len()) as f32).sqrt();
        *level = state.level(rms, end - begin);
    }
    count
}

/// # Safety
/// `state` must come from `cadence_bass_create` and may be freed once.
#[no_mangle]
pub unsafe extern "C" fn cadence_bass_free(state: *mut CadenceBassFilter) {
    drop(unsafe { Box::from_raw(state) });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn range_filter_responds_to_bass_and_rejects_high_frequencies() {
        let score = |frequency: f32| {
            let rate = 48_000;
            let samples: Vec<_> = (0..rate)
                .map(|n| {
                    (2.0 * std::f32::consts::PI * frequency * n as f32 / rate as f32).sin() * 0.1
                })
                .collect();
            let channels = [samples.as_ptr()];
            let filter = cadence_bass_create(rate as f64, 1);
            let mut output = [0.0; 60];
            unsafe {
                assert_eq!(
                    cadence_bass_levels(
                        filter,
                        channels.as_ptr().cast(),
                        rate,
                        800,
                        output.as_mut_ptr(),
                        output.len()
                    ),
                    60
                );
                cadence_bass_free(filter);
            }
            output[30]
        };
        assert!(score(64.0) > 0.5);
        assert!(score(2400.0) < 0.05);
    }
}
