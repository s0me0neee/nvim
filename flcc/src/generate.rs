// Port of JetBrains' FullLineGeneration: prompt layout, beam search, prefix/cumulative constraints,
// hypothesis stashing and termination, plus the native engine's context trimming.
use std::collections::HashSet;

use anyhow::{Result, bail};
use regex::Regex;
use std::path::Path;

use crate::model::{self, Session};
use crate::tokenizer::{self, Tokenizer};

pub const TERMINATORS: &str = "[\n⇥⇤₸Æ]";
const LEN_NORM_BASE: f64 = 2.0;
const LEN_NORM_POW: f64 = 0.7;
const TERMINATION_COEF: f64 = 2.0;
// share of the model context an over-long prompt is cut down to (the engine's -r flag)
const CONTEXT_RATIO: f64 = 0.9;

pub struct Params {
    pub ext: String,
    pub fim: bool,
    pub max_len: usize,
    pub beams: usize,
    pub cum_prob: f64,
}

pub struct Lang {
    pub tok: Tokenizer,
    pub terminators: Regex,
    pub stop_ids: HashSet<u32>,
    pub vocab_ids: Vec<u32>,
    meta: Vec<u32>,
    fim_ids: [Vec<u32>; 3],
    // context the last prompt actually used, so later prompts keep the same cut and reuse the KV cache
    last_context: Vec<u32>,
}

pub struct Stats {
    pub prompt_tokens: usize,
    pub reused_tokens: usize,
}

pub fn new_lang(tok: Tokenizer, ext: &str) -> Lang {
    let terminators = Regex::new(TERMINATORS).expect("static regex");
    let stop_ids = tokenizer::ids_matching(&tok, &terminators);
    let vocab_ids = tok.vocab.values().copied().collect();
    let meta = tokenizer::encode(&tok, &meta_text(ext, ""));
    // each marker encodes as [newline, marker]; only the marker is wanted
    let marker = |s: &str| tokenizer::encode(&tok, s)[1..].to_vec();
    let fim_ids = [marker("\u{20bd}"), marker("\u{20a4}"), marker("\u{20b5}")];
    Lang { tok, terminators, stop_ids, vocab_ids, meta, fim_ids, last_context: Vec::new() }
}

// metadata block ".<ext>₣<path without extension>𐌼"; the file's own extension wins (tsx vs ts, h vs cpp)
fn meta_text(default_ext: &str, filename: &str) -> String {
    let raw = match filename.trim() {
        "" => "/tmp/Test",
        f => f,
    };
    let path = Path::new(raw);
    let ext = path.extension().and_then(|e| e.to_str()).filter(|e| !e.is_empty()).unwrap_or(default_ext);
    format!(".{ext}\u{20a3}{}\u{1033C}", path.with_extension("").to_string_lossy())
}

// best first, each with its length-normalized probability
pub type Candidates = Vec<(String, f64)>;

// None once `cancelled` says so
pub fn complete(
    s: &mut Session,
    lang: &mut Lang,
    p: &Params,
    prefix: &str,
    suffix: &str,
    filename: &str,
    cancelled: &dyn Fn() -> bool,
) -> Result<Option<(Candidates, Stats)>> {
    if cancelled() {
        return Ok(None);
    }
    lang.meta = tokenizer::encode(&lang.tok, &meta_text(&p.ext, filename));
    let (rolled, incomplete) = tokenizer::heal(&lang.tok, prefix);
    let mut context = tokenizer::encode(&lang.tok, &rolled);
    if context.is_empty() {
        context.push(tokenizer::NEWLINE_ID);
    }
    let n_ctx = s.n_ctx;
    let mut constant = lang.meta.clone();
    if p.fim {
        let suffix_ids = tokenizer::encode(&lang.tok, suffix);
        let budget = n_ctx as f64 - p.max_len as f64 - lang.meta.len() as f64 - context.len() as f64 - 3.0;
        let keep = ((0.5 * budget) as i64).max(100) as usize;
        constant.extend(&lang.fim_ids[0]);
        constant.extend(&lang.fim_ids[1]);
        constant.extend(suffix_ids.iter().skip(1).take(keep));
        constant.extend(&lang.fim_ids[2]);
    }
    let context = fit_context(&constant, &context, &lang.last_context, n_ctx, p.max_len, CONTEXT_RATIO)?;
    let mut prompt = constant;
    prompt.extend(&context);
    lang.last_context = context;

    let Some((logits, reused)) = model::prefill(s, &prompt, cancelled)? else {
        return Ok(None);
    };
    let Some(hyps) = beam_search(s, lang, p, logits, &incomplete, cancelled)? else {
        return Ok(None);
    };
    let stats = Stats { prompt_tokens: prompt.len(), reused_tokens: reused };
    Ok(Some((postprocess(lang, &hyps, &incomplete), stats)))
}

