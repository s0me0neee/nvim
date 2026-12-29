// Plain GGUF models that use Qwen2.5-Coder's fill-in-the-middle markers (OpenInline): greedy, one line.
use anyhow::{Result, bail};
use llama_cpp_2::model::LlamaModel;
use llama_cpp_2::token::LlamaToken;

use crate::generate::{self, Candidates, Stats};
use crate::model::{self, Session};

// share of the context the code after the cursor may take
const SUFFIX_RATIO: f64 = 0.25;

pub struct Lang {
    // prefix, suffix, middle
    fim: [u32; 3],
    // prefix the last prompt used, so later prompts keep the same cut and reuse the KV cache
    last_context: Vec<u32>,
}

// parse_special is off for the user's code, so markers inside it stay plain text
fn tokenize(llama: &LlamaModel, text: &str, parse_special: bool) -> Vec<u32> {
    llama.vocab().tokenize(text.as_bytes(), false, parse_special).into_iter().map(|t| t.0 as u32).collect()
}

pub fn new_lang(llama: &LlamaModel) -> Result<Lang> {
    let mut fim = [0; 3];
    for (id, marker) in fim.iter_mut().zip(["<|fim_prefix|>", "<|fim_suffix|>", "<|fim_middle|>"]) {
        let [token] = tokenize(llama, marker, true)[..] else {
            bail!("the model has no {marker} token");
        };
        *id = token;
    }
    Ok(Lang { fim, last_context: Vec::new() })
}

// None once `cancelled` says so
pub fn complete(
    s: &mut Session,
    llama: &LlamaModel,
    lang: &mut Lang,
    max_len: usize,
    prefix: &str,
    suffix: &str,
    cancelled: &dyn Fn() -> bool,
) -> Result<Option<(Candidates, Stats)>> {
    if cancelled() {
        return Ok(None);
    }
    let [pre, suf, mid] = lang.fim;
    let mut after = tokenize(llama, suffix, false);
    after.truncate((SUFFIX_RATIO * s.n_ctx as f64) as usize);
    let tail = [&[suf], &after[..], &[mid], &[pre]].concat();
    let context = generate::fit_context(&tail, &tokenize(llama, prefix, false), &lang.last_context, s.n_ctx, max_len)?;
    let prompt = [&[pre], &context[..], &tail[..tail.len() - 1]].concat();
    lang.last_context = context;

    let Some((mut logits, reused)) = model::prefill(s, &prompt, cancelled)? else {
        return Ok(None);
    };
    let stats = Stats { prompt_tokens: prompt.len(), reused_tokens: reused };
    let vocab = llama.vocab();
    let (mut bytes, mut log_prob) = (Vec::new(), 0.0);
    for length in 1..=max_len {
        if cancelled() {
            return Ok(None);
        }
        let (token, lp) = best(&logits);
        log_prob += lp;
        let t = LlamaToken(token as i32);
        let ends = vocab.is_eog(t) || vocab.is_control(t);
        if !ends {
            bytes.extend(vocab.token_to_piece(t, false, None));
        }
        let newline = bytes.iter().position(|&b| b == b'\n');
        if ends || newline.is_some() {
            bytes.truncate(newline.unwrap_or(bytes.len()));
            let text = String::from_utf8_lossy(&bytes).trim_end().to_string();
            let score = (log_prob / generate::length_norm(length)).exp();
            return Ok(Some((if text.is_empty() { vec![] } else { vec![(text, score)] }, stats)));
        }
        if length < max_len {
            logits = model::step(s, &[token], &[0])?.swap_remove(0);
        }
    }
    // a line cut off in the middle isn't worth showing
    Ok(Some((vec![], stats)))
}

// most likely token and its log-probability
fn best(logits: &[f32]) -> (u32, f64) {
    let (i, max) = logits.iter().enumerate().fold((0, f32::NEG_INFINITY), |b, (i, &v)| if v > b.1 { (i, v) } else { b });
    let sum: f64 = logits.iter().map(|&v| f64::from(v - max).exp()).sum();
    (i as u32, -sum.ln())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn best_token_has_its_softmax_probability() {
        let (token, lp) = best(&[0.0, 2.0, 1.0]);
        let sum = 1.0 + 2f64.exp() + 1f64.exp();
        assert_eq!(token, 1);
        assert!((lp - (2f64.exp() / sum).ln()).abs() < 1e-6);
    }
}
