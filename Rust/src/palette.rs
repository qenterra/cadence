use std::slice;

type Color = [f64; 3];

fn saturation(color: Color) -> f64 {
    let brightest = color[0].max(color[1]).max(color[2]);
    if brightest == 0.0 {
        return 0.0;
    }
    (brightest - color[0].min(color[1]).min(color[2])) / brightest
}

fn distance(left: Color, right: Color) -> f64 {
    left.iter()
        .zip(right)
        .map(|(l, r)| (l - r).powi(2))
        .sum::<f64>()
        .sqrt()
}

fn extract(rgba: &[u8]) -> Vec<Color> {
    let mut accents = [([0.0; 3], 0_u32); 512];
    let mut neutral = [0_u32; 10];
    for pixel in rgba
        .as_chunks::<4>()
        .0
        .iter()
        .filter(|pixel| pixel[3] >= 128)
    {
        let color = [pixel[0], pixel[1], pixel[2]].map(|value| f64::from(value) / 255.0);
        if saturation(color) < 0.35 {
            let luminance = color[0] * 0.2126 + color[1] * 0.7152 + color[2] * 0.0722;
            neutral[(luminance.clamp(0.38, 0.82) * 10.0).round() as usize] += 1;
        } else if color.iter().any(|channel| *channel >= 0.12) {
            let [r, g, b] = color.map(|channel| (channel * 7.0) as usize);
            let bucket = &mut accents[r * 64 + g * 8 + b];
            if bucket.1 == 0 {
                bucket.0 = color;
            }
            bucket.1 += 1;
        }
    }

    let mut candidates: Vec<_> = accents
        .into_iter()
        .filter(|(_, count)| *count != 0)
        .collect();
    let score =
        |(color, count): &(Color, u32)| f64::from(*count) * (0.55 + saturation(*color) * 0.45);
    candidates.sort_by(|left, right| score(right).total_cmp(&score(left)));
    let mut colors = Vec::with_capacity(5);
    for (candidate, _) in candidates {
        if colors
            .iter()
            .all(|color| distance(*color, candidate) >= 0.18)
        {
            colors.push(candidate);
        }
        if colors.len() == 5 {
            break;
        }
    }
    if !colors.is_empty() {
        return colors;
    }

    let mut buckets: Vec<_> = (0..neutral.len()).filter(|key| neutral[*key] > 0).collect();
    buckets.sort_by_key(|key| (std::cmp::Reverse(neutral[*key]), *key));
    let mut luminances = Vec::<f64>::new();
    for key in buckets {
        let luminance = key as f64 / 10.0;
        if luminances
            .iter()
            .all(|selected| (selected - luminance).abs() >= 0.12)
        {
            luminances.push(luminance);
        }
    }
    for anchor in [0.38, 0.82, 0.6] {
        if luminances.len() < 5
            && luminances
                .iter()
                .all(|selected| (selected - anchor).abs() >= 0.1)
        {
            luminances.push(anchor);
        }
    }
    luminances
        .into_iter()
        .take(5)
        .map(|luminance| [luminance; 3])
        .collect()
}

/// # Safety
/// `rgba` must hold `count` bytes and `rgb` must hold 15 doubles. The buffers
/// must not overlap.
#[no_mangle]
pub unsafe extern "C" fn cadence_palette(rgba: *const u8, count: usize, rgb: *mut f64) -> usize {
    if count == 0 {
        return 0;
    }
    let colors = extract(unsafe { slice::from_raw_parts(rgba, count) });
    let output = unsafe { slice::from_raw_parts_mut(rgb, 15) };
    for (target, color) in output.as_chunks_mut::<3>().0.iter_mut().zip(colors.iter()) {
        target.copy_from_slice(color);
    }
    colors.len()
}