// the engine keeps the constant blocks and cuts the context from the left, reusing the previous cut while it still fits
pub fn fit_context(constant: &[u32], context: &[u32], last: &[u32], n_ctx: usize, max_len: usize, ratio: f64) -> Result<Vec<u32>> {
    let limit = n_ctx.saturating_sub(max_len);
    if constant.len() >= limit {
        bail!("constant prompt blocks ({} tokens) leave no room in a {n_ctx}-token context", constant.len());
    }
    let room = limit - constant.len();
    // typing re-heals the last few tokens, so also look for the previous cut with its tail dropped
    for trim in [0, 4, 16] {
        let probe = &last[..last.len().saturating_sub(trim)];
        if probe.len() < 32.min(last.len()) || probe.is_empty() || probe.len() > context.len() {
            continue;
        }
        let start = (0..=context.len() - probe.len()).find(|&o| context[o] == probe[0] && &context[o..o + probe.len()] == probe);
        if let Some(o) = start
            && context.len() - o <= room
        {
            return Ok(context[o..].to_vec());
        }
    }
    if context.len() <= room {
        return Ok(context.to_vec());
    }
    let target = ((ratio * n_ctx as f64) as usize).saturating_sub(constant.len()).min(room);
    Ok(context[context.len() - target..].to_vec())
}

pub fn length_norm(length: usize) -> f64 {
    ((LEN_NORM_BASE + length as f64) / (LEN_NORM_BASE + 1.0)).powf(LEN_NORM_POW)
}

#[derive(Clone)]
struct Hyp {
    tokens: Vec<u32>,
    score: f64,
    // part of the healed-away text this beam still has to reproduce
    prefix: String,
}

struct Stashed {
    tokens: Vec<u32>,
    score: f64,
}

fn beam_search(s: &mut Session, lang: &Lang, p: &Params, first: Vec<f32>, incomplete: &str, cancelled: &dyn Fn() -> bool) -> Result<Option<Vec<Stashed>>> {
    let vocab = s.n_vocab;
    if vocab != lang.tok.vocab_size {
        bail!("model vocabulary ({vocab}) does not match the tokenizer ({})", lang.tok.vocab_size);
    }
    let mut dist: Vec<Vec<f64>> = vec![first.into_iter().map(f64::from).collect()];
    let mut hyps = vec![Hyp { tokens: Vec::new(), score: 0.0, prefix: incomplete.to_string() }];
    let mut sort_mask: Vec<usize> = Vec::new();
    let mut stash: Vec<Stashed> = Vec::new();

    for step in 0..p.max_len {
        if cancelled() {
            return Ok(None);
        }
        log_softmax(&mut dist);
        prefix_constraint(lang, &mut dist, &hyps);
        if step == 0 {
            cumulative_constraint(&mut dist[0], p.cum_prob, p.beams);
        }

        // one beam-search step over all (beam, token) pairs
        let mut flat = Vec::with_capacity(dist.len() * vocab);
        for (row, h) in dist.iter().zip(&hyps) {
            flat.extend(row.iter().map(|&v| v + h.score));
        }
        let finite = flat.iter().filter(|&&v| v > f64::NEG_INFINITY).count();
        let samples = topk(&flat, finite.min(p.beams).min(flat.len()));
        let mut next = Vec::with_capacity(samples.len());
        sort_mask.clear();
        for &i in &samples {
            let (beam, token) = (i / vocab, (i % vocab) as u32);
            let mut h = hyps[beam].clone();
            h.tokens.push(token);
            h.score = flat[i];
            let piece_len = lang.tok.pieces[token as usize].chars().count();
            h.prefix = h.prefix.chars().skip(piece_len).collect();
            next.push(h);
            sort_mask.push(beam);
        }
        hyps = next;
        let length = step + 1;

        let ends = |h: &Hyp| h.tokens.last().is_some_and(|t| lang.stop_ids.contains(t));
        let norm = length_norm(length);
        for h in hyps.iter().filter(|h| ends(h)) {
            let score = (h.score / norm).exp();
            // JetBrains keeps these in a TreeSet ordered by score, so an equal score is a duplicate
            if !stash.iter().any(|x| x.score == score) {
                stash.push(Stashed { tokens: h.tokens.clone(), score });
            }
        }

        let nodes: Vec<(f64, bool)> = hyps.iter().map(|h| (h.score.exp(), ends(h))).collect();
        if nodes.iter().any(|n| n.1) {
            let keep: Vec<usize> = (0..hyps.len()).filter(|&i| !nodes[i].1).collect();
            hyps = keep.iter().map(|&i| hyps[i].clone()).collect();
            sort_mask = keep.iter().map(|&i| sort_mask[i]).collect();
            let scores: Vec<f64> = hyps.iter().map(|h| h.score).collect();
            let top = topk(&scores, p.beams.min(scores.len()));
            hyps = top.iter().map(|&i| hyps[i].clone()).collect();
            sort_mask = top.iter().map(|&i| sort_mask[i]).collect();
        }
        if hyps.is_empty() || should_stop(&nodes) {
            break;
        }
        if step + 1 < p.max_len {
            let last: Vec<u32> = hyps.iter().map(|h| *h.tokens.last().unwrap()).collect();
            dist = model::step(s, &last, &sort_mask)?.into_iter().map(|r| r.into_iter().map(f64::from).collect()).collect();
        }
    }
    stash.sort_by(|a, b| b.score.total_cmp(&a.score));
    Ok(Some(stash))
}

