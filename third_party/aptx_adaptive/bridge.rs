// Blue Bloom's C ABI for the R1/R2 stereo HQ stream. Only the caller owns a handle.
// All calls on a handle are serialized by MediaStreamer.
use aptx_adaptive::{Config, DecoderLevel, Encoder, Profile, Stream};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::{ptr, slice};

const PAYLOAD: usize = 656;
const TIERS: usize = 4;

#[repr(C)]
pub struct Format {
    frames: u32,
    tiers: u32,
    kbps: [u32; TIERS],
}

pub struct Handle {
    stream: Stream<Encoder>,
    pcm: Vec<i32>,
    top: u8,
    failed: bool,
}

fn create(rate: u32, r2: bool) -> Option<(Handle, Format)> {
    if rate != 48000 && !(r2 && matches!(rate, 44100 | 96000)) {
        return None;
    }
    let config = Config {
        profile: Profile::Hq,
        sample_rate: rate,
        channels: 2,
        level: if r2 {
            DecoderLevel::R2
        } else {
            DecoderLevel::R1
        },
    };
    let stream = Stream::new(config, PAYLOAD).ok()?;
    // R1 repeats the top row from level 4, R2 from 5. Level 1 maps to 2.
    let top = if r2 { 5 } else { 4 };
    let mut format = Format {
        frames: rate / 1000,
        tiers: (top - 1) as u32,
        kbps: [0; TIERS],
    };
    for (index, level) in (2..=top).rev().enumerate() {
        let row = stream.level_row(level)?;
        if row.packet_bytes != PAYLOAD {
            return None;
        }
        format.kbps[index] = row.bitrate / 1000;
    }
    let pcm = vec![0; format.frames as usize * 2];
    Some((
        Handle {
            stream,
            pcm,
            top,
            failed: false,
        },
        format,
    ))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bb_adaptive_create(
    rate: u32,
    r2: bool,
    format: *mut Format,
) -> *mut Handle {
    if format.is_null() {
        return ptr::null_mut();
    }
    let Ok(Some((handle, info))) = catch_unwind(|| create(rate, r2)) else {
        return ptr::null_mut();
    };
    unsafe { format.write(info) };
    Box::into_raw(Box::new(handle))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bb_adaptive_destroy(handle: *mut Handle) {
    if !handle.is_null() {
        drop(unsafe { Box::from_raw(handle) });
    }
}

impl Handle {
    fn encode(&mut self, tier: u8, input: &[u8], out: &mut [u8]) -> Option<(usize, u32)> {
        let level = self.top - tier;
        let stream = &mut self.stream;
        if stream.pending_level().unwrap_or(stream.level()) != level {
            if !stream.request_level(level) {
                return None;
            }
            // Mid-packet changes are deferred until the current packet has left.
            stream.apply_level_now();
        }
        for (sample, bytes) in self.pcm.iter_mut().zip(input.chunks_exact(3)) {
            *sample = i32::from_le_bytes([0, bytes[0], bytes[1], bytes[2]]) >> 8;
        }
        let samples = stream.samples_per_packet() / 2;
        let written = stream.push(&self.pcm, out).ok()?.unwrap_or(0);
        Some((written, samples as u32))
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn bb_adaptive_encode(
    handle: *mut Handle,
    tier: u32,
    pcm: *const u8,
    bytes: usize,
    out: *mut u8,
    capacity: usize,
    samples: *mut u32,
) -> i32 {
    let Some(handle) = (unsafe { handle.as_mut() }) else {
        return -1;
    };
    if handle.failed
        || tier >= u32::from(handle.top - 1)
        || pcm.is_null()
        || out.is_null()
        || samples.is_null()
        || bytes != handle.pcm.len() * 3
        || capacity < PAYLOAD
    {
        return -1;
    }
    let input = unsafe { slice::from_raw_parts(pcm, bytes) };
    let payload = unsafe { slice::from_raw_parts_mut(out, PAYLOAD) };
    // Turn an internal codec failure into the usual A2DP fallback, never unwind into ObjC.
    match catch_unwind(AssertUnwindSafe(|| {
        handle.encode(tier as u8, input, payload)
    })) {
        Ok(Some((n @ (0 | PAYLOAD), duration))) => {
            unsafe { samples.write(duration) };
            n as i32
        }
        _ => {
            handle.failed = true;
            -1
        }
    }
}
