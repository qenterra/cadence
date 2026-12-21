use std::slice;

#[repr(C)]
pub struct CadenceParticle {
    origin_x: f64,
    origin_y: f64,
    offset_x: f64,
    offset_y: f64,
    velocity_x: f64,
    velocity_y: f64,
    gravity: f64,
    drag: f64,
    size: f64,
    spin: f64,
    started_at: f64,
    lifetime: f64,
    peak_opacity: f64,
    travel_opacity: f64,
}

#[repr(C)]
#[derive(Default)]
pub struct CadenceParticleFrame {
    x: f64,
    y: f64,
    size: f64,
    opacity: f64,
    shard: f64,
    rotation: f64,
}

fn smooth(progress: f64) -> f64 {
    let value = progress.clamp(0.0, 1.0);
    value * value * (3.0 - 2.0 * value)
}

fn smoother(progress: f64) -> f64 {
    let value = progress.clamp(0.0, 1.0);
    value * value * value * (value * (value * 6.0 - 15.0) + 10.0)
}

impl CadenceParticle {
    fn opacity(&self, progress: f64) -> f64 {
        if progress <= 0.1 {
            self.peak_opacity * smooth(progress / 0.1)
        } else if progress <= 0.68 {
            self.peak_opacity
                + (self.travel_opacity - self.peak_opacity) * ((progress - 0.1) / 0.58)
        } else {
            self.travel_opacity * (1.0 - smoother((progress - 0.68) / 0.32))
        }
    }

    fn sample(&self, time: f64) -> Option<CadenceParticleFrame> {
        if !(time >= self.started_at && time < self.started_at + self.lifetime) {
            return None;
        }
        let elapsed = time - self.started_at;
        let progress = elapsed / self.lifetime;
        let damping = (-self.drag * elapsed).exp();
        let travel = (1.0 - damping) / self.drag;
        let horizontal_velocity = self.velocity_x * damping;
        let vertical_velocity = self.velocity_y * damping + self.gravity * elapsed;
        Some(CadenceParticleFrame {
            x: self.origin_x + self.offset_x + self.velocity_x * travel,
            y: self.origin_y
                + self.offset_y
                + self.velocity_y * travel
                + self.gravity * elapsed * elapsed * 0.5,
            size: self.size * (1.0 - smoother(progress) * 0.55),
            opacity: self.opacity(progress),
            shard: 1.0 - smooth(progress / 0.58),
            rotation: vertical_velocity.atan2(horizontal_velocity) + self.spin * elapsed,
        })
    }
}

/// # Safety
/// `particle` and `sample` point to valid and separate elements.
#[no_mangle]
pub unsafe extern "C" fn cadence_particle_sample(
    particle: *const CadenceParticle,
    time: f64,
    sample: *mut CadenceParticleFrame,
) -> bool {
    let Some(value) = (unsafe { &*particle }).sample(time) else {
        return false;
    };
    unsafe { sample.write(value) };
    true
}

/// Frames are laid out by particle then time. A particle that has reached the
/// end of its lifetime produces a transparent, collapsed frame.
///
/// # Safety
/// Inputs hold the indicated lengths. Output holds `count * frame_count`
/// elements and does not overlap either input.
#[no_mangle]
pub unsafe extern "C" fn cadence_particle_keyframes(
    particles: *const CadenceParticle,
    count: usize,
    times: *const f64,
    frame_count: usize,
    frames: *mut CadenceParticleFrame,
) {
    if count == 0 || frame_count == 0 {
        return;
    }
    let particles = unsafe { slice::from_raw_parts(particles, count) };
    let times = unsafe { slice::from_raw_parts(times, frame_count) };
    let frames = unsafe { slice::from_raw_parts_mut(frames, count * frame_count) };
    for (particle, frames) in particles.iter().zip(frames.chunks_exact_mut(frame_count)) {
        for (&progress, frame) in times.iter().zip(frames) {
            *frame = particle
                .sample(particle.started_at + progress * particle.lifetime)
                .unwrap_or_default();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn batch_uses_the_same_trajectory_and_collapses_the_last_frame() {
        let particle = |offset_x| CadenceParticle {
            origin_x: 0.1,
            origin_y: 0.2,
            offset_x,
            offset_y: 0.0,
            velocity_x: 0.4,
            velocity_y: 0.1,
            gravity: 0.3,
            drag: 0.7,
            size: 2.0,
            spin: 3.0,
            started_at: 20.0,
            lifetime: 1.5,
            peak_opacity: 0.9,
            travel_opacity: 0.5,
        };
        let inputs = [particle(0.0), particle(0.2)];
        let times = [0.0, 0.25, 0.68, 1.0];
        let mut frames = std::array::from_fn::<_, 8, _>(|_| CadenceParticleFrame::default());
        unsafe {
            cadence_particle_keyframes(
                inputs.as_ptr(),
                inputs.len(),
                times.as_ptr(),
                times.len(),
                frames.as_mut_ptr(),
            )
        };
        let expected = inputs[0].sample(20.0 + 0.25 * 1.5).unwrap();
        assert_eq!(frames[1].rotation, expected.rotation);
        assert!((frames[5].x - frames[1].x - 0.2).abs() < 1e-12);
        assert!(frames[1].opacity > 0.0);
        assert_eq!(frames[3].size, 0.0);
        assert_eq!(frames[7].opacity, 0.0);
        assert!(inputs[0].sample(19.9).is_none());
    }
}
