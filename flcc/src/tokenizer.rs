// Port of JetBrains' YouTokenToMe-style BPE (fullLine.local tokenizer) plus its vocab trie and token healing.
use std::cmp::Reverse;
use std::collections::{BinaryHeap, HashMap, HashSet};
use std::path::Path;

use anyhow::{Context, Result, bail};

// every line starts with this token; it decodes to "\n"
pub const NEWLINE_ID: u32 = 4;
const UNKNOWN_BASE: u32 = 1_000_000_000;

pub struct Tokenizer {
    char2id: HashMap<u32, u32>,
    rule2id: HashMap<u64, u32>,
    rules: Vec<(u32, u32, u32)>,
    pub unk_id: u32,
    pub vocab_size: usize,
    // id -> text, as the Java side decodes it
    pub pieces: Vec<String>,
    // text -> id; on duplicate texts the higher id wins, like Kotlin's toMap
    pub vocab: HashMap<String, u32>,
    // vocab entries sorted by UTF-16 order (Java String.compareTo)
    sorted: Vec<(String, u32)>,
    heal_threshold: usize,
}

pub fn load(path: &Path) -> Result<Tokenizer> {
    let text = std::fs::read_to_string(path).with_context(|| format!("reading {}", path.display()))?;
    let mut nums = text.split_ascii_whitespace().map(|s| s.parse::<i64>());
    let mut next = || -> Result<i64> { Ok(nums.next().context("truncated bpe file")??) };
    let n_chars = next()? as usize;
    let n_rules = next()? as usize;
    let mut char2id = HashMap::with_capacity(n_chars);
    let mut id2char = HashMap::with_capacity(n_chars);
    for _ in 0..n_chars {
        let cp = next()? as u32;
        let id = next()? as u32;
        char2id.insert(cp, id);
        id2char.insert(id, cp);
    }
    let mut rules = Vec::with_capacity(n_rules);
    let mut rule2id = HashMap::with_capacity(n_rules);
    for i in 0..n_rules {
        let (x, y, z) = (next()? as u32, next()? as u32, next()? as u32);
        rules.push((x, y, z));
        rule2id.insert(comb(x, y), i as u32);
    }
    let unk = next()?;
    let pad = next()?;
    let bos = next()?;
    let eos = next()?;
    let n_special = [unk, pad, bos, eos].iter().filter(|&&v| v != -1).count();
    let vocab_size = n_rules + n_chars + n_special;
    if id2char.get(&NEWLINE_ID) != Some(&10) {
        bail!("unexpected bpe model: token {NEWLINE_ID} is not a newline");
    }

    let mut recipe: HashMap<u32, Vec<u32>> = id2char.keys().map(|&id| (id, vec![id])).collect();
    for &(x, y, z) in &rules {
        let mut r = recipe.get(&x).cloned().unwrap_or_default();
        r.extend(recipe.get(&y).cloned().unwrap_or_default());
        recipe.insert(z, r);
    }
    let mut pieces = Vec::with_capacity(vocab_size);
    for id in 0..vocab_size as i64 {
        let s = if id == unk {
            "<UNK>".to_string()
        } else if id == pad {
            "<PAD>".to_string()
        } else if id == bos {
            "<BOS>".to_string()
        } else if id == eos {
            "<EOS>".to_string()
        } else {
            let r = recipe.get(&(id as u32)).with_context(|| format!("bpe model has no recipe for id {id}"))?;
            // Java casts code points to a 16-bit char, so non-BMP symbols lose their high bits
            r.iter().map(|sym| char::from_u32(id2char[sym] & 0xFFFF).unwrap_or('\u{FFFD}')).collect()
        };
        pieces.push(s);
    }
    let mut vocab = HashMap::with_capacity(vocab_size);
    for (id, s) in pieces.iter().enumerate() {
        vocab.insert(s.clone(), id as u32);
    }
    let mut sorted: Vec<(String, u32)> = vocab.iter().map(|(s, &id)| (s.clone(), id)).collect();
    sorted.sort_by(|a, b| a.0.encode_utf16().cmp(b.0.encode_utf16()));
    let mut lengths: Vec<usize> = vocab.keys().map(|s| s.encode_utf16().count()).collect();
    lengths.sort_unstable();
    let heal_threshold = lengths[(lengths.len() as f64 * 0.999) as usize];

    Ok(Tokenizer {
        char2id,
        rule2id,
        rules,
        unk_id: unk.max(0) as u32,
        vocab_size,
        pieces,
        vocab,
        sorted,
        heal_threshold,
    })
}

