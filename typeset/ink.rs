//! Kernels for Paper's RGB pigment bands. The caller owns the contiguous
//! buffers. Optional pointers are null when that material effect is disabled.
use std::slice;

type Pixel = [u8; 3];

#[inline]
fn scale(value: u8, factor: u8) -> u8 {
    ((value as u16 * factor as u16 + 127) / 255) as u8
}

#[inline]
fn max3(a: Pixel, b: Pixel, c: Pixel) -> Pixel {
    std::array::from_fn(|ch| a[ch].max(b[ch]).max(c[ch]))
}

#[no_mangle]
pub unsafe extern "C" fn spread_pigment(
    w: usize, h: usize, dry: *const Pixel, paths: *const u8, edge: *const u8,
    steps: usize, decay: u8, out: *mut Pixel,
) {
    let n = w * h;
    let dry = slice::from_raw_parts(dry, n);
    let paths = slice::from_raw_parts(paths, n);
    let edge = slice::from_raw_parts(edge, n);
    let out = slice::from_raw_parts_mut(out, n);
    let mut wet = dry.to_vec();
    let mut next = wet.clone();

    // Only fibre pixels can carry ink farther than the initial edge fringe.
    let fibres: Vec<_> = paths.iter().enumerate().filter(|(_, p)| **p != 0)
        .map(|(i, &p)| (i, i % w, i / w, p)).collect();
    for _ in 0..steps {
        for &(i, x, y, capacity) in &fibres {
            let left = x.saturating_sub(1);
            let right = (x + 1).min(w - 1);
            let mut nearby = wet[i];
            for yy in y.saturating_sub(1)..=(y + 1).min(h - 1) {
                let row = &wet[yy * w..(yy + 1) * w];
                let row_max = max3(row[left], row[x], row[right]);
                nearby = std::array::from_fn(|ch| nearby[ch].max(row_max[ch]));
            }
            next[i] = std::array::from_fn(|ch| wet[i][ch].max(scale(nearby[ch].min(capacity), decay)));
        }
        std::mem::swap(&mut wet, &mut next);
    }

    // Separable 3x3 maximum. Reuse the spare propagation buffer.
    for (row, dst) in dry.chunks_exact(w).zip(next.chunks_exact_mut(w)) {
        for x in 0..w {
            dst[x] = max3(row[x.saturating_sub(1)], row[x], row[(x + 1).min(w - 1)]);
        }
    }
    for y in 0..h {
        let top = y.saturating_sub(1) * w;
        let bottom = (y + 1).min(h - 1) * w;
        for x in 0..w {
            let i = y * w + x;
            let fringe = max3(next[top + x], next[i], next[bottom + x]);
            out[i] = std::array::from_fn(|ch| wet[i][ch].max(scale(fringe[ch], edge[i])));
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn print_coverage(
    n: usize, paper: *const [f32; 3], dry: *const Pixel, spread: *const Pixel,
    bleed: f32, pickup: *const f32, out: *mut Pixel,
) {
    let paper = slice::from_raw_parts(paper, n);
    let dry = slice::from_raw_parts(dry, n);
    let out = slice::from_raw_parts_mut(out, n);
    for i in 0..n {
        let transfer = if pickup.is_null() { 1. } else { *pickup.add(i) };
        out[i] = std::array::from_fn(|ch| {
            let mut ink = dry[i][ch] as f32;
            if !spread.is_null() {
                ink += ((*spread.add(i))[ch] as f32 - ink) * bleed;
            }
            (paper[i][ch] * (1. - ink * transfer / 255.) + 0.5) as u8
        });
    }
}

#[no_mangle]
pub unsafe extern "C" fn deposit_dots(
    w: usize, h: usize, src: *const Pixel,
    ow: usize, nx: usize, ix: *const i32, wx: *const u16,
    oh: usize, ny: usize, iy: *const i32, wy: *const u16, dst: *mut Pixel,
) {
    let src = slice::from_raw_parts(src, w * h);
    let mut across = vec![[0u16; 3]; ow * h];
    for (row, dest) in src.chunks_exact(w).zip(across.chunks_exact_mut(ow)) {
        if row.iter().all(|&p| p == [0; 3]) { continue; }
        for (x, pixel) in dest.iter_mut().enumerate() {
            let mut sum = [128u32; 3];
            for t in x * nx..(x + 1) * nx {
                let sample = row[*ix.add(t) as usize];
                for ch in 0..3 { sum[ch] += sample[ch] as u32 * *wx.add(t) as u32; }
            }
            *pixel = sum.map(|value| (value >> 8) as u16);
        }
    }
    // Accumulate contiguous scanlines so LLVM can vectorize this pass.
    let mut sums = vec![[0u32; 3]; ow];
    for (y, row) in slice::from_raw_parts_mut(dst, ow * oh).chunks_exact_mut(ow).enumerate() {
        sums.fill([32768; 3]);
        for t in y * ny..(y + 1) * ny {
            let weight = *wy.add(t) as u32;
            if weight == 0 { continue; }
            let base = *iy.add(t) as usize * ow;
            for (sum, sample) in sums.iter_mut().zip(&across[base..base + ow]) {
                for ch in 0..3 { sum[ch] += sample[ch] as u32 * weight; }
            }
        }
        for (pixel, sum) in row.iter_mut().zip(&sums) {
            *pixel = sum.map(|v| (v >> 16).min(255) as u8);
        }
    }
}
