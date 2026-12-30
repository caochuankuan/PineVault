//! macOS / Windows 本地独立只读密码库：不依赖松匣主 App 运行。
//!
//! 解锁：macOS 调用 Swift 桥（Secure Enclave）弹 Touch ID 解出 vaultKey；
//!       Windows 用 DPAPI 解本机 `vault_key.dpapi`（绑定当前 Windows 用户）得到 vaultKey。
//! 读库：复用 `pinevault_core` 解密 `vault.pvlt`，内存缓存条目并处理 10 分钟闲置自动锁定。

#[cfg(target_os = "macos")]
use std::ffi::CStr;
use std::io::{self, BufReader, BufWriter, Write};
#[cfg(target_os = "macos")]
use std::os::raw::c_char;
use std::path::PathBuf;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use hmac::{Hmac, Mac};
use serde_json::{json, Value};
use sha1::Sha1;
use sha2::{Sha256, Sha512};

use crate::protocol::{
    decode_frame, encode_frame, parse_extension_message, ExtensionMessage,
};

const IDLE_TIMEOUT: Duration = Duration::from_secs(10 * 60);

#[cfg(target_os = "macos")]
extern "C" {
    fn pv_se_unwrap_vault_key() -> *mut c_char;
    fn pv_se_free_string(ptr: *mut c_char);
}

struct LocalVault {
    vault: Option<pinevault_core::UnlockedVault>,
    key_b64: String,
    mtime: Option<SystemTime>,
    last_active: Instant,
    vault_path: PathBuf,
}

impl LocalVault {
    fn new() -> Self {
        #[cfg(target_os = "macos")]
        let vault_path = {
            let home = std::env::var("HOME").unwrap_or_default();
            PathBuf::from(home)
                .join("Library/Application Support/app.pinevault.client/PineVault/vault.pvlt")
        };
        #[cfg(windows)]
        let vault_path = {
            let appdata = std::env::var("APPDATA").unwrap_or_default();
            PathBuf::from(appdata).join("Songxia/PineVault/vault.pvlt")
        };
        Self {
            vault: None,
            key_b64: String::new(),
            mtime: None,
            last_active: Instant::now(),
            vault_path,
        }
    }

    fn expire_if_idle(&mut self) {
        if self.unlocked_is_some() && self.last_active.elapsed() > IDLE_TIMEOUT {
            self.vault = None;
            self.key_b64.clear();
            eprintln!("[pinevault-native-host] local vault locked due to idle timeout");
        }
    }

    fn unlocked_is_some(&self) -> bool {
        self.vault.is_some()
    }

    fn file_mtime(&self) -> Option<SystemTime> {
        std::fs::metadata(&self.vault_path)
            .and_then(|m| m.modified())
            .ok()
    }

    fn reload_if_changed(&mut self) {
        let mtime = self.file_mtime();
        if mtime == self.mtime {
            return;
        }
        if let Ok(bytes) = std::fs::read(&self.vault_path) {
            if let Ok(unlocked) = pinevault_core::unlock_with_key(&bytes, &self.key_b64) {
                self.vault = Some(unlocked);
                self.mtime = mtime;
            }
        }
    }

    #[cfg(target_os = "macos")]
    fn unlock(&mut self) -> Result<(), String> {
        let ptr = unsafe { pv_se_unwrap_vault_key() };
        if ptr.is_null() {
            return Err("设备解锁失败".to_string());
        }
        let json_str = unsafe { CStr::from_ptr(ptr) }
            .to_string_lossy()
            .into_owned();
        unsafe { pv_se_free_string(ptr) };

        let parsed: Value = serde_json::from_str(&json_str).map_err(|e| e.to_string())?;
        if parsed.get("ok").and_then(Value::as_bool) != Some(true) {
            return Err(parsed
                .get("error")
                .and_then(Value::as_str)
                .unwrap_or("已取消验证或验证失败")
                .to_string());
        }
        let key_b64 = parsed
            .get("key")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_string();
        let bytes = std::fs::read(&self.vault_path)
            .map_err(|e| format!("读取密码库文件失败：{e}"))?;
        let unlocked = pinevault_core::unlock_with_key(&bytes, &key_b64)
            .map_err(|e| format!("密码库解密失败：{e}"))?;

        self.vault = Some(unlocked);
        self.key_b64 = key_b64;
        self.mtime = self.file_mtime();
        self.last_active = Instant::now();
        Ok(())
    }

