// Plain GGUF models that use Qwen2.5-Coder's fill-in-the-middle markers (OpenInline): greedy, one line.
use anyhow::{Result, bail};
use llama_cpp_2::model::LlamaModel;
use llama_cpp_2::token::LlamaToken;

use crate::generate::{self, Candidates, Stats};
use crate::model::{self, Session};

// evaluated again on every new line; 512 was no more accurate on Java, only slower
const MAX_SUFFIX: usize = 128;
// share of the context a too long prompt is cut down to; the rest is room to type before the next cut, which is slow
const CONTEXT_RATIO: f64 = 0.75;

pub struct Lang {
    // prefix, suffix, middle
    fim: [u32; 3],
    // prefix the last prompt used, so later prompts keep the same cut and reuse the KV cache
    last_context: Vec<u32>,
    // the previous answer, which the next one often repeats
    last_answer: Vec<u32>,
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
    Ok(Lang { fim, last_context: Vec::new(), last_answer: Vec::new() })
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
    after.truncate(MAX_SUFFIX.min(s.n_ctx / 4));
    let tail = [&[suf], &after[..], &[mid], &[pre]].concat();
    let context = generate::fit_context(&tail, &tokenize(llama, prefix, false), &lang.last_context, s.n_ctx, max_len, CONTEXT_RATIO)?;
    let tail = &tail[..tail.len() - 1];
    let head = [&[pre], &context[..]].concat();
    let Some((logits, reused)) = model::prefill_tailed(s, &head, tail, cancelled)? else {
        lang.last_context = context;
        return Ok(None);
    };
    let stats = Stats { prompt_tokens: head.len() + tail.len(), reused_tokens: reused };
    // where drafts come from: the text around the cursor, then what is generated
    let mut seen = [&lang.last_answer[..], &after, &context].concat();
    let start = seen.len();
    lang.last_context = context;
    let vocab = llama.vocab();
    let (mut bytes, mut log_prob) = (Vec::new(), 0.0);
    let mut rows = vec![logits];
    let mut draft: Vec<u32> = Vec::new();
    loop {
        if cancelled() {
            return Ok(None);
        }
        // rows[i] follows draft[..i], so it counts only while the model agrees with the draft
        for (i, row) in rows.iter().enumerate() {
            let (token, lp) = best(row);
            log_prob += lp;
            seen.push(token);
            let length = seen.len() - start;
            let t = LlamaToken(token as i32);
            let ends = vocab.is_eog(t) || vocab.is_control(t);
            if !ends {
                bytes.extend(vocab.token_to_piece(t, false, None));
            }
            let newline = bytes.iter().position(|&b| b == b'\n');
            if ends || newline.is_some() {
                lang.last_answer = seen.split_off(start);
                bytes.truncate(newline.unwrap_or(bytes.len()));
                let text = String::from_utf8_lossy(&bytes).trim_end().to_string();
                let score = (log_prob / generate::length_norm(length)).exp();
                return Ok(Some((if text.is_empty() { vec![] } else { vec![(text, score)] }, stats)));
            }
            if length >= max_len {
                // a line cut off in the middle isn't worth showing
                return Ok(Some((vec![], stats)));
            }
            if draft.get(i) != Some(&token) {
                model::retract(s, draft.len() - i)?;
                break;
            }
        }
        draft = propose(&seen, max_len - (seen.len() - start));
        rows = model::extend(s, &[&seen[seen.len() - 1..], &draft].concat())?;
    }
}

// guesses the next tokens from what followed the last few the previous time they appeared;
// checking a guess costs a fraction of generating it
fn propose(seen: &[u32], room: usize) -> Vec<u32> {
    // (tokens that must match, tokens to guess)
    for (n, guess) in [(3, 4), (2, 2)] {
        if seen.len() <= n {
            continue;
        }
        let (body, key) = (&seen[..seen.len() - 1], &seen[seen.len() - n..]);
        if let Some(at) = body.windows(n).rposition(|w| w == key) {
            return seen[at + n..].iter().copied().take(guess.min(room.saturating_sub(1))).collect();
        }
    }
    Vec::new()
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
    fn drafts_repeat_what_followed_last_time() {
        assert_eq!(propose(&[1, 2, 3, 4, 5, 6, 7, 1, 2, 3], 20), [4, 5, 6, 7]);
        // two matching tokens are weaker evidence
        assert_eq!(propose(&[9, 2, 3, 4, 5, 6, 1, 2, 3], 20), [4, 5]);
        // the latest occurrence wins
        assert_eq!(propose(&[2, 3, 8, 8, 2, 3, 4, 5, 0, 2, 3], 20), [4, 5]);
        assert_eq!(propose(&[1, 2, 3, 4, 5, 6, 1, 2, 3], 3), [4, 5]);
        assert!(propose(&[1, 2, 3], 20).is_empty() && propose(&[], 20).is_empty());
    }

    #[test]
    fn best_token_has_its_softmax_probability() {
        let (token, lp) = best(&[0.0, 2.0, 1.0]);
        let sum = 1.0 + 2f64.exp() + 1f64.exp();
        assert_eq!(token, 1);
        assert!((lp - (2f64.exp() / sum).ln()).abs() < 1e-6);
    }
}
