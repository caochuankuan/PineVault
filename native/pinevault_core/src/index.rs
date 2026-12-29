//! Minimal autofill index extracted from the decrypted vault JSON.
//!
//! # Public API (called from `handle.rs`)
//!
//! ```ignore
//! // Build a minimal in-memory index from a decrypted vault JSON object.
//! // Accepts either the full vault shape (`{"items": [...]}`) or a bare item
//! // array; unknown / malformed entries are skipped instead of panicking.
//! pub fn build_minimal_index(vault: &serde_json::Value) -> Vec<MinimalIndexEntry>;
//!
//! // Keyword search over a prebuilt index (`Value::Array`) or a vault JSON
//! // object (`{"items": [...]}`). Matches `title` / `username` case
//! // insensitively and returns entries ranked by match strength.
//! pub fn search_entries(index_or_vault: &serde_json::Value, query: &str)
//!     -> Vec<MinimalIndexEntry>;
//!
//! // Autofill target resolution: match against web domains (exact host,
//! // subdomain, registered-domain / eTLD+1 suffix) and Android package
//! // names. The target string may carry a scheme, host, plain host or a
//! // package name such as `com.example.app`.
//! pub fn match_target(vault: &serde_json::Value, domain_or_package: &str)
//!     -> Vec<MatchCandidate>;
//!
//! // CONTRACT §5 compatibility glue used by the handle layer:
//! pub type Result<T> = core::result::Result<T, IndexError>;
//! pub fn summarize(vault: &serde_json::Value, query: Option<&str>) -> Result<Vec<serde_json::Value>>;
//! pub fn find_item(vault: &serde_json::Value, id: &str) -> Result<Option<serde_json::Value>>;
//! ```
//!
//! # Privacy guarantee
//!
//! The index deliberately carries only non-secret identifiers. It **never**
//! copies the password, TOTP secret, passkey credential private key, notes or
//! any other secret material into `MinimalIndexEntry` / `MatchCandidate`.
//! Presence of TOTP / passkey material is exposed only as a boolean flag.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;

// ---------------------------------------------------------------------------
// Public serde-serializable structures
// ---------------------------------------------------------------------------

/// One minimal, non-secret vault entry suitable for autofill matching and
/// keyword listing.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MinimalIndexEntry {
    /// Stable entry id (`VaultItem.id`).
    pub id: String,
    /// Entry title (e.g. "GitHub").
    pub title: String,
    /// Login / username / email.
    pub username: String,
    /// Normalized web hosts extracted from `urls` / `domains`, `www.` stripped.
    pub domains: Vec<String>,
    /// Original normalized URL strings (trimmed, lowercased), host included.
    pub urls: Vec<String>,
    /// Android package names bound to this entry, lowercased.
    pub package_names: Vec<String>,
    /// Whether the entry carries a TOTP configuration (secret itself omitted).
    pub has_totp: bool,
    /// Whether the entry carries a passkey / WebAuthn credential (private key
    /// itself omitted).
    pub has_passkey: bool,
}

/// A matched entry returned by [`match_target`], together with the rule that
/// produced the match.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MatchCandidate {
    /// Matched entry id.
    pub id: String,
    /// Entry title.
    pub title: String,
    /// Entry username.
    pub username: String,
    /// How the entry matched: `"domain"`, `"package"` or `"domain,package"`.
    pub match_type: String,
    /// The concrete entry host that matched (domain matches only).
    pub matched_domain: Option<String>,
    /// The concrete package name that matched (package matches only).
    pub matched_package: Option<String>,
    /// Normalized hosts associated with the entry.
    pub domains: Vec<String>,
    /// Normalized URL strings associated with the entry.
    pub urls: Vec<String>,
    /// Package names associated with the entry.
    pub package_names: Vec<String>,
    /// Whether the entry carries a TOTP configuration.
    pub has_totp: bool,
    /// Whether the entry carries a passkey / WebAuthn credential.
    pub has_passkey: bool,
}

// ---------------------------------------------------------------------------
// Public functions
// ---------------------------------------------------------------------------