fn comb(a: u32, b: u32) -> u64 {
    ((a as u64) << 32) | b as u64
}

#[derive(Clone, Copy)]
struct Node {
    token: u32,
    prev: isize,
    next: isize,
}

pub fn encode(tok: &Tokenizer, text: &str) -> Vec<u32> {
    let chars: Vec<u32> = text.chars().map(|c| c as u32).collect();
    let mut out = Vec::new();
    let mut i = 0;
    let mut list: Vec<Node> = Vec::new();
    let mut heap: BinaryHeap<Reverse<(u32, usize)>> = BinaryHeap::new();
    // only newlines separate words, and runs of them collapse
    while i < chars.len() {
        list.clear();
        heap.clear();
        while i < chars.len() && chars[i] == 10 {
            i += 1;
        }
        let begin = i;
        while i < chars.len() && chars[i] != 10 {
            i += 1;
        }
        let end = i;
        let mut next_unknown = UNKNOWN_BASE;
        list.push(Node { token: NEWLINE_ID, prev: -1, next: 1 });
        let mut j = begin;
        while j < end {
            let pos = list.len() as isize;
            if let Some(&id) = tok.char2id.get(&chars[j]) {
                list.push(Node { token: id, prev: pos - 1, next: pos + 1 });
                j += 1;
            } else {
                while j < end && !tok.char2id.contains_key(&chars[j]) {
                    j += 1;
                }
                list.push(Node { token: next_unknown, prev: pos - 1, next: pos + 1 });
                next_unknown += 1;
            }
        }
        list.last_mut().unwrap().next = -1;

        let push = |list: &[Node], heap: &mut BinaryHeap<Reverse<(u32, usize)>>, pos: usize| {
            let second = list[pos].next as usize;
            if let Some(&rule) = tok.rule2id.get(&comb(list[pos].token, list[second].token)) {
                heap.push(Reverse((rule, pos)));
            }
        };
        for p in 0..list.len().saturating_sub(1) {
            push(&list, &mut heap, p);
        }
        while let Some(Reverse((rule, pos1))) = heap.pop() {
            let (x, y, z) = tok.rules[rule as usize];
            let pos2 = list[pos1].next;
            if list[pos1].token != x || pos2 == -1 || list[pos2 as usize].token != y {
                continue;
            }
            let pos2 = pos2 as usize;
            let pos0 = list[pos1].prev;
            let pos3 = list[pos2].next;
            list[pos2] = Node { token: 0, prev: -1, next: -1 };
            list[pos1] = Node { token: z, prev: pos0, next: pos3 };
            if pos3 != -1 {
                list[pos3 as usize].prev = pos1 as isize;
            }
            if pos0 != -1 {
                push(&list, &mut heap, pos0 as usize);
            }
            if pos3 != -1 {
                push(&list, &mut heap, pos1);
            }
        }
        let mut p = list.iter().position(|n| n.token != 0).map_or(-1, |p| p as isize);
        while p != -1 {
            let t = list[p as usize].token;
            out.push(if t >= UNKNOWN_BASE { tok.unk_id } else { t });
            p = list[p as usize].next;
        }
    }
    out
}

pub fn decode(tok: &Tokenizer, ids: &[u32]) -> String {
    ids.iter().map(|&id| tok.pieces[id as usize].as_str()).collect()
}

// sorted-vocab range of entries starting with `prefix` (the trie subtree)
fn prefix_range(tok: &Tokenizer, prefix: &str) -> std::ops::Range<usize> {
    if prefix.is_empty() {
        return 0..0;
    }
    let p: Vec<u16> = prefix.encode_utf16().collect();
    let lo = tok.sorted.partition_point(|(s, _)| s.encode_utf16().lt(p.iter().copied()));
    let hi = lo + tok.sorted[lo..].partition_point(|(s, _)| s.encode_utf16().take(p.len()).eq(p.iter().copied()));
    lo..hi
}

