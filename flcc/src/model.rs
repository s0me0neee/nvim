// llama.cpp side: one context per loaded model, prompt KV reuse across requests, one KV sequence per beam.
use std::num::NonZeroU32;
use std::path::Path;

use anyhow::{Context, Result, bail};
use llama_cpp_2::context::LlamaContext;
use llama_cpp_2::context::params::LlamaContextParams;
use llama_cpp_2::llama_backend::LlamaBackend;
use llama_cpp_2::llama_batch::LlamaBatch;
use llama_cpp_2::model::LlamaModel;
use llama_cpp_2::model::params::LlamaModelParams;
use llama_cpp_2::token::LlamaToken;
use llama_cpp_2::{LlamaBackendDevice, LlamaBackendDeviceType, list_llama_ggml_backend_devices};

pub const N_BATCH: usize = 512;

pub struct Session<'m> {
    ctx: LlamaContext<'m>,
    batch: LlamaBatch<'static>,
    pub n_vocab: usize,
    // longest prompt accepted
    pub n_ctx: usize,
    max_beams: usize,
    // tokens whose KV is in sequence 0, for reuse by the next prompt
    cached: Vec<u32>,
    beams: usize,
    pos: i32,
}

pub fn load_model(backend: &LlamaBackend, path: &Path, gpu: bool) -> Result<LlamaModel> {
    // llama.cpp only reports a null result for this
    if !path.is_file() {
        bail!("{} is missing; install it with :FlccModels", path.display());
    }
    let params = LlamaModelParams::default().with_n_gpu_layers(if gpu { 999 } else { 0 });
    LlamaModel::load_from_file(backend, path, &params).with_context(|| format!("loading {}", path.display()))
}

// context: prompt tokens to allow; 0 is all the model was trained for
// what a model loaded with `gpu` runs on, for the UI
pub fn device_name(gpu: bool) -> String {
    let is_gpu = |d: &LlamaBackendDevice| matches!(d.device_type, LlamaBackendDeviceType::Gpu | LlamaBackendDeviceType::IntegratedGpu);
    let mut devices: Vec<LlamaBackendDevice> = list_llama_ggml_backend_devices().into_iter().filter(|d| gpu && is_gpu(d)).collect();
    // llama.cpp prefers discrete GPUs too
    devices.sort_by_key(|d| d.device_type == LlamaBackendDeviceType::IntegratedGpu);
    devices.first().map_or("cpu".to_string(), |d| d.description.clone())
}

pub fn new_session<'m>(backend: &LlamaBackend, model: &'m LlamaModel, max_beams: usize, max_len: usize, context: usize, threads: i32) -> Result<Session<'m>> {
    let trained = model.n_ctx_train() as usize;
    let prompt_ctx = if context == 0 { trained } else { context.min(trained) };
    // every beam's generated tokens need their own KV cells on top of the shared prompt
    let n_ctx = (prompt_ctx + max_beams * (max_len + 1) + 64) as u32;
    let mut params = LlamaContextParams::default()
        .with_n_ctx(NonZeroU32::new(n_ctx))
        .with_n_batch(N_BATCH as u32)
        .with_n_ubatch(N_BATCH as u32)
        // beams plus the same number of scratch sequences for reordering
        .with_n_seq_max((2 * max_beams) as u32)
        .with_kv_unified(true);
    if threads > 0 {
        params = params.with_n_threads(threads).with_n_threads_batch(threads);
    }
    let ctx = model.new_context(backend, params).context("creating llama.cpp context")?;
    let n_vocab = model.n_vocab() as usize;
    if n_vocab == 0 {
        bail!("model reports an empty vocabulary");
    }
    Ok(Session {
        ctx,
        batch: LlamaBatch::new(N_BATCH.max(2 * max_beams), 1),
        n_vocab,
        n_ctx: prompt_ctx,
        max_beams,
        cached: Vec::new(),
        beams: 0,
        pos: 0,
    })
}