/// Build a minimal index from a decrypted vault JSON.
///
/// Accepts:
/// - a vault object with an `items` array (`{"items": [...], ...}`);
/// - a bare array of item objects;
/// - anything else (including `Value::Null`), in which case an empty index is
///   returned.
pub fn build_minimal_index(vault: &Value) -> Vec<MinimalIndexEntry> {
    let items: Vec<&Value> = match vault {
        Value::Array(items) => items.iter().collect(),
        Value::Object(map) => map
            .get("items")
            .and_then(Value::as_array)
            .map(|arr| arr.iter().collect())
            .unwrap_or_default(),
        _ => Vec::new(),
    };

    items.iter().filter_map(|item| parse_entry(item)).collect()
}

/// Keyword search over a prebuilt index array or a vault JSON object.
///
/// Matching is case-insensitive substring / prefix / exact against `title`
/// and `username`. Results are ordered by match strength (exact > prefix >
/// substring; title above username), then by title.
pub fn search_entries(index_or_vault: &Value, query: &str) -> Vec<MinimalIndexEntry> {
    let index = match index_or_vault {
        // Allow a serialized index array to be fed straight back in.
        Value::Array(arr) => arr
            .iter()
            .filter_map(|v| serde_json::from_value::<MinimalIndexEntry>(v.clone()).ok())
            .collect(),
        other => build_minimal_index(other),
    };

    let q = query.trim().to_lowercase();
    if q.is_empty() {
        let mut all = index;
        all.sort_by(|a, b| {
            a.title
                .to_lowercase()
                .cmp(&b.title.to_lowercase())
                .then(a.username.to_lowercase().cmp(&b.username.to_lowercase()))
        });
        return all;
    }

    let mut scored: Vec<(u32, MinimalIndexEntry)> = index
        .into_iter()
        .filter_map(|entry| {
            let score = score_entry(&entry, &q);
            (score > 0).then_some((score, entry))
        })
        .collect();

    scored.sort_by(|a, b| {
        b.0.cmp(&a.0).then_with(|| {
            a.1
                .title
                .to_lowercase()
                .cmp(&b.1.title.to_lowercase())
                .then(a.1.username.to_lowercase().cmp(&b.1.username.to_lowercase()))
        })
    });

    scored.into_iter().map(|(_, e)| e).collect()
}

/// Resolve an autofill target (web domain or Android package) against the
/// vault.
///
/// Domain rules (mirroring `lib/domain/services/autofill_matcher.dart`):
/// - exact host equality;
/// - entry host is a subdomain of the target host (`mail.google.com` vs
///   `google.com`);
/// - both hosts share the same registered domain (eTLD+1), using the small
///   built-in public suffix table below;
/// - `www.` prefixes are stripped before comparison.
///
/// Package rules: the normalized query or its parsed host equals a stored
/// package name, case-insensitively.
pub fn match_target(vault: &Value, domain_or_package: &str) -> Vec<MatchCandidate> {
    let index = build_minimal_index(vault);

    let raw_query = domain_or_package.trim().to_lowercase();
    if raw_query.is_empty() {
        return Vec::new();
    }
    let query_host = parse_host(&raw_query);
    let query_package = normalize_package(&raw_query);

    let mut candidates: Vec<MatchCandidate> = index
        .into_iter()
        .filter_map(|entry| {
            let domain_hit = entry
                .domains
                .iter()
                .find(|h| host_matches(h, &query_host))
                .cloned();
            let package_hit = entry
                .package_names
                .iter()
                .find(|p| {
                    let p = normalize_package(p);
                    !p.is_empty() && (p == query_package || p == query_host)
                })
                .cloned();

            if domain_hit.is_none() && package_hit.is_none() {
                return None;
            }

            let match_type = match (domain_hit.is_some(), package_hit.is_some()) {
                (true, true) => "domain,package".to_string(),
                (true, false) => "domain".to_string(),
                (false, true) => "package".to_string(),
                // Both are `None` because of the `filter_map` guard above.
                (false, false) => return None,
            };

            Some(MatchCandidate {
                id: entry.id,
                title: entry.title,
                username: entry.username,
                match_type,
                matched_domain: domain_hit,
                matched_package: package_hit,
                domains: entry.domains,
                urls: entry.urls,
                package_names: entry.package_names,
                has_totp: entry.has_totp,
                has_passkey: entry.has_passkey,
            })
        })
        .collect();

    // Stronger matches first: exact domain > subdomain / eTLD+1 > package.
    candidates.sort_by(|a, b| match (rank(a), rank(b)) {
        (x, y) if x == y => a.title.to_lowercase().cmp(&b.title.to_lowercase()),
        (x, y) => y.cmp(&x),
    });

    candidates
}

