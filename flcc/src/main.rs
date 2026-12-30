// HTTP completion server: /health and /complete, one loaded model at a time, flcc.json hot reload.
use std::collections::HashMap;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime};

use anyhow::{Context, Result, anyhow};
use clap::Parser;
use clap::builder::BoolishValueParser;
use llama_cpp_2::llama_backend::LlamaBackend;
use llama_cpp_2::model::LlamaModel;
use serde_json::{Value, json};

use flcc::config::{self, Config, Format, ModelCfg};
use flcc::{generate, model, qwen, tokenizer};

#[derive(Parser)]
#[command(about = "Local full-line code completion server for JetBrains FLCC and Qwen2.5-Coder models")]
struct Args {
    /// flcc.json to serve (hot reloaded)
    #[arg(long, env = "FLCC_CONFIG")]
    config: Option<PathBuf>,
    /// port to listen on; 0 picks a free one; defaults to bridge.port from the config
    #[arg(long, env = "FLCC_PORT")]
    port: Option<u16>,
    /// exit when stdin closes, so the parent's death takes the server down too
    #[arg(long, env = "FLCC_EXIT_ON_STDIN_EOF", value_parser = BoolishValueParser::new(), default_value_t = false)]
    exit_on_stdin_eof: bool,
    #[arg(long, env = "FLCC_THREADS", default_value_t = default_threads())]
    threads: i32,
    /// run the model on the CPU even when a GPU backend is compiled in
    #[arg(long, env = "FLCC_CPU", value_parser = BoolishValueParser::new(), default_value_t = false)]
    cpu: bool,
}

// half the logical cores is about the physical ones; past 8 this small model stops scaling
fn default_threads() -> i32 {
    std::thread::available_parallelism().map_or(4, |n| (n.get() / 2).clamp(4, 8) as i32)
}

struct Shared {
    cfg: Mutex<Config>,
    active: Mutex<Option<String>>,
    // newest request number per client; a client's older requests are abandoned
    latest: Mutex<HashMap<String, u64>>,
}

enum Msg {
    Complete(Job),
    ConfigChanged,
    // free the model and backend, then ack; ggml's exit-time teardown asserts if they are still alive
    Shutdown(Sender<()>),
}

struct Job {
    language: String,
    prefix: String,
    suffix: String,
    filename: String,
    // empty: never superseded
    client: String,
    seq: u64,
    reply: Sender<Result<Value>>,
}

fn superseded(shared: &Shared, job: &Job) -> bool {
    !job.client.is_empty() && shared.latest.lock().unwrap().get(&job.client).is_some_and(|&n| n > job.seq)
}

fn main() {
    // llama.cpp otherwise writes the weights through CPU-mapped video memory: 75 s instead of 0.5 s on an RTX 3060
    if std::env::var_os("GGML_VK_DISABLE_HOST_VISIBLE_VIDMEM").is_none() {
        // SAFETY: no other thread is running yet
        unsafe { std::env::set_var("GGML_VK_DISABLE_HOST_VISIBLE_VIDMEM", "1") };
    }
    if let Err(e) = run(Args::parse()) {
        eprintln!("flcc: {e:#}");
        std::process::exit(1);
    }
}