pub fn ids_with_prefix(tok: &Tokenizer, prefix: &str) -> Vec<u32> {
    tok.sorted[prefix_range(tok, prefix)].iter().map(|e| e.1).collect()
}

// tokens that extend `prefix`, plus tokens that are a prefix of it whose remainder some token can still start
pub fn completion_aware_ids(tok: &Tokenizer, prefix: &str) -> HashSet<u32> {
    let mut ids: HashSet<u32> = ids_with_prefix(tok, prefix).into_iter().collect();
    for (k, _) in prefix.char_indices().skip(1) {
        if let Some(&id) = tok.vocab.get(&prefix[..k])
            && !prefix_range(tok, &prefix[k..]).is_empty()
        {
            ids.insert(id);
        }
    }
    ids
}

pub fn ids_matching(tok: &Tokenizer, re: &regex::Regex) -> HashSet<u32> {
    tok.vocab.iter().filter(|(s, _)| re.is_match(s)).map(|(_, &id)| id).collect()
}

// TokenHealing.resolveIncompleteContext: splits off a trailing partial token so the model can regenerate it
pub fn heal(tok: &Tokenizer, context: &str) -> (String, String) {
    let last_line = context.rsplit(['\n', '⇥', '⇤', 'Æ']).next().unwrap_or("");
    let suffix = longest_suffix(tok, last_line);
    if suffix.is_empty() {
        (context.to_string(), String::new())
    } else {
        (context[..context.len() - suffix.len()].to_string(), suffix)
    }
}

fn longest_suffix(tok: &Tokenizer, line: &str) -> String {
    if line.is_empty() {
        return String::new();
    }
    let units: Vec<u16> = line.encode_utf16().collect();
    let tail = String::from_utf16_lossy(&units[units.len().saturating_sub(tok.heal_threshold)..]);
    let bounds: Vec<usize> = tail.char_indices().map(|(b, _)| b).chain([tail.len()]).collect();
    for &b in &bounds {
        let suffix = &tail[b..];
        let found = filter_suffixes(tok, &tail[..b], ids_with_prefix(tok, suffix));
        if let Some(&first) = found.first() {
            let token = &tok.pieces[first as usize];
            let ends_in_letter = token.chars().last().is_some_and(char::is_alphabetic);
            if found.len() == 1 && token == suffix && !ends_in_letter {
                return String::new();
            }
            return suffix.to_string();
        }
    }
    String::new()
}

// keep candidates that the tokenizer would actually produce as the last token after `prefix`
fn filter_suffixes(tok: &Tokenizer, prefix: &str, ids: Vec<u32>) -> Vec<u32> {
    if ids.is_empty() || prefix.is_empty() {
        return ids;
    }
    ids.into_iter()
        .filter(|&id| encode(tok, &format!("{prefix}{}", tok.pieces[id as usize])).last() == Some(&id))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    // needs an installed model; skipped otherwise so the suite runs on a fresh checkout
    fn java() -> Option<Tokenizer> {
        let path = std::env::var_os("FLCC_TEST_BPE")
            .map(std::path::PathBuf::from)
            .or_else(|| dirs::home_dir().map(|h| h.join(".local/share/nvim/flcc/java/flcc.bpe")))?;
        path.exists().then(|| load(&path).unwrap())
    }

    #[test]
    fn encode_decode_roundtrip() {
        let Some(tok) = java() else { return };
        for text in ["public static int add(int a, int b) {", "    return a + b;", "x"] {
            let ids = encode(&tok, text);
            assert_eq!(ids[0], NEWLINE_ID, "every word starts with the newline token");
            assert_eq!(decode(&tok, &ids), format!("\n{text}"));
        }
    }

    #[test]
    fn healing_splits_off_a_completable_tail() {
        let Some(tok) = java() else { return };
        let mut healed = 0;
        for text in ["class A {\n    System.out.prin", "int x = getVal", "    retu", "a.b"] {
            let (rolled, incomplete) = heal(&tok, text);
            assert_eq!(format!("{rolled}{incomplete}"), text);
            if !incomplete.is_empty() {
                healed += 1;
                assert!(!completion_aware_ids(&tok, &incomplete).is_empty(), "{incomplete:?} must stay completable");
            }
        }
        assert!(healed > 0, "some partial identifier should be healed");
    }
}