// ---------------------------------------------------------------------------
// CONTRACT §5 compatibility glue (used by the handle layer)
// ---------------------------------------------------------------------------

/// Index-level errors; mapped to `CoreError::Index` at the handle layer.
#[derive(Debug, thiserror::Error)]
pub enum IndexError {
    #[error("query: {0}")]
    Query(String),
}

/// Crate-local result alias for the index module.
pub type Result<T> = core::result::Result<T, IndexError>;

/// List entry summaries for the open vault.
///
/// `query` is `None` / empty -> all entries; otherwise entries matching the
/// keyword filter. Summaries carry only non-secret fields:
/// `{"id","title","username","groupId","type","favorite","urls"}`.
pub fn summarize(vault: &Value, query: Option<&str>) -> Result<Vec<Value>> {
    let index = match query.map(str::trim).filter(|s| !s.is_empty()) {
        Some(q) => search_entries(vault, q),
        None => build_minimal_index(vault),
    };

    let raw_by_id: HashMap<&str, &Value> = raw_items(vault)
        .iter()
        .filter_map(|v| v.get("id").and_then(Value::as_str).map(|id| (id, *v)))
        .collect();

    let summaries = index
        .iter()
        .map(|e| {
            let raw = raw_by_id.get(e.id.as_str());
            serde_json::json!({
                "id": e.id,
                "title": e.title,
                "username": e.username,
                "groupId": raw.and_then(|r| r.get("groupId")).and_then(Value::as_str).unwrap_or("default"),
                "type": raw.and_then(|r| r.get("type")).and_then(Value::as_str).unwrap_or("login"),
                "favorite": raw.and_then(|r| r.get("favorite")).and_then(Value::as_bool).unwrap_or(false),
                "urls": e.urls,
            })
        })
        .collect();

    Ok(summaries)
}

/// Find the complete raw entry by id; `Ok(None)` when absent.
pub fn find_item(vault: &Value, id: &str) -> Result<Option<Value>> {
    Ok(raw_items(vault)
        .into_iter()
        .find(|v| v.get("id").and_then(Value::as_str) == Some(id))
        .cloned())
}

/// Raw item references from the vault JSON (object `items` array or bare array).
fn raw_items(vault: &Value) -> Vec<&Value> {
    match vault {
        Value::Array(items) => items.iter().collect(),
        Value::Object(map) => map
            .get("items")
            .and_then(Value::as_array)
            .map(|arr| arr.iter().collect())
            .unwrap_or_default(),
        _ => Vec::new(),
    }
}

// ---------------------------------------------------------------------------
// Parsing helpers
// ---------------------------------------------------------------------------

/// Field keys accepted defensively (camelCase / snake_case, legacy names).
const ID_KEYS: &[&str] = &["id"];
const TITLE_KEYS: &[&str] = &["title", "name", "label"];
const USERNAME_KEYS: &[&str] = &["username", "login", "user", "account"];
const URL_KEYS: &[&str] = &["urls", "url", "website"];
const DOMAIN_KEYS: &[&str] = &["domains", "webDomains"];
const PACKAGE_KEYS: &[&str] = &["packageNames", "package_names", "androidPackages"];
const TOTP_KEYS: &[&str] = &["totp", "otp", "totpConfig"];
const PASSKEY_KEYS: &[&str] = &["passkeys", "passkey", "webauthnCredentials", "credential"];

fn first_str<'a>(item: &'a Value, keys: &[&str]) -> Option<&'a str> {
    keys.iter()
        .find_map(|k| item.get(*k).and_then(Value::as_str))
}

fn str_list(item: &Value, keys: &[&str]) -> Vec<String> {
    let mut out = Vec::new();
    for key in keys {
        let Some(value) = item.get(*key) else { continue };
        match value {
            Value::Array(arr) => {
                for v in arr {
                    if let Some(s) = v.as_str() {
                        let s = s.trim().to_lowercase();
                        if !s.is_empty() {
                            out.push(s);
                        }
                    }
                }
            }
            Value::String(s) => {
                let s = s.trim().to_lowercase();
                if !s.is_empty() {
                    out.push(s);
                }
            }
            _ => {}
        }
    }
    out
}

