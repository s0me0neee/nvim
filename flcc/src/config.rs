use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};
use serde::Deserialize;

#[derive(Deserialize, Clone, PartialEq, Debug)]
pub struct ModelCfg {
    #[serde(default)]
    pub model_id: String,
    #[serde(default)]
    pub version: String,
    pub dir: PathBuf,
    pub ext: String,
    #[serde(default = "yes")]
    pub fim: bool,
    #[serde(default = "default_max_len")]
    pub max_len: usize,
    #[serde(default = "default_beams")]
    pub beams: usize,
    #[serde(default = "default_cum_prob")]
    pub cum_prob: f64,
}

#[derive(Deserialize, Clone, PartialEq, Debug)]
pub struct Bridge {
    #[serde(default = "default_host")]
    pub host: String,
    pub port: Option<u16>,
}

impl Default for Bridge {
    fn default() -> Self {
        Bridge { host: default_host(), port: None }
    }
}

#[derive(Deserialize, Clone, PartialEq, Debug)]
pub struct Config {
    #[serde(default)]
    pub profile: String,
    #[serde(default)]
    pub bridge: Bridge,
    // false: flcc.json is read once at startup
    #[serde(default = "yes")]
    pub hotload: bool,
    pub models: BTreeMap<String, ModelCfg>,
}

// languages with the same weights and session shape can share one loaded model (e.g. js/ts/jsx/tsx)
pub fn same_model(a: &ModelCfg, b: &ModelCfg) -> bool {
    a.dir == b.dir && a.beams == b.beams && a.max_len == b.max_len
}

fn yes() -> bool {
    true
}
fn default_host() -> String {
    "127.0.0.1".to_string()
}
fn default_max_len() -> usize {
    20
}
fn default_beams() -> usize {
    2
}
fn default_cum_prob() -> f64 {
    0.999
}

pub fn load(path: &Path) -> Result<Config> {
    let text = std::fs::read_to_string(path).with_context(|| format!("reading {}", path.display()))?;
    let mut cfg: Config = serde_json::from_str(&text).with_context(|| format!("parsing {}", path.display()))?;
    if cfg.models.is_empty() {
        bail!("no models in {}", path.display());
    }
    for (lang, m) in cfg.models.iter_mut() {
        if m.beams == 0 || m.max_len == 0 {
            bail!("{lang}: beams and max_len must be positive");
        }
        m.dir = expand_home(&m.dir);
    }
    Ok(cfg)
}

fn expand_home(p: &Path) -> PathBuf {
    // not $HOME: Windows usually has none
    match (p.strip_prefix("~"), dirs::home_dir()) {
        (Ok(rest), Some(home)) => home.join(rest),
        _ => p.to_path_buf(),
    }
}

pub fn normalize_language(lang: &str) -> String {
    match lang.to_lowercase().as_str() {
        "c++" | "cxx" | "cc" => "cpp".to_string(),
        "py" => "python".to_string(),
        "rs" => "rust".to_string(),
        other => other.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn write(name: &str, text: &str) -> PathBuf {
        let path = std::env::temp_dir().join(format!("flcc-test-{}-{name}.json", std::process::id()));
        std::fs::write(&path, text).unwrap();
        path
    }

    #[test]
    fn defaults_and_home_expansion() {
        let path = write("defaults", r#"{"models": {"java": {"dir": "~/m/java", "ext": "java", "unknown_key": 1}}}"#);
        let cfg = load(&path).unwrap();
        let m = &cfg.models["java"];
        assert_eq!((m.fim, m.max_len, m.beams, m.cum_prob), (true, 20, 2, 0.999));
        assert!(cfg.hotload);
        assert_eq!(cfg.bridge.host, "127.0.0.1");
        assert!(!m.dir.starts_with("~") && m.dir.ends_with("m/java"));
        std::fs::remove_file(path).ok();
    }

    #[test]
    fn rejects_bad_configs() {
        for (name, text) in [("empty", r#"{"models": {}}"#), ("zero", r#"{"models": {"a": {"dir": "/x", "ext": "a", "beams": 0}}}"#), ("json", "{")] {
            let path = write(name, text);
            assert!(load(&path).is_err(), "{name} should fail");
            std::fs::remove_file(path).ok();
        }
    }

    #[test]
    fn languages_normalize() {
        assert_eq!(normalize_language("C++"), "cpp");
        assert_eq!(normalize_language("py"), "python");
        assert_eq!(normalize_language("typescriptreact"), "typescriptreact");
    }
}
