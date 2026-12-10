//! CPU kernels for Paper's premultiplied Cairo bands. The Python caller owns
//! all buffers; inputs are contiguous native-endian arrays and never alias out.
use std::slice;

const DIR: [(isize, isize); 8] = [
    (1, 0),
    (1, 1),
    (0, 1),
    (-1, 1),
    (-1, 0),
    (-1, -1),
    (0, -1),
    (1, -1),
];
const SHARP: [f64; 3] = [48., 41., 33.];

fn byte(value: f64) -> u8 {
    value.round_ties_even().clamp(0., 255.) as u8
}

#[no_mangle]
pub unsafe extern "C" fn mix_ink(
    w: usize,
    h: usize,
    coverage: *const f32,
    paths: *const u8,
    fine: *const f32,
    coarse: *const f32,
    steps: usize,
    decay: f32,
    rgba: *mut u8,
) {
    let n = w * h;
    let src = slice::from_raw_parts(coverage, n);
    let paths = slice::from_raw_parts(paths, n);
    let fine = slice::from_raw_parts(fine, n);
    let coarse = slice::from_raw_parts(coarse, n);
    let out = slice::from_raw_parts_mut(rgba, n * 4);
    let mut wet = src.to_vec();
    let mut next = wet.clone();
    let fibres: Vec<_> = paths
        .iter()
        .enumerate()
        .filter(|(_, p)| **p > 0)
        .map(|(i, p)| (i, *p as f32 / 255.))
        .collect();
    for _ in 0..steps {
        for &(i, absorbency) in &fibres {
            let (x, y) = (i % w, i / w);
            let (left, right) = (x.saturating_sub(1), (x + 1).min(w - 1));
            let mut nearby = 0.0_f32;
            for yy in y.saturating_sub(1)..=(y + 1).min(h - 1) {
                for xx in left..=right {
                    nearby = nearby.max(wet[yy * w + xx]);
                }
            }
            next[i] = wet[i].max(nearby.min(absorbency) * decay);
        }
        std::mem::swap(&mut wet, &mut next);
    }
    for y in 0..h {
        // Skip entire blank runs. The furthest directional sample is 3px.
        let mut active = vec![false; w];
        for yy in y.saturating_sub(3)..=(y + 3).min(h - 1) {
            for (x, &value) in src[yy * w..(yy + 1) * w].iter().enumerate() {
                if value > 0. {
                    active[x] = true;
                }
            }
        }
        for x in 0..w {
            let i = y * w + x;
            let c = src[i] as f64;
            let mut cover = wet[i] as f64;
            if active[x.saturating_sub(3)..=(x + 3).min(w - 1)].contains(&true) && c < 1. {
                let (f, g) = (fine[i] as f64, coarse[i] as f64);
                let axis = (((g + 1.) * 3.5 + 0.5).floor() as usize) % 4;
                let mut spread = 0.0_f64;
                let mut touched = c > 0.;
                for (a, &(dx, dy)) in DIR.iter().enumerate() {
                    let wick = (if a % 4 == axis { 0.64 } else { 0.25 }) * (0.72 + 0.62 * f);
                    for (step, weight) in [(1, 0.84 + 0.13 * f), (2, wick), (3, 0.32 * wick)] {
                        let xx = (x as isize + step * dx) as usize;
                        let yy = (y as isize + step * dy) as usize;
                        if xx < w && yy < h {
                            let sample = src[yy * w + xx] as f64;
                            touched |= step == 2 && sample > 0.;
                            spread = spread.max(sample * weight);
                        }
                    }
                }
                if touched {
                    cover = cover.max((spread * (0.88 + 0.1 * g + 0.10 * f)).min(1.));
                }
            }
            let dst = &mut out[4 * i..4 * i + 4];
            if cover > 0. {
                let (f, g) = (fine[i] as f64, coarse[i] as f64);
                let delta = 9. * g + 5. * f + 23. * (g * f).max(0.);
                for (ch, base) in [48., 40., 32.].iter().enumerate() {
                    let tint = base + delta;
                    dst[ch] = byte(tint + (SHARP[ch] - tint) * c * c);
                }
                dst[3] = byte(255. * cover);
            } else {
                dst.fill(0);
            }
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn composite(
    n: usize,
    paper: *const f32,
    black: *const u32,
    light: *const u32,
    ink: *const u8,
    bleed: f64,
    output: *mut u8,
) {
    let paper = slice::from_raw_parts(paper, n * 3);
    let black = slice::from_raw_parts(black, n);
    let light = slice::from_raw_parts(light, n);
    let ink = if ink.is_null() {
        None
    } else {
        Some(slice::from_raw_parts(ink, n * 4))
    };
    let out = slice::from_raw_parts_mut(output, n * 3);
    for i in 0..n {
        let pixel = black[i];
        let mix = ink.map(|all| &all[4 * i..4 * i + 4]);
        if pixel == 0 && mix.is_none_or(|m| m[3] == 0) {
            for ch in 0..3 {
                out[i * 3 + ch] = byte(paper[i * 3 + ch] as f64);
            }
            continue;
        }
        let alpha = (pixel >> 24) as f64 / 255.;
        let c = ((light[i] & 255) as f64 - (pixel & 255) as f64) / 255.;
        let mut wet = mix.map_or(c, |m| m[3] as f64 / 255.);
        if wet > c {
            wet = c + (wet - c) * (1. - alpha + c);
        }
        for ch in 0..3 {
            let stock = paper[i * 3 + ch] as f64;
            let rgb = stock * (1. - alpha) + ((pixel >> (16 - ch * 8)) & 255) as f64;
            let bg = if c < 1. { rgb / (1. - c) } else { stock };
            let tint = mix.map_or(SHARP[ch], |m| m[ch] as f64);
            out[i * 3 + ch] = byte(
                rgb + (1. - bleed) * c * SHARP[ch] + bleed * wet * tint + bleed * (c - wet) * bg,
            );
        }
    }
}