/// Parse one item JSON object into a minimal index entry.
///
/// Secrets are never copied: only presence flags (`has_totp`, `has_passkey`)
/// are derived from the corresponding objects.
fn parse_entry(item: &Value) -> Option<MinimalIndexEntry> {
    let id = first_str(item, ID_KEYS)?.trim().to_string();
    if id.is_empty() {
        return None;
    }

    let title = first_str(item, TITLE_KEYS).unwrap_or_default().trim().to_string();
    let username = first_str(item, USERNAME_KEYS)
        .unwrap_or_default()
        .trim()
        .to_string();

    let raw_urls = str_list(item, URL_KEYS);
    let mut urls: Vec<String> = Vec::new();
    let mut domains: Vec<String> = Vec::new();
    for raw in &raw_urls {
        let host = parse_host(raw);
        if !host.is_empty() && !domains.contains(&host) {
            domains.push(host);
        }
        urls.push(raw.clone());
    }
    // Explicit `domains` list complements the hosts derived from URLs.
    for d in str_list(item, DOMAIN_KEYS) {
        let host = parse_host(&d);
        if !host.is_empty() && !domains.contains(&host) {
            domains.push(host);
        }
    }
    // Passkey relying-party ids are registrable hosts too (private key omitted).
    if let Some(Value::Array(passkeys)) = item.get("passkeys") {
        for pk in passkeys {
            let rp_id = pk
                .get("rpId")
                .and_then(Value::as_str)
                .or_else(|| pk.get("rp_id").and_then(Value::as_str));
            if let Some(rp_id) = rp_id {
                let host = parse_host(rp_id);
                if !host.is_empty() && !domains.contains(&host) {
                    domains.push(host);
                }
            }
        }
    }
    if let Some(Value::Object(passkey_obj)) = item.get("passkey") {
        let rp_id = passkey_obj
            .get("rpId")
            .and_then(Value::as_str)
            .or_else(|| passkey_obj.get("rp_id").and_then(Value::as_str));
        if let Some(rp_id) = rp_id {
            let host = parse_host(rp_id);
            if !host.is_empty() && !domains.contains(&host) {
                domains.push(host);
            }
        }
    }

    let package_names: Vec<String> = str_list(item, PACKAGE_KEYS)
        .iter()
        .map(|p| normalize_package(p))
        .filter(|p| !p.is_empty())
        .collect();

    let has_totp = TOTP_KEYS.iter().any(|k| match item.get(*k) {
        Some(Value::Object(_)) => true,
        Some(Value::String(s)) => !s.is_empty(),
        _ => false,
    });

    let has_passkey = PASSKEY_KEYS.iter().any(|k| match item.get(*k) {
        Some(Value::Array(arr)) => !arr.is_empty(),
        Some(Value::Object(_)) => true,
        Some(Value::String(s)) => !s.is_empty(),
        _ => false,
    });

    Some(MinimalIndexEntry {
        id,
        title,
        username,
        domains,
        urls,
        package_names,
        has_totp,
        has_passkey,
    })
}

// ---------------------------------------------------------------------------
// Host / domain helpers
// ---------------------------------------------------------------------------

/// Small built-in public suffix table (multi-part suffixes first).
///
/// This is intentionally limited to the most common suffixes; it is not a
/// full Public Suffix List. Unknown suffixes fall back to treating the last
/// two labels as the registered domain.
const MULTI_PART_SUFFIX: &[&str] = &[
    "co.uk", "com.cn", "net.cn", "org.cn", "gov.cn", "co.jp", "com.hk",
    "com.tw", "com.au", "co.nz", "com.sg", "com.my", "com.br", "co.kr",
    "com.ca", "org.au", "net.au",
];
const SINGLE_PART_SUFFIX: &[&str] = &[
    "com", "net", "org", "io", "dev", "app", "ai", "co", "me", "info",
    "xyz", "biz", "cn", "hk", "tw", "jp", "uk", "au", "de", "fr", "ru",
    "br", "in", "sg", "my", "ca", "us", "ch", "nl", "se", "no", "fi",
];