fn run(args: Args) -> Result<()> {
    let config_path = match args.config {
        Some(p) => p,
        None => dirs::home_dir().context("no home directory")?.join(".config/nvim/flcc.json"),
    };
    let cfg = config::load(&config_path)?;
    let port = args.port.or(cfg.bridge.port).unwrap_or(8016);
    let (host, hotload) = (cfg.bridge.host.clone(), cfg.hotload);
    let shared = Arc::new(Shared { cfg: Mutex::new(cfg), active: Mutex::new(None), latest: Mutex::new(HashMap::new()) });

    llama_cpp_2::send_logs_to_tracing(llama_cpp_2::LogOptions::default().with_logs_enabled(false));
    let backend = LlamaBackend::init().context("initializing llama.cpp")?;
    let (tx, rx) = mpsc::channel();
    {
        let shared = shared.clone();
        let (threads, gpu) = (args.threads, !args.cpu);
        std::thread::spawn(move || {
            let ack = engine_loop(&backend, &shared, &rx, threads, gpu);
            drop(backend);
            if let Some(ack) = ack {
                let _ = ack.send(());
            }
        });
    }
    if args.exit_on_stdin_eof {
        let tx = tx.clone();
        std::thread::spawn(move || {
            let mut buf = [0u8; 256];
            let mut stdin = std::io::stdin();
            while matches!(stdin.read(&mut buf), Ok(n) if n > 0) {}
            let (ack, done) = mpsc::channel();
            if tx.send(Msg::Shutdown(ack)).is_ok() {
                let _ = done.recv_timeout(Duration::from_secs(3));
            }
            std::process::exit(0);
        });
    }
    if hotload {
        let (shared, tx) = (shared.clone(), tx.clone());
        std::thread::spawn(move || watch_config(&config_path, &shared, &tx));
    }

    let server = tiny_http::Server::http((host.as_str(), port)).map_err(|e| anyhow!("listening on {host}:{port}: {e}"))?;
    let port = server.server_addr().to_ip().map_or(port, |a| a.port());
    println!("FLCC server listening on http://{host}:{port}");
    // nvim waits for this exact line to learn the port
    println!("FLCC_READY port={port}");
    std::io::stdout().flush().ok();

    for request in server.incoming_requests() {
        let (shared, tx) = (shared.clone(), tx.clone());
        std::thread::spawn(move || handle(request, &shared, &tx, port));
    }
    Ok(())
}

fn handle(mut request: tiny_http::Request, shared: &Shared, tx: &Sender<Msg>, port: u16) {
    let t0 = Instant::now();
    let result = match request.url() {
        "/health" => Ok(health(shared, port)),
        "/complete" => complete(&mut request, shared, tx, t0),
        _ => Err(anyhow!("not found")),
    };
    let (code, body) = match result {
        Ok(v) => (200, v),
        Err(e) => (if request.url() == "/complete" || request.url() == "/health" { 500 } else { 404 }, json!({ "error": format!("{e:#}") })),
    };
    let header = tiny_http::Header::from_bytes("Content-Type", "application/json").expect("static header");
    let response = tiny_http::Response::from_string(body.to_string()).with_status_code(code).with_header(header);
    let _ = request.respond(response);
}

fn health(shared: &Shared, port: u16) -> Value {
    let cfg = shared.cfg.lock().unwrap();
    json!({
        "status": "ok",
        "backend": "llama.cpp",
        "active_language": *shared.active.lock().unwrap(),
        "profile": cfg.profile,
        "bridge_port": port,
        "pid": std::process::id(),
        "languages": cfg.models.keys().collect::<Vec<_>>(),
    })
}

fn complete(request: &mut tiny_http::Request, shared: &Shared, tx: &Sender<Msg>, t0: Instant) -> Result<Value> {
    let mut body = String::new();
    request.as_reader().read_to_string(&mut body)?;
    let req: Value = serde_json::from_str(&body).context("request body is not JSON")?;
    let field = |k: &str| req.get(k).and_then(Value::as_str).unwrap_or("").to_string();
    let (reply, wait) = mpsc::channel();
    let language = req.get("language").and_then(Value::as_str).unwrap_or("java");
    let client = field("client");
    let seq = if client.is_empty() {
        0
    } else {
        let mut latest = shared.latest.lock().unwrap();
        let n = latest.entry(client.clone()).or_default();
        *n += 1;
        *n
    };
    let job = Job {
        language: config::normalize_language(language),
        prefix: field("prefix"),
        suffix: field("suffix"),
        filename: field("filename"),
        client,
        seq,
        reply,
    };
    tx.send(Msg::Complete(job)).map_err(|_| anyhow!("engine thread is gone"))?;
    let mut out = wait.recv().map_err(|_| anyhow!("engine thread dropped the request"))??;
    out["total_ms"] = json!(t0.elapsed().as_secs_f64() * 1e3);
    Ok(out)
}