    #[cfg(windows)]
    fn unlock(&mut self) -> Result<(), String> {
        self.expire_if_idle();
        if self.vault.is_some() {
            self.last_active = Instant::now();
            return Ok(());
        }
        verify_windows_hello()?;
        let key_b64 = read_windows_dpapi_key()?;
        let bytes = std::fs::read(&self.vault_path)
            .map_err(|e| format!("读取密码库文件失败：{e}"))?;
        let unlocked = pinevault_core::unlock_with_key(&bytes, &key_b64)
            .map_err(|e| format!("密码库解密失败：{e}"))?;

        self.vault = Some(unlocked);
        self.key_b64 = key_b64;
        self.mtime = self.file_mtime();
        self.last_active = Instant::now();
        Ok(())
    }

    fn handle(&mut self, msg: &ExtensionMessage) -> Value {
        self.expire_if_idle();
        match msg.request_type.as_str() {
            "hello" | "health" => ok_body(&msg, json!({})),
            "ping" => ok_body(&msg, json!({"pong": true})),
            "unlockStatus" => {
                ok_body(&msg, json!({"unlocked": self.vault.is_some()}))
            }
            "unlock" => match self.unlock() {
                Ok(()) => ok_body(&msg, json!({"unlocked": true})),
                Err(e) => err_resp(&msg, "authentication_failed", &e),
            },
            "search" => {
                if self.vault.is_none() {
                    return locked_resp(&msg);
                }
                self.last_active = Instant::now();
                self.reload_if_changed();
                self.do_search(&msg)
            }
            "getCredential" => {
                if self.vault.is_none() {
                    return locked_resp(&msg);
                }
                self.last_active = Instant::now();
                self.reload_if_changed();
                self.do_get_credential(&msg)
            }
            "saveCredential" => err_resp(
                &msg,
                "readonly",
                "浏览器独立模式仅支持填充，请在松匣 App 内保存密码",
            ),
            other => err_resp(&msg, "unknownType", &format!("unsupported type: {other}")),
        }
    }

    fn vault_items(&self) -> Vec<&Value> {
        let vault_json = &self.vault.as_ref().unwrap().vault_json;
        if let Some(arr) = vault_json.as_array() {
            return arr.iter().collect();
        }
        vault_json
            .get("items")
            .and_then(Value::as_array)
            .map(|arr| arr.iter().collect())
            .unwrap_or_default()
    }