// TerminationStoppingCriteria: stop once every live beam is far less likely than the best finished one
fn should_stop(nodes: &[(f64, bool)]) -> bool {
    let Some(best) = nodes.iter().filter(|n| n.1).map(|n| n.0).reduce(f64::max) else {
        return false;
    };
    nodes.iter().filter(|n| !n.1).all(|n| n.0 * TERMINATION_COEF < best)
}

fn prefix_constraint(lang: &Lang, dist: &mut [Vec<f64>], hyps: &[Hyp]) {
    for (row, h) in dist.iter_mut().zip(hyps) {
        if h.prefix.is_empty() {
            continue;
        }
        let allowed = tokenizer::completion_aware_ids(&lang.tok, &h.prefix);
        for &j in &lang.vocab_ids {
            if !allowed.contains(&j) {
                row[j as usize] = f64::NEG_INFINITY;
            }
        }
    }
}

fn cumulative_constraint(row: &mut [f64], threshold: f64, size: usize) {
    let mut sum = 0.0;
    let mut keep = HashSet::new();
    for i in topk(row, size) {
        if sum >= threshold {
            break;
        }
        sum += row[i].exp();
        keep.insert(i);
    }
    if sum >= threshold {
        for (i, v) in row.iter_mut().enumerate() {
            if !keep.contains(&i) {
                *v = f64::NEG_INFINITY;
            }
        }
    }
}

// Schraudolph's exp approximation, bit-for-bit as JetBrains' fastExp
fn fast_exp(v: f64) -> f64 {
    let tmp = (1512775.0 * v + 1072632447.0) as i64;
    f64::from_bits((tmp as u64) << 32)
}

fn log_softmax(dist: &mut [Vec<f64>]) {
    for row in dist {
        let max = row.iter().copied().fold(f64::NEG_INFINITY, f64::max);
        let sum: f64 = row.iter().map(|&v| fast_exp(v - max)).sum();
        let lse = max + sum.ln().max(0.0);
        row.iter_mut().for_each(|v| *v -= lse);
    }
}

// indices of the `size` largest finite values, largest first
fn topk(data: &[f64], size: usize) -> Vec<usize> {
    let mut best: Vec<usize> = Vec::with_capacity(size + 1);
    if size == 0 {
        return best;
    }
    for (i, &v) in data.iter().enumerate() {
        if v == f64::NEG_INFINITY || (best.len() == size && v <= data[best[size - 1]]) {
            continue;
        }
        let at = best.partition_point(|&j| data[j] >= v);
        best.insert(at, i);
        best.truncate(size);
    }
    best
}