// modification time and size of each model file
type FileStamps = Vec<Option<(SystemTime, u64)>>;

// a load that failed for these settings and files; retried only once either changes
struct LoadFailure {
    cfg: ModelCfg,
    files: FileStamps,
    error: String,
}

fn model_files(cfg: &ModelCfg) -> FileStamps {
    config::model_files(cfg.format).iter().map(|f| std::fs::metadata(cfg.dir.join(f)).and_then(|m| Ok((m.modified()?, m.len()))).ok()).collect()
}

fn engine_loop(backend: &LlamaBackend, shared: &Shared, rx: &Receiver<Msg>, threads: i32, gpu: bool) -> Option<Sender<()>> {
    let mut pending = None;
    let mut failures: Vec<LoadFailure> = Vec::new();
    loop {
        let msg = match pending.take() {
            Some(msg) => msg,
            None => rx.recv().ok()?,
        };
        let job = match msg {
            Msg::Complete(job) => job,
            Msg::ConfigChanged => continue,
            Msg::Shutdown(ack) => return Some(ack),
        };
        let Some(cfg) = shared.cfg.lock().unwrap().models.get(&job.language).cloned() else {
            let _ = job.reply.send(Err(anyhow!("unsupported language: {}", job.language)));
            continue;
        };
        // otherwise every keystroke would retry a model that is missing or broken
        let files = model_files(&cfg);
        if let Some(f) = failures.iter().find(|f| config::same_model(&f.cfg, &cfg) && f.files == files) {
            let _ = job.reply.send(Err(anyhow!("{} (fix the model or flcc.json to retry)", f.error)));
            continue;
        }
        match serve_language(backend, shared, rx, job, &cfg, &files, threads, gpu) {
            Ok(next) => pending = next,
            Err(error) => {
                failures.retain(|f| !config::same_model(&f.cfg, &cfg));
                failures.push(LoadFailure { cfg, files, error });
            }
        }
    }
}

fn load_failed(language: &str, job: Job, e: anyhow::Error) -> String {
    let error = format!("{e:#}").replace('\n', " ");
    println!("LOAD_FAILED language={language} error={error}");
    let _ = job.reply.send(Err(e));
    error
}

// what turns a request into a prompt for the loaded weights
enum Engine {
    Flcc(Box<generate::Lang>),
    Qwen(qwen::Lang),
}

fn new_engine(cfg: &ModelCfg, llama: &LlamaModel) -> Result<Engine> {
    Ok(match cfg.format {
        Format::Flcc => Engine::Flcc(Box::new(generate::new_lang(tokenizer::load(&cfg.dir.join("flcc.bpe"))?, &cfg.ext))),
        Format::Qwen => Engine::Qwen(qwen::new_lang(llama)?),
    })
}