    fn do_search(&self, msg: &ExtensionMessage) -> Value {
        let query = msg
            .body
            .get("query")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim()
            .to_lowercase();
        let url = msg
            .body
            .get("url")
            .and_then(Value::as_str)
            .unwrap_or("")
            .trim();
        let all = msg
            .body
            .get("all")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        let limit = msg
            .body
            .get("limit")
            .and_then(Value::as_u64)
            .unwrap_or(if all { 1000 } else { 50 })
            .clamp(1, 2000) as usize;
        let host = url_host(url);
        // 网页内联场景始终只匹配当前站点 host，query 仅在同站条目中二次筛选（避免别的站同邮箱账号串进来）。
        let has_web_host = !all && !host.is_empty() && url.starts_with("http");

        let mut items: Vec<Value> = Vec::new();
        let mut site_items: Vec<Value> = Vec::new();
        for raw in self.vault_items() {
            let title = raw.get("title").and_then(Value::as_str).unwrap_or("");
            let username = raw.get("username").and_then(Value::as_str).unwrap_or("");
            let urls = item_urls(raw);
            if has_web_host {
                let matched = urls.iter().any(|u| match_host(host.as_str(), url_host(u).as_str()));
                if !matched {
                    continue;
                }
            }
            let tags: Vec<&str> = raw
                .get("tags")
                .and_then(Value::as_array)
                .map(|arr| arr.iter().filter_map(Value::as_str).collect())
                .unwrap_or_default();
            let entry = json!({
                "id": raw.get("id").and_then(Value::as_str).unwrap_or(""),
                "title": title,
                "username": username,
                "urls": urls,
                "tags": tags,
                "favorite": raw.get("favorite").and_then(Value::as_bool).unwrap_or(false),
            });
            site_items.push(entry.clone());
            if !has_web_host {
                if !query.is_empty()
                    && !title.to_lowercase().contains(&query)
                    && !username.to_lowercase().contains(&query)
                    && !urls.iter().any(|u| u.to_lowercase().contains(&query))
                {
                    continue;
                }
            }
            items.push(entry);
        }
        if has_web_host && !query.is_empty() {
            let filtered: Vec<Value> = site_items.iter().filter(|e| {
                let t = e.get("title").and_then(Value::as_str).unwrap_or("").to_lowercase();
                let u = e.get("username").and_then(Value::as_str).unwrap_or("").to_lowercase();
                t.contains(&query) || u.contains(&query)
            }).cloned().collect();
            items = if filtered.is_empty() { site_items } else { filtered };
        }

        let sort_host = if all { host } else { String::new() };
        items.sort_by(|a, b| {
            if !sort_host.is_empty() {
                let am = a.get("urls").and_then(Value::as_array).map(|arr| {
                    arr.iter().filter_map(Value::as_str).any(|u| match_host(sort_host.as_str(), url_host(u).as_str()))
                }).unwrap_or(false);
                let bm = b.get("urls").and_then(Value::as_array).map(|arr| {
                    arr.iter().filter_map(Value::as_str).any(|u| match_host(sort_host.as_str(), url_host(u).as_str()))
                }).unwrap_or(false);
                if am != bm {
                    return bm.cmp(&am);
                }
            }
            let af = a.get("favorite").and_then(Value::as_bool).unwrap_or(false);
            let bf = b.get("favorite").and_then(Value::as_bool).unwrap_or(false);
            bf.cmp(&af).then_with(|| {
                let at = a.get("title").and_then(Value::as_str).unwrap_or("");
                let bt = b.get("title").and_then(Value::as_str).unwrap_or("");
                at.to_lowercase().cmp(&bt.to_lowercase())
            })
        });
        items.truncate(limit);
        ok_body(msg, json!({"items": items}))
    }

    fn do_get_credential(&self, msg: &ExtensionMessage) -> Value {
        let id = msg
            .body
            .get("id")
            .or_else(|| msg.body.get("entryId"))
            .and_then(Value::as_str)
            .unwrap_or("");
        let vault_json = &self.vault.as_ref().unwrap().vault_json;
        let found = pinevault_core::index::find_item(vault_json, id)
            .ok()
            .flatten();
        let Some(item) = found else {
            return err_resp(&msg, "notFound", "credential not found");
        };
        let totp_val = item.get("totp");
        let totp_secret = totp_val.and_then(|t| {
            t.as_str()
                .map(str::to_string)
                .or_else(|| t.get("secret").and_then(Value::as_str).map(str::to_string))
        });
        let totp_code = totp_secret
            .as_deref()
            .map(|secret| compute_totp(secret, totp_val))
            .unwrap_or_default();

        ok_body(
            msg,
            json!({
                "item": {
                    "id": item.get("id").and_then(Value::as_str).unwrap_or(id),
                    "title": item.get("title").and_then(Value::as_str).unwrap_or(""),
                    "username": item.get("username").and_then(Value::as_str).unwrap_or(""),
                    "password": item.get("password").and_then(Value::as_str).unwrap_or(""),
                    "urls": item_urls(&item),
                    "notes": item.get("notes").and_then(Value::as_str).unwrap_or(""),
                    "tags": item.get("tags").cloned().unwrap_or_else(|| json!([])),
                    "totpSecret": totp_secret,
                    "totp": totp_code,
                }
            }),
        )
    }
}


