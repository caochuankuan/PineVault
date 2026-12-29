//! 调用方 origin 校验。
//!
//! Chrome Native Messaging 调用宿主二进制时，`argv[1]` 为调用方 origin，例如
//! `chrome-extension://<32 位小写字母 id>/`；Windows 还会附加
//! `--parent-window=<hex>` 参数。
//!
//! 安全约束：
//! - `chrome-extension://` 严格校验 32 个 `a-p` 小写字符（Chrome 扩展 ID 字母表）；
//! - `moz-extension://` / `mozilla-addon://` 兼容非空合法扩展 ID；
//! - 拒绝空参数、`http(s)://` 等普通网站来源；
//! - 默认白名单仅放行 argv 给出的单一 origin；可用环境变量
//!   `PINEVAULT_ALLOWED_ORIGINS`（逗号分隔）或 `--allowed-origins=` 二次放行。

use std::path::PathBuf;

/// 已解析的调用方 origin。
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Origin {
    /// 归一化 scheme：`chrome-extension` / `moz-extension` / `mozilla-addon`。
    pub scheme: String,
    /// 扩展 ID。
    pub extension_id: String,
    /// 归一化完整 origin：`scheme://id/`。
    pub normalized: String,
}

/// origin 校验失败原因。
#[derive(Debug, PartialEq, Eq)]
pub enum OriginError {
    /// 未提供 origin 参数。
    EmptyArgument,
    /// 不支持的 scheme（如 `https` / `http` / `file`）。
    UnsupportedScheme(String),
    /// 扩展 ID 非法（长度 / 字符表不符）。
    InvalidExtensionId(String),
    /// 被白名单拒绝。
    RejectedByWhitelist(String),
}

impl std::fmt::Display for OriginError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            OriginError::EmptyArgument => write!(f, "origin argument is empty"),
            OriginError::UnsupportedScheme(s) => write!(f, "unsupported origin scheme: {s}"),
            OriginError::InvalidExtensionId(s) => write!(f, "invalid extension id: {s}"),
            OriginError::RejectedByWhitelist(s) => write!(f, "origin not allowed: {s}"),
        }
    }
}

impl std::error::Error for OriginError {}

/// Chrome 扩展 ID 字母表：a-p 共 16 个小写字母，固定 32 位。
fn is_chrome_extension_id(id: &str) -> bool {
    id.len() == 32 && id.bytes().all(|b| (b'a'..=b'p').contains(&b))
}

/// Firefox / 通用扩展 ID 合法字符：非空，字母数字、点、下划线、短横线、@、
/// 以及 legacy UUID 形式的花括号 `{}`。
fn is_generic_extension_id(id: &str) -> bool {
    !id.is_empty()
        && id.bytes().all(|b| {
            b.is_ascii_alphanumeric()
                || matches!(b, b'.' | b'_' | b'-' | b'@' | b'{' | b'}')
        })
}

/// 解析并校验 origin 字符串。
pub fn parse_origin(input: &str) -> Result<Origin, OriginError> {
    let trimmed = input.trim();
    if trimmed.is_empty() {
        return Err(OriginError::EmptyArgument);
    }

    let (scheme, rest) = trimmed
        .split_once("://")
        .ok_or_else(|| OriginError::UnsupportedScheme(trimmed.to_string()))?;
    let scheme = scheme.to_ascii_lowercase();
    let id = rest.trim_end_matches('/').to_string();

    match scheme.as_str() {
        "chrome-extension" => {
            if !is_chrome_extension_id(&id) {
                return Err(OriginError::InvalidExtensionId(id));
            }
            Ok(Origin {
                scheme: scheme.clone(),
                extension_id: id.clone(),
                normalized: format!("{scheme}://{id}/"),
            })
        }
        "moz-extension" | "mozilla-addon" => {
            if !is_generic_extension_id(&id) {
                return Err(OriginError::InvalidExtensionId(id));
            }
            Ok(Origin {
                scheme: scheme.clone(),
                extension_id: id.clone(),
                normalized: format!("{scheme}://{id}/"),
            })
        }
        other => Err(OriginError::UnsupportedScheme(other.to_string())),
    }
}

