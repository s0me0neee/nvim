// Emits the same JSON as the Kotlin probe so outputs can be diffed against JetBrains' implementation.
// usage: parity tok <bpe> <cases.json>
use std::path::Path;

use flcc::tokenizer;
use serde_json::{Value, json};

fn main() -> anyhow::Result<()> {
    let args: Vec<String> = std::env::args().collect();
    match args[1].as_str() {
        "tok" => {
            let tok = tokenizer::load(Path::new(&args[2]))?;
            let cases: Vec<String> = serde_json::from_str(&std::fs::read_to_string(&args[3])?)?;
            let out: Vec<Value> = cases
                .iter()
                .map(|s| {
                    let (rolled, incomplete) = tokenizer::heal(&tok, s);
                    let tail: String = {
                        let u: Vec<u16> = s.encode_utf16().collect();
                        String::from_utf16_lossy(&u[u.len().saturating_sub(6)..])
                    };
                    let mut aware: Vec<u32> = tokenizer::completion_aware_ids(&tok, &tail).into_iter().collect();
                    aware.sort_unstable();
                    json!({ "ids": tokenizer::encode(&tok, s), "rolled": rolled, "incomplete": incomplete, "aware": aware })
                })
                .collect();
            println!("{}", serde_json::to_string_pretty(&out)?);
        }
        // logits <model.gguf> <cases.json>: each case is {"tokens": [...]}; prints the top 8 of the last position
        "logits" => {
            let mut backend = llama_cpp_2::llama_backend::LlamaBackend::init()?;
            backend.void_logs();
            let gpu = std::env::var("FLCC_GPU").map_or(true, |v| v != "0");
            let model = flcc::model::load_model(&backend, Path::new(&args[2]), gpu)?;
            let mut s = flcc::model::new_session(&backend, &model, 3, 20, 0, 4)?;
            let cases: Vec<Value> = serde_json::from_str(&std::fs::read_to_string(&args[3])?)?;
            let mut out = Vec::new();
            for c in &cases {
                let tokens: Vec<u32> = serde_json::from_value(c["tokens"].clone())?;
                let t0 = std::time::Instant::now();
                let (logits, reused) = flcc::model::prefill(&mut s, &tokens, &|| false)?.expect("never cancelled");
                let ms = t0.elapsed().as_secs_f64() * 1e3;
                let mut idx: Vec<usize> = (0..logits.len()).collect();
                idx.sort_by(|&a, &b| logits[b].total_cmp(&logits[a]));
                // compare as log-probs: the JetBrains engine returns normalized values
                let max = logits[idx[0]] as f64;
                let lse = max + logits.iter().map(|&x| (x as f64 - max).exp()).sum::<f64>().ln();
                let top: Vec<Value> = idx[..8].iter().map(|&i| json!([i, logits[i] as f64 - lse])).collect();
                out.push(json!({ "n": tokens.len(), "reused": reused, "ms": ms, "n_vocab": logits.len(), "top": top }));
            }
            println!("{}", serde_json::to_string_pretty(&out)?);
        }
        // complete <model dir> <ext> <beams> <cases.json>: each case is {"prefix", "suffix"}; prints candidates
        "complete" => {
            llama_cpp_2::send_logs_to_tracing(llama_cpp_2::LogOptions::default().with_logs_enabled(false));
            let backend = llama_cpp_2::llama_backend::LlamaBackend::init()?;
            let dir = Path::new(&args[2]);
            let p = flcc::generate::Params { ext: args[3].clone(), fim: true, max_len: 20, beams: args[4].parse()?, cum_prob: 0.999 };
            let model = flcc::model::load_model(&backend, &dir.join("flcc.model"), true)?;
            let mut s = flcc::model::new_session(&backend, &model, p.beams, p.max_len, 0, 4)?;
            let mut lang = flcc::generate::new_lang(tokenizer::load(&dir.join("flcc.bpe"))?, &p.ext);
            let cases: Vec<Value> = serde_json::from_str(&std::fs::read_to_string(&args[5])?)?;
            let mut out = Vec::new();
            for c in &cases {
                let t0 = std::time::Instant::now();
                let (cands, st) = flcc::generate::complete(&mut s, &mut lang, &p, c["prefix"].as_str().unwrap(), c["suffix"].as_str().unwrap(), c["filename"].as_str().unwrap_or("/tmp/Test"), &|| false)?.expect("never cancelled");
                eprintln!("{:.1}ms prompt={} reused={}", t0.elapsed().as_secs_f64() * 1e3, st.prompt_tokens, st.reused_tokens);
                out.push(json!(cands.iter().map(|c| &c.0).collect::<Vec<_>>()));
            }
            println!("{}", serde_json::to_string_pretty(&out)?);
        }
        other => anyhow::bail!("unknown mode {other}"),
    }
    Ok(())
}