#[cfg(windows)]
fn read_windows_dpapi_key() -> Result<String, String> {
    use windows_sys::Win32::Foundation::LocalFree;
    use windows_sys::Win32::Security::Cryptography::{
        CryptUnprotectData, CRYPT_INTEGER_BLOB, CRYPTPROTECT_UI_FORBIDDEN,
    };

    let appdata = std::env::var("APPDATA").map_err(|e| e.to_string())?;
    let path = PathBuf::from(appdata).join("PineVault/vault_key.dpapi");
    let blob = std::fs::read(&path).map_err(|_| {
        "本机尚未保存解锁密钥，请先在松匣主 App 中用主密码解锁一次后再试".to_string()
    })?;
    if blob.is_empty() {
        return Err("本机解锁密钥为空，请先在松匣主 App 中用主密码解锁一次".to_string());
    }

    unsafe {
        let input = CRYPT_INTEGER_BLOB {
            cbData: blob.len() as u32,
            pbData: blob.as_ptr() as *mut u8,
        };
        let mut output = CRYPT_INTEGER_BLOB { cbData: 0, pbData: std::ptr::null_mut() };
        let ok = CryptUnprotectData(
            &input,
            std::ptr::null_mut(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            CRYPTPROTECT_UI_FORBIDDEN,
            &mut output,
        );
        if ok == 0 || output.pbData.is_null() || output.cbData == 0 {
            return Err("本机解锁密钥解封失败，请在松匣主 App 中重新解锁一次".to_string());
        }
        let raw = std::slice::from_raw_parts(output.pbData, output.cbData as usize).to_vec();
        LocalFree(output.pbData as *mut _);
        String::from_utf8(raw)
            .map(|s| s.trim().to_string())
            .map_err(|e| format!("解锁密钥编码无效：{e}"))
    }
}

#[cfg(windows)]
fn verify_windows_hello() -> Result<(), String> {
    use windows::core::HSTRING;
    use windows::Security::Credentials::UI::{
        UserConsentVerificationResult, UserConsentVerifier,
    };

    let result = UserConsentVerifier::RequestVerificationAsync(&HSTRING::from(
        "解锁松匣密码库以读取并填充密码",
    ))
    .map_err(|e| format!("无法启动 Windows 身份验证：{}", e.message()))?
    .get()
    .map_err(|e| format!("Windows 身份验证异常：{}", e.message()))?;

    match result {
        UserConsentVerificationResult::Verified => Ok(()),
        UserConsentVerificationResult::Canceled => Err("已取消身份验证".to_string()),
        UserConsentVerificationResult::NotConfiguredForUser => Err(
            "本机尚未配置 PIN/Windows Hello，请先在 Windows 设置的「登录选项」中设置 PIN 后重试"
                .to_string(),
        ),
        UserConsentVerificationResult::DeviceNotPresent => {
            Err("未检测到可用的 Windows Hello 设备，请确认本机支持指纹/人脸或已在登录选项中开启 PIN".to_string())
        }
        UserConsentVerificationResult::DisabledByPolicy => {
            Err("Windows Hello 已被系统策略禁用，请在组策略/账户设置中允许后重试".to_string())
        }
        UserConsentVerificationResult::DeviceBusy => {
            Err("验证设备正忙，请稍后重试".to_string())
        }
        UserConsentVerificationResult::RetriesExhausted => {
            Err("验证重试次数已达上限，请稍后再试".to_string())
        }
        other => Err(format!("Windows 身份验证未通过（代码 {}）", other.0)),
    }
}

fn ok_body(msg: &ExtensionMessage, body: Value) -> Value {
    json!({
        "id": msg.id,
        "type": msg.request_type,
        "ok": true,
        "body": body,
    })
}

fn err_resp(msg: &ExtensionMessage, code: &str, message: &str) -> Value {
    json!({
        "id": msg.id,
        "type": msg.request_type,
        "ok": false,
        "error": { "code": code, "message": message },
    })
}

fn locked_resp(msg: &ExtensionMessage) -> Value {
    err_resp(msg, "locked", "vault is locked")
}

fn item_urls(item: &Value) -> Vec<String> {
    match item.get("urls") {
        Some(Value::Array(arr)) => arr
            .iter()
            .filter_map(Value::as_str)
            .map(str::to_string)
            .collect(),
        Some(Value::String(s)) if !s.is_empty() => vec![s.clone()],
        _ => Vec::new(),
    }
}

fn url_host(raw: &str) -> String {
    let s = raw
        .trim()
        .trim_start_matches("https://")
        .trim_start_matches("http://");
    let host = s.split('/').next().unwrap_or("").split('?').next().unwrap_or("");
    let host = host.split(':').next().unwrap_or("").to_lowercase();
    host.strip_prefix("www.").unwrap_or(&host).to_string()
}

fn match_host(page_host: &str, item_host: &str) -> bool {
    if page_host.is_empty() || item_host.is_empty() {
        return false;
    }
    page_host == item_host
        || page_host.ends_with(&format!(".{item_host}"))
        || item_host.ends_with(&format!(".{page_host}"))
}

fn base32_decode(input: &str) -> Vec<u8> {
    let mut out = Vec::new();
    let mut buffer: u32 = 0;
    let mut bits = 0u32;
    for ch in input.chars() {
        let c = ch.to_ascii_uppercase();
        if c == '=' || c == ' ' || c == '-' {
            continue;
        }
        let val = match c {
            'A'..='Z' => c as u32 - 'A' as u32,
            '2'..='7' => c as u32 - '2' as u32 + 26,
            _ => continue,
        };
        buffer = (buffer << 5) | val;
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            out.push((buffer >> bits) as u8);
        }
    }
    out
}