/// 归一化白名单条目（去尾部斜杠、小写 scheme 段），与 [`Origin::normalized`] 对齐。
pub fn normalize_whitelist_entry(entry: &str) -> String {
    let trimmed = entry.trim().trim_end_matches('/');
    match trimmed.split_once("://") {
        Some((scheme, rest)) => format!("{}://{rest}/", scheme.to_ascii_lowercase()),
        None => format!("{trimmed}/"),
    }
}

/// 校验 origin 是否命中白名单；白名单为空时仅放行解析出的 argv origin（即自身）。
pub fn is_allowed(origin: &Origin, whitelist: &[String]) -> bool {
    ensure_allowed(origin, whitelist).is_ok()
}

/// 白名单校验的 `Result` 形式：未命中时返回 [`OriginError::RejectedByWhitelist`]。
pub fn ensure_allowed(origin: &Origin, whitelist: &[String]) -> Result<(), OriginError> {
    let allowed = whitelist.is_empty()
        || whitelist
            .iter()
            .map(|e| normalize_whitelist_entry(e))
            .any(|entry| entry == origin.normalized);
    if allowed {
        Ok(())
    } else {
        Err(OriginError::RejectedByWhitelist(origin.normalized.clone()))
    }
}

/// CLI 解析结果：位置参数为 origin，其余为 `--key=value` 选项。
#[derive(Debug, Default, Clone)]
pub struct CliConfig {
    pub origin_arg: Option<String>,
    pub endpoint: Option<String>,
    pub token_file: Option<PathBuf>,
    pub allowed_origins: Vec<String>,
    /// 无法识别 / 忽略的参数（如 Windows `--parent-window=<hex>`）。
    pub ignored: Vec<String>,
}