// evaluates the prompt into sequence 0 and returns the last position's logits and how many tokens were reused;
// None when cancelled between batches, keeping what was evaluated for the next prompt
pub fn prefill(s: &mut Session, tokens: &[u32], cancelled: &dyn Fn() -> bool) -> Result<Option<(Vec<f32>, usize)>> {
    if tokens.is_empty() {
        bail!("empty prompt");
    }
    if tokens.len() > s.n_ctx {
        bail!("prompt of {} tokens exceeds the model context of {}", tokens.len(), s.n_ctx);
    }
    for seq in 1..(2 * s.max_beams) as u32 {
        s.ctx.clear_kv_cache_seq(Some(seq), None, None)?;
    }
    let mut keep = s.cached.iter().zip(tokens).take_while(|(a, b)| a == b).count();
    // the last token must be evaluated again to get its logits
    keep = keep.min(tokens.len() - 1);
    if !s.ctx.clear_kv_cache_seq(Some(0), Some(keep as u32), None)? {
        s.ctx.clear_kv_cache();
        keep = 0;
    }
    s.cached.truncate(keep);
    for (start, chunk) in tokens[keep..].chunks(N_BATCH).enumerate().map(|(i, c)| (keep + i * N_BATCH, c)) {
        if cancelled() {
            return Ok(None);
        }
        s.batch.clear();
        for (i, &t) in chunk.iter().enumerate() {
            let pos = start + i;
            s.batch.add(LlamaToken(t as i32), pos as i32, &[0], pos == tokens.len() - 1)?;
        }
        if let Err(e) = s.ctx.decode(&mut s.batch) {
            // the KV cells of a failed batch are undefined
            s.cached.clear();
            return Err(e).context("llama.cpp decode (prompt)");
        }
        s.cached.extend_from_slice(chunk);
    }
    s.beams = 1;
    s.pos = tokens.len() as i32;
    let last = s.batch.n_tokens() - 1;
    Ok(Some((s.ctx.get_logits_ith(last)[..s.n_vocab].to_vec(), keep)))
}

// beam k continues the beam sort_mask[k] and appends tokens[k]; returns one logits row per beam
pub fn step(s: &mut Session, tokens: &[u32], sort_mask: &[usize]) -> Result<Vec<Vec<f32>>> {
    let n = tokens.len();
    if n == 0 || n != sort_mask.len() || n > s.max_beams || sort_mask.iter().any(|&b| b >= s.beams) {
        bail!("bad beam step: {n} tokens, mask {sort_mask:?}, {} live beams", s.beams);
    }
    reorder(s, sort_mask)?;
    s.batch.clear();
    for (k, &t) in tokens.iter().enumerate() {
        s.batch.add(LlamaToken(t as i32), s.pos, &[k as i32], true)?;
    }
    s.ctx.decode(&mut s.batch).context("llama.cpp decode (beam step)")?;
    s.pos += 1;
    // sequence 0 now holds beam 0's generated tokens, which the next prefill drops
    s.cached.truncate(s.pos as usize - 1);
    Ok((0..n as i32).map(|k| s.ctx.get_logits_ith(k)[..s.n_vocab].to_vec()).collect())
}

fn reorder(s: &mut Session, sort_mask: &[usize]) -> Result<()> {
    let identity = sort_mask.iter().enumerate().all(|(k, &b)| k == b);
    if !identity {
        let scratch = s.max_beams as i32;
        for (k, &b) in sort_mask.iter().enumerate() {
            s.ctx.copy_kv_cache_seq(b as i32, scratch + k as i32, None, None)?;
        }
        for k in 0..s.beams {
            s.ctx.clear_kv_cache_seq(Some(k as u32), None, None)?;
        }
        for k in 0..sort_mask.len() {
            s.ctx.copy_kv_cache_seq(scratch + k as i32, k as i32, None, None)?;
            s.ctx.clear_kv_cache_seq(Some((scratch + k as i32) as u32), None, None)?;
        }
    } else {
        for k in sort_mask.len()..s.beams {
            s.ctx.clear_kv_cache_seq(Some(k as u32), None, None)?;
        }
    }
    s.beams = sort_mask.len();
    Ok(())
}