/// Strip scheme, credentials, port and leading `www.` from a raw URL/host.
/// Returns an empty string when nothing recognizable is left.
fn parse_host(raw: &str) -> String {
    let s = raw.trim().to_lowercase();
    if s.is_empty() {
        return String::new();
    }
    // Strip scheme.
    let after_scheme = match s.split_once("://") {
        Some((_, rest)) => rest.to_string(),
        None => s,
    };
    // Drop leading slashes.
    let authority = after_scheme.trim_start_matches('/');
    // Drop userinfo (last `@` segment).
    let authority = match authority.rsplit_once('@') {
        Some((_, rest)) => rest,
        None => authority,
    };
    // Cut path / query.
    let authority = authority.split('/').next().unwrap_or_default();
    // Strip port, but keep a bare IPv6 bracket group intact.
    let authority = if let Some(rest) = authority.strip_prefix('[') {
        if let Some(end) = rest.find(']') {
            rest[..end].to_string()
        } else {
            authority.to_string()
        }
    } else {
        authority.rsplit(':').next().unwrap_or(authority).to_string()
    };
    // Strip www. / www2. prefixes.
    let host = authority
        .strip_prefix("www.")
        .or_else(|| authority.strip_prefix("www2."))
        .unwrap_or(&authority)
        .to_string();

    if host.is_empty() || host.chars().all(|c| c == '.') {
        String::new()
    } else {
        host
    }
}

/// Registered domain (eTLD+1) for a host, using the built-in suffix table.
fn registered_domain(host: &str) -> String {
    let labels: Vec<&str> = host.split('.').filter(|l| !l.is_empty()).collect();
    if labels.len() <= 2 {
        return host.to_string();
    }
    let tail2 = format!("{}.{}", labels[labels.len() - 2], labels[labels.len() - 1]);
    if MULTI_PART_SUFFIX.contains(&tail2.as_str()) {
        return labels[labels.len() - 3..].join(".");
    }
    let last = labels[labels.len() - 1];
    if SINGLE_PART_SUFFIX.contains(&last) {
        return labels[labels.len() - 2..].join(".");
    }
    // Unknown suffix: conservative fallback to the last two labels.
    labels[labels.len() - 2..].join(".")
}

/// Whether a known public suffix is involved (so eTLD+1 comparison is safe).
fn has_known_suffix(host: &str) -> bool {
    let labels: Vec<&str> = host.split('.').filter(|l| !l.is_empty()).collect();
    if labels.len() < 2 {
        return false;
    }
    let tail2 = format!("{}.{}", labels[labels.len() - 2], labels[labels.len() - 1]);
    MULTI_PART_SUFFIX.contains(&tail2.as_str())
        || SINGLE_PART_SUFFIX.contains(&labels[labels.len() - 1])
}

/// Domain match between an entry host and the target host.
fn host_matches(entry_host: &str, query_host: &str) -> bool {
    if entry_host.is_empty() || query_host.is_empty() {
        return false;
    }
    if entry_host == query_host {
        return true;
    }
    // Subdomain of the exact target.
    if entry_host.ends_with(&format!(".{query_host}")) {
        return true;
    }
    // Same registered domain (eTLD+1), only for known suffixes to avoid
    // over-broad matching across unrelated second-level names.
    if has_known_suffix(query_host) && has_known_suffix(entry_host) {
        return registered_domain(entry_host) == registered_domain(query_host);
    }
    false
}

fn normalize_package(value: &str) -> String {
    value.trim().to_lowercase()
}

// ---------------------------------------------------------------------------
// Keyword ranking
// ---------------------------------------------------------------------------

/// Score one entry against the lowercased query; 0 means no match.
fn score_entry(entry: &MinimalIndexEntry, q: &str) -> u32 {
    let title = entry.title.to_lowercase();
    let username = entry.username.to_lowercase();

    let title_score = if title == q {
        100
    } else if title.starts_with(q) {
        80
    } else if title.contains(q) {
        60
    } else {
        0
    };
    let username_score = if username == q {
        90
    } else if username.starts_with(q) {
        70
    } else if username.contains(q) {
        50
    } else {
        0
    };
    title_score.max(username_score)
}