// keeps one model loaded and answers requests for every language that shares it;
// returns the message it can't handle with this model, or the load error
#[allow(clippy::too_many_arguments)]
fn serve_language(
    backend: &LlamaBackend,
    shared: &Shared,
    rx: &Receiver<Msg>,
    first: Job,
    cfg: &ModelCfg,
    files: &FileStamps,
    threads: i32,
    gpu: bool,
) -> std::result::Result<Option<Msg>, String> {
    let mut language = first.language.clone();
    let t0 = Instant::now();
    // nvim turns these lines into progress UI
    println!("LOADING language={language} model={}", cfg.model_id);
    let gpu = gpu && config::wants_gpu(cfg);
    let weights = cfg.dir.join(config::model_files(cfg.format)[0]);
    let loaded = model::load_model(backend, &weights, gpu).and_then(|m| new_engine(cfg, &m).map(|e| (m, e)));
    let (llama, mut engine) = match loaded {
        Ok(v) => v,
        Err(e) => return Err(load_failed(&language, first, e)),
    };
    let mut session = match model::new_session(backend, &llama, cfg.beams, cfg.max_len, cfg.context, threads) {
        Ok(s) => s,
        Err(e) => return Err(load_failed(&language, first, e)),
    };
    let load_ms = t0.elapsed().as_secs_f64() * 1e3;
    println!("HOTLOAD language={language} model={} load_ms={load_ms:.1} device={}", cfg.model_id, model::device_name(gpu));
    *shared.active.lock().unwrap() = Some(language.clone());

    // settings for a language if it can run on the loaded model
    let compatible = |lang: &str| shared.cfg.lock().unwrap().models.get(lang).filter(|c| config::same_model(c, cfg)).cloned();
    let unload = |language: &str, msg: Option<Msg>| {
        *shared.active.lock().unwrap() = None;
        println!("UNLOADED language={language}");
        Ok(msg)
    };
    let mut job = first;
    let mut job_cfg = cfg.clone();
    let mut cold = true;
    loop {
        if job.language != language {
            language = job.language.clone();
            println!("ACTIVE language={language}");
            *shared.active.lock().unwrap() = Some(language.clone());
        }
        let params = generate::Params { ext: job_cfg.ext.clone(), fim: job_cfg.fim, max_len: job_cfg.max_len, beams: job_cfg.beams, cum_prob: job_cfg.cum_prob };
        let t = Instant::now();
        let cancelled = || superseded(shared, &job);
        let done = match &mut engine {
            Engine::Flcc(lang) => generate::complete(&mut session, lang, &params, &job.prefix, &job.suffix, &job.filename, &cancelled),
            Engine::Qwen(lang) => qwen::complete(&mut session, &llama, lang, params.max_len, &job.prefix, &job.suffix, &cancelled),
        };
        let result = done.map(|done| {
            let Some((scored, stats)) = done else {
                return json!({ "language": language, "superseded": true, "candidates": [], "scores": [] });
            };
            let (candidates, scores): (Vec<String>, Vec<f64>) = scored.into_iter().unzip();
            json!({
                "language": language,
                "model": format!("{} {}", job_cfg.model_id, job_cfg.version),
                "engine_ms": t.elapsed().as_secs_f64() * 1e3,
                "cold_load": cold,
                "load_ms": if cold { load_ms } else { 0.0 },
                "prompt_tokens": stats.prompt_tokens,
                "reused_tokens": stats.reused_tokens,
                "candidates": candidates,
                "scores": scores,
            })
        });
        let _ = job.reply.send(result);
        cold = false;
        loop {
            match rx.recv() {
                Err(_) => return unload(&language, None),
                // drop the model as soon as the active language no longer runs on it
                Ok(Msg::ConfigChanged) if compatible(&language).is_none() => return unload(&language, None),
                Ok(Msg::ConfigChanged) => continue,
                Ok(msg @ Msg::Shutdown(_)) => return unload(&language, Some(msg)),
                Ok(Msg::Complete(next)) => match compatible(&next.language) {
                    // an installed update replaced the files: load them instead of serving the old weights
                    Some(_) if model_files(cfg) != *files => return unload(&language, Some(Msg::Complete(next))),
                    Some(c) => {
                        job_cfg = c;
                        job = next;
                        break;
                    }
                    None => return unload(&language, Some(Msg::Complete(next))),
                },
            }
        }
    }
}

// polls mtime: cheap, and works the same on every platform and for editors that replace the file
fn watch_config(path: &Path, shared: &Shared, tx: &Sender<Msg>) {
    let mtime = |p: &Path| std::fs::metadata(p).and_then(|m| m.modified()).ok();
    let mut last: Option<SystemTime> = mtime(path);
    loop {
        std::thread::sleep(Duration::from_secs(1));
        let now = mtime(path);
        if now.is_none() || now == last {
            continue;
        }
        last = now;
        match config::load(path) {
            Ok(cfg) => {
                println!("RELOAD profile={} languages={:?}", cfg.profile, cfg.models.keys().collect::<Vec<_>>());
                *shared.cfg.lock().unwrap() = cfg;
                if tx.send(Msg::ConfigChanged).is_err() {
                    return;
                }
            }
            Err(e) => println!("RELOAD failed, keeping previous config: {e:#}"),
        }
        std::io::stdout().flush().ok();
    }
}