fn compute_totp(secret: &str, totp_val: Option<&Value>) -> String {
    let key = base32_decode(secret);
    if key.is_empty() {
        return String::new();
    }
    let digits = totp_val
        .and_then(|t| t.get("digits"))
        .and_then(Value::as_u64)
        .unwrap_or(6) as u32;
    let period = totp_val
        .and_then(|t| t.get("period"))
        .and_then(Value::as_u64)
        .unwrap_or(30)
        .max(1);
    let alg = totp_val
        .and_then(|t| t.get("algorithm"))
        .and_then(Value::as_str)
        .unwrap_or("sha1")
        .to_lowercase();
    let counter = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
        / period;
    let msg_bytes = counter.to_be_bytes();

    let hs: Vec<u8> = if alg.contains("512") {
        let mut mac = Hmac::<Sha512>::new_from_slice(&key).unwrap();
        mac.update(&msg_bytes);
        mac.finalize().into_bytes().to_vec()
    } else if alg.contains("256") {
        let mut mac = Hmac::<Sha256>::new_from_slice(&key).unwrap();
        mac.update(&msg_bytes);
        mac.finalize().into_bytes().to_vec()
    } else {
        let mut mac = Hmac::<Sha1>::new_from_slice(&key).unwrap();
        mac.update(&msg_bytes);
        mac.finalize().into_bytes().to_vec()
    };
    let offset = (hs[hs.len() - 1] & 0x0f) as usize;
    let code = (((hs[offset] & 0x7f) as u32) << 24)
        | ((hs[offset + 1] as u32) << 16)
        | ((hs[offset + 2] as u32) << 8)
        | (hs[offset + 3] as u32);
    let modulus = 10u32.pow(digits);
    format!("{:0width$}", code % modulus, width = digits as usize)
}

pub fn run() -> io::Result<()> {
    let stdin = io::stdin();
    let mut reader: BufReader<_> = BufReader::new(stdin.lock());
    let stdout = io::stdout();
    let mut writer = BufWriter::new(stdout.lock());
    let mut vault = LocalVault::new();

    loop {
        let raw = match decode_frame(&mut reader) {
            Ok(Some(frame)) => frame,
            Ok(None) => break,
            Err(e) => {
                eprintln!("[pinevault-native-host] local frame error: {}", e.code());
                break;
            }
        };
        let value: Value = match serde_json::from_slice(&raw) {
            Ok(v) => v,
            Err(_) => continue,
        };
        let id = value.get("id").and_then(Value::as_str).unwrap_or("").to_string();
        let request_type = value
            .get("type")
            .and_then(Value::as_str)
            .unwrap_or("ping")
            .to_string();
        let response = match parse_extension_message(value) {
            Ok(msg) => vault.handle(&msg),
            Err(e) => json!({
                "id": id,
                "type": request_type,
                "ok": false,
                "error": { "code": e.code, "message": e.message },
            }),
        };
        let bytes = serde_json::to_vec(&response).unwrap_or_default();
        let framed = encode_frame(&bytes).map_err(|e| io::Error::new(io::ErrorKind::Other, e.code()))?;
        if writer.write_all(&framed).is_err() || writer.flush().is_err() {
            break;
        }
    }
    Ok(())
}