/// Rank used to order autofill candidates.
fn rank(c: &MatchCandidate) -> u8 {
    if c.matched_domain.is_some() && c.matched_package.is_some() {
        return 4;
    }
    if c.matched_domain.is_some() {
        return 3;
    }
    2
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn sample_vault() -> Value {
        json!({
            "id": "vault-1",
            "schemaVersion": 4,
            "items": [
                {
                    "id": "a1",
                    "title": "GitHub",
                    "username": "dev@example.com",
                    "password": "sup3r-secret-password",
                    "urls": ["https://github.com/login", "https://www.github.com/settings"],
                    "totp": { "secret": "JBSWY3DPEHPK3PXP", "digits": 6, "period": 30 },
                    "passkeys": [{ "credentialId": "abc", "privateKey": "leak-me-not" }],
                    "tags": ["dev"]
                },
                {
                    "id": "a2",
                    "title": "GitLab",
                    "username": "gitlab-user",
                    "urls": ["https://gitlab.com"],
                    "packageNames": ["com.example.gitlab"]
                },
                {
                    "id": "a3",
                    "title": "Mail",
                    "username": "mail@google.com",
                    "urls": ["https://mail.google.com"],
                    "packageNames": ["com.tencent.mm"]
                }
            ],
            "tombstones": []
        })
    }

    #[test]
    fn build_index_extracts_fields_and_never_leaks_secrets() {
        let index = build_minimal_index(&sample_vault());
        assert_eq!(index.len(), 3);

        let gh = &index[0];
        assert_eq!(gh.id, "a1");
        assert_eq!(gh.title, "GitHub");
        assert_eq!(gh.username, "dev@example.com");
        assert_eq!(gh.domains, vec!["github.com"]);
        assert!(gh.has_totp);
        assert!(gh.has_passkey);

        // Serialized entries must carry no secret material whatsoever.
        let serialized = serde_json::to_string(&index).unwrap();
        for forbidden in [
            "sup3r-secret-password",
            "JBSWY3DPEHPK3PXP",
            "leak-me-not",
            "password",
            "secret",
            "privateKey",
        ] {
            assert!(!serialized.contains(forbidden), "leaked: {forbidden}");
        }
    }

    #[test]
    fn www_is_stripped_and_hosts_derived_from_urls() {
        let vault = json!({
            "items": [
                { "id": "b1", "title": "Blog", "urls": ["https://www.blog.example.co.uk/posts"] }
            ]
        });
        let index = build_minimal_index(&vault);
        assert_eq!(index[0].domains, vec!["blog.example.co.uk"]);
    }

    #[test]
    fn exact_and_subdomain_domain_matching() {
        let vault = sample_vault();

        let exact = match_target(&vault, "github.com");
        assert!(exact.iter().any(|c| c.id == "a1" && c.match_type == "domain"));

        let sub = match_target(&vault, "mail.google.com");
        assert!(sub.iter().any(|c| c.id == "a3" && c.matched_domain.as_deref() == Some("mail.google.com")));

        // Scheme on the query must be tolerated.
        let with_scheme = match_target(&vault, "https://github.com/login");
        assert!(with_scheme.iter().any(|c| c.id == "a1"));
    }

    #[test]
    fn etld1_registered_domain_matching() {
        let vault = json!({
            "items": [
                { "id": "c1", "title": "Shop", "urls": ["https://shop.example.com"] },
                { "id": "c2", "title": "Docs", "urls": ["https://docs.example.com"] }
            ]
        });
        // Query is a subdomain; entry on the registered domain still matches.
        let hits = match_target(&vault, "shop.example.com");
        assert!(hits.iter().any(|c| c.id == "c1"));
        // Sibling subdomain shares eTLD+1.
        assert!(hits.iter().any(|c| c.id == "c2"));
    }

    #[test]
    fn package_name_matching_case_insensitive() {
        let vault = sample_vault();
        let hits = match_target(&vault, "com.example.gitlab");
        assert!(hits.iter().any(|c| c.id == "a2" && c.match_type == "package"));

        let upper = match_target(&vault, "COM.EXAMPLE.GITLAB");
        assert!(upper.iter().any(|c| c.id == "a2"));
    }

    #[test]
    fn keyword_search_matches_title_and_username_and_ranks() {
        let vault = sample_vault();

        // Prefix / substring on title.
        let hits = search_entries(&vault, "git");
        assert_eq!(hits.len(), 2);
        assert_eq!(hits[0].id, "a1"); // "GitHub" title prefix
        assert_eq!(hits[1].id, "a2"); // "GitLab" title prefix

        // Exact title outranks username substring.
        let vault_two = json!({
            "items": [
                { "id": "u1", "title": "Notes", "username": "github-fan" },
                { "id": "u2", "title": "GitHub", "username": "someone" }
            ]
        });
        let hits = search_entries(&vault_two, "github");
        assert_eq!(hits[0].id, "u2"); // exact title
        assert_eq!(hits[1].id, "u1"); // username substring

        // Case insensitive username match.
        let hits = search_entries(&vault_two, "GITHUB-FAN");
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].id, "u1");
    }

    #[test]
    fn search_accepts_prebuilt_index_array() {
        let index = build_minimal_index(&sample_vault());
        let value = serde_json::to_value(&index).unwrap();
        let hits = search_entries(&value, "gitlab");
        assert_eq!(hits.len(), 1);
        assert_eq!(hits[0].id, "a2");
    }

    #[test]
    fn summarize_lists_non_secret_fields_and_filters_by_query() {
        let vault = sample_vault();
        let all = summarize(&vault, None).unwrap();
        assert_eq!(all.len(), 3);
        let first = &all[0];
        assert!(first.get("id").is_some());
        assert!(first.get("title").is_some());
        assert!(first.get("username").is_some());
        assert!(first.get("urls").is_some());

        let serialized = serde_json::to_string(&all).unwrap();
        assert!(!serialized.contains("sup3r-secret-password"));
        assert!(!serialized.contains("JBSWY3DPEHPK3PXP"));

        let filtered = summarize(&vault, Some("gitlab")).unwrap();
        assert_eq!(filtered.len(), 1);
        assert_eq!(filtered[0]["id"], json!("a2"));
    }

    #[test]
    fn find_item_returns_full_raw_entry_or_none() {
        let vault = sample_vault();
        let item = find_item(&vault, "a1").unwrap().unwrap();
        assert_eq!(item["id"], json!("a1"));
        // The raw entry keeps its own fields; the caller decides what to expose.
        assert!(item.get("password").is_some());
        assert!(find_item(&vault, "missing").unwrap().is_none());
    }

    #[test]
    fn empty_or_malformed_input_does_not_panic() {
        for bad in [
            Value::Null,
            json!({}),
            json!({ "items": "not-an-array" }),
            json!([1, "two", { "title": "no-id" }]),
            json!("just-a-string"),
        ] {
            let _ = build_minimal_index(&bad);
            let _ = search_entries(&bad, "query");
            let _ = match_target(&bad, "example.com");
        }
        // Empty query returns everything sorted by title.
        let all = search_entries(&sample_vault(), "");
        assert_eq!(all.len(), 3);
    }

    #[test]
    fn passkey_rpid_and_future_package_keys_are_indexed() {
        let vault = json!({
            "items": [{
                "id": "d1",
                "title": "Passkey login",
                "username": "u@x.com",
                "urls": ["https://github.com"],
                "passkeys": [{ "rpId": "github.com", "privateKeyCoseOrPkcs8": "SECRET" }],
                "package_names": ["com.example.app"],
                "domains": ["example.org"]
            }]
        });
        let index = build_minimal_index(&vault);
        let e = &index[0];
        // Hosts from URL, explicit domains and passkey rpId all surface.
        assert!(e.domains.contains(&"github.com".to_string()));
        assert!(e.domains.contains(&"example.org".to_string()));
        assert_eq!(e.package_names, vec!["com.example.app"]);
        assert!(e.has_passkey);

        let hits = match_target(&vault, "example.org");
        assert!(hits.iter().any(|c| c.id == "d1"));
        let pkg = match_target(&vault, "com.example.app");
        assert!(pkg.iter().any(|c| c.id == "d1" && c.match_type == "package"));
    }

    #[test]
    fn match_candidate_exposes_non_secret_fields() {
        let vault = sample_vault();
        let hits = match_target(&vault, "github.com");
        let c = hits.iter().find(|c| c.id == "a1").unwrap();
        assert_eq!(c.title, "GitHub");
        assert_eq!(c.username, "dev@example.com");
        assert_eq!(c.matched_domain.as_deref(), Some("github.com"));
        assert!(c.has_totp && c.has_passkey);

        let serialized = serde_json::to_string(c).unwrap();
        assert!(!serialized.contains("JBSWY3DPEHPK3PXP"));
        assert!(!serialized.contains("sup3r-secret-password"));
    }
}