/// 解析宿主进程 argv（argv[0] 为程序名，已剔除）。
///
/// 支持的选项：
/// - `--endpoint=unix:///path.sock` / `--endpoint=tcp://127.0.0.1:port` /
///   `--endpoint=pipe://\\.\pipe\pinevault_bridge`
/// - `--token-file=<path>`
/// - `--allowed-origins=<origin,origin>`
/// - `--parent-window=<hex>`：Windows 附加参数，忽略。
pub fn parse_cli(argv: &[String]) -> CliConfig {
    let mut config = CliConfig::default();
    for arg in argv.iter().skip(1) {
        if let Some(value) = arg.strip_prefix("--endpoint=") {
            if !value.is_empty() {
                config.endpoint = Some(value.to_string());
            }
            continue;
        }
        if let Some(value) = arg.strip_prefix("--token-file=") {
            if !value.is_empty() {
                config.token_file = Some(PathBuf::from(value));
            }
            continue;
        }
        if let Some(value) = arg.strip_prefix("--allowed-origins=") {
            config.allowed_origins = value
                .split(',')
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .collect();
            continue;
        }
        if arg.starts_with("--parent-window=") {
            config.ignored.push(arg.clone());
            continue;
        }
        if arg.starts_with("--") {
            config.ignored.push(arg.clone());
            continue;
        }
        if config.origin_arg.is_none() {
            config.origin_arg = Some(arg.clone());
        } else {
            config.ignored.push(arg.clone());
        }
    }
    config
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn valid_chrome_extension_origin() {
        let o = parse_origin("chrome-extension://abcdefghijklmnopabcdefghijklmnop/").unwrap();
        assert_eq!(o.scheme, "chrome-extension");
        assert_eq!(o.extension_id, "abcdefghijklmnopabcdefghijklmnop");
        assert_eq!(o.normalized, "chrome-extension://abcdefghijklmnopabcdefghijklmnop/");
    }

    #[test]
    fn valid_origin_without_trailing_slash() {
        let o = parse_origin("chrome-extension://abcdefghijklmnopabcdefghijklmnop").unwrap();
        assert_eq!(o.normalized, "chrome-extension://abcdefghijklmnopabcdefghijklmnop/");
    }

    #[test]
    fn uppercase_extension_id_rejected() {
        let err = parse_origin("chrome-extension://ABCDEFGHIJKLMNOPABCDEFGHIJKLMNOP/").unwrap_err();
        assert!(matches!(err, OriginError::InvalidExtensionId(_)));
    }

    #[test]
    fn short_extension_id_rejected() {
        let err = parse_origin("chrome-extension://abcdefgh/").unwrap_err();
        assert!(matches!(err, OriginError::InvalidExtensionId(_)));
    }

    #[test]
    fn chrome_id_out_of_alphabet_rejected() {
        // 第 17 个字母 q 不在 a-p 字母表内。
        let err = parse_origin("chrome-extension://qbcdefghijklmnopabcdefghijklmnop/").unwrap_err();
        assert!(matches!(err, OriginError::InvalidExtensionId(_)));
    }

    #[test]
    fn ordinary_website_rejected() {
        let err = parse_origin("https://example.com").unwrap_err();
        assert!(matches!(err, OriginError::UnsupportedScheme(_)));
        let err2 = parse_origin("http://localhost:8080").unwrap_err();
        assert!(matches!(err2, OriginError::UnsupportedScheme(_)));
    }

    #[test]
    fn empty_argument_rejected() {
        assert_eq!(parse_origin("").unwrap_err(), OriginError::EmptyArgument);
        assert_eq!(parse_origin("   ").unwrap_err(), OriginError::EmptyArgument);
    }

    #[test]
    fn mozilla_addon_origin_accepted() {
        let o = parse_origin("moz-extension://{12345678-1234-1234-1234-1234567890ab}/").unwrap();
        assert_eq!(o.scheme, "moz-extension");
        let o2 = parse_origin("mozilla-addon://test@example-addon").unwrap();
        assert_eq!(o2.extension_id, "test@example-addon");
    }

    #[test]
    fn whitelist_exact_match_normalized() {
        let o = parse_origin("chrome-extension://abcdefghijklmnopabcdefghijklmnop/").unwrap();
        let whitelist = vec!["chrome-extension://abcdefghijklmnopabcdefghijklmnop".to_string()];
        assert!(is_allowed(&o, &whitelist));
        let other = parse_origin("chrome-extension://bcdefghijklmnopabcdefghijklmnopa/").unwrap();
        assert!(!is_allowed(&other, &whitelist));
    }

    #[test]
    fn empty_whitelist_allows_only_argv_origin() {
        let o = parse_origin("chrome-extension://abcdefghijklmnopabcdefghijklmnop/").unwrap();
        assert!(is_allowed(&o, &[]));
    }

    #[test]
    fn cli_parses_origin_and_options() {
        let argv = vec![
            "pinevault-native-host".to_string(),
            "chrome-extension://abcdefghijklmnopabcdefghijklmnop/".to_string(),
            "--parent-window=1234567890ABCDEF".to_string(),
            "--endpoint=unix:///tmp/pinevault.sock".to_string(),
            "--token-file=/tmp/token".to_string(),
            "--allowed-origins=chrome-extension://abcdefghijklmnopabcdefghijklmnop/".to_string(),
        ];
        let cfg = parse_cli(&argv);
        assert_eq!(
            cfg.origin_arg.as_deref(),
            Some("chrome-extension://abcdefghijklmnopabcdefghijklmnop/")
        );
        assert_eq!(cfg.endpoint.as_deref(), Some("unix:///tmp/pinevault.sock"));
        assert_eq!(
            cfg.token_file.as_deref(),
            Some(PathBuf::from("/tmp/token")).as_deref()
        );
        assert_eq!(cfg.allowed_origins.len(), 1);
        assert!(cfg
            .ignored
            .iter()
            .any(|s| s == "--parent-window=1234567890ABCDEF"));
    }
}