// the old bridge's cleanup: text generated past the healed prefix, up to the first terminator; keeps each hypothesis' score
fn postprocess(lang: &Lang, hyps: &[Stashed], incomplete: &str) -> Candidates {
    let skip = incomplete.chars().count();
    // different token paths decode to the same text; hyps are best first, so the first copy keeps the best score
    let mut seen = HashSet::new();
    hyps.iter()
        .filter_map(|h| {
            let raw = tokenizer::decode(&lang.tok, &h.tokens);
            let last = lang.terminators.find_iter(&raw).last()?;
            let cut = &raw[..last.end()];
            if cut.chars().count() <= skip {
                return None;
            }
            let merged: String = cut.chars().skip(skip).collect();
            let text = match lang.terminators.find(&merged) {
                Some(m) => merged[..m.start()].to_string(),
                None => merged,
            };
            (!text.is_empty() && seen.insert(text.clone())).then_some((text, h.score))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn meta_uses_the_files_extension() {
        assert_eq!(meta_text("ts", "/p/App.tsx"), ".tsx\u{20a3}/p/App\u{1033C}");
        assert_eq!(meta_text("cpp", "/p/a.h"), ".h\u{20a3}/p/a\u{1033C}");
        assert_eq!(meta_text("go", "/p/Makefile"), ".go\u{20a3}/p/Makefile\u{1033C}");
        assert_eq!(meta_text("java", ""), ".java\u{20a3}/tmp/Test\u{1033C}");
    }

    #[test]
    fn short_context_is_kept_whole() {
        let ctx: Vec<u32> = (0..50).collect();
        assert_eq!(fit_context(&[9; 10], &ctx, &[], 100, 20, CONTEXT_RATIO).unwrap(), ctx);
    }

    #[test]
    fn long_context_is_cut_to_the_ratio() {
        let ctx: Vec<u32> = (0..500).collect();
        // 0.9 * 100 - 10 constant tokens, within the 95 - 10 tokens of room
        assert_eq!(fit_context(&[9; 10], &ctx, &[], 100, 5, CONTEXT_RATIO).unwrap(), ctx[420..]);
        // capped by the room left after the generation budget
        assert_eq!(fit_context(&[9; 10], &ctx, &[], 100, 20, CONTEXT_RATIO).unwrap(), ctx[430..]);
    }

    #[test]
    fn previous_cut_is_reused_while_it_fits() {
        let ctx: Vec<u32> = (0..500).collect();
        let first = fit_context(&[9; 10], &ctx, &[], 100, 5, CONTEXT_RATIO).unwrap();
        let grown: Vec<u32> = (0..505).collect();
        assert_eq!(fit_context(&[9; 10], &grown, &first, 100, 5, CONTEXT_RATIO).unwrap()[0], first[0]);
        // once it no longer fits, a fresh cut is made
        let longer: Vec<u32> = (0..520).collect();
        assert_ne!(fit_context(&[9; 10], &longer, &first, 100, 5, CONTEXT_RATIO).unwrap()[0], first[0]);
    }

    #[test]
    fn previous_cut_survives_a_rehealed_tail() {
        let ctx: Vec<u32> = (0..2000).collect();
        let first = fit_context(&[], &ctx, &[], 1000, 20, CONTEXT_RATIO).unwrap();
        // typing changed the last two tokens instead of only appending
        let mut typed: Vec<u32> = (0..1998).collect();
        typed.extend([7777, 7778, 7779]);
        assert_eq!(fit_context(&[], &typed, &first, 1000, 20, CONTEXT_RATIO).unwrap()[0], first[0]);
    }

    #[test]
    fn oversized_constant_blocks_are_an_error() {
        assert!(fit_context(&[1; 90], &[1, 2], &[], 100, 20, CONTEXT_RATIO).is_err());
    }

    #[test]
    fn topk_orders_and_skips_masked() {
        let v = [0.1, f64::NEG_INFINITY, 0.7, 0.3, 0.7];
        assert_eq!(topk(&v, 3), vec![2, 4, 3]);
        assert_eq!(topk(&v, 0), Vec::<usize>::new());
        assert_eq!(topk(&[f64::NEG_INFINITY; 3], 2), Vec::<usize>::new());
    }

    #[test]
    fn stop_only_when_every_live_beam_is_far_behind() {
        assert!(!should_stop(&[(0.5, false), (0.4, false)]));
        assert!(should_stop(&[(0.6, true), (0.2, false)]));
        assert!(!should_stop(&[(0.6, true), (0.4, false)]));
    }

    #[test]
    fn cumulative_constraint_masks_the_tail() {
        let mut row: Vec<f64> = [0.95f64, 0.04, 0.01].iter().map(|p| p.ln()).collect();
        cumulative_constraint(&mut row, 0.9, 3);
        assert!(row[0].is_finite() && row[1] == f64::NEG_INFINITY && row[2] == f64::NEG_INFINITY);
    }

    #[test]
    fn fast_exp_is_close() {
        for v in [-5.0, -1.0, 0.0, 1.0] {
            assert!((fast_exp(v) / v.exp() - 1.0).abs() < 0.07);
        }
    }
}
