//! Android JNI 桥接：供凭据提供程序独立进程内的原生 Kotlin 层调用。
//!
//! 本模块**只在 Android target 下编译**（见 `lib.rs` 的 `cfg(target_os = "android")`），
//! 复用 `handle` 层已有的 Argon2id 派生 / XChaCha20-Poly1305 解密逻辑，不重复实现密码学。
//!
//! ## 职责边界
//!
//! - 输入：`.pvlt` 信封字节 + 主密码（或 base64 VaultKey）；
//! - 输出：UTF-8 JSON 包络 `{"ok": true, "vaultId": ..., "entries": [...]}` 或
//!   `{"ok": false, "error": "..."}`；
//! - 返回的 `entries` 是解密后条目在**进程内存内**的映射（含密码 / userHandle 等机密字段），
//!   只在本 Activity 进程内使用，不写回磁盘、不外泄到其他进程；
//! - 句柄在提取完条目后立即 `close`，不在注册表中保留常驻句柄。
//!
//! ## JNI 说明
//!
//! 为避免引入额外依赖（`Cargo.toml` 仅允许追加 `cdylib`），这里按 `jni.h` vtable
//! 索引手写最小调用面：字符串读取 / 字节数组读取 / 构造返回 `jstring`。
//! vtable 槽位索引与 NDK `jni.h` 顺序一致。

use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_void};
use std::panic::{catch_unwind, AssertUnwindSafe};

use serde_json::{json, Value};

use crate::handle::{self, CoreError};

// ---------------------------------------------------------------------------
// JNI 原始类型与 vtable 槽位索引（对齐 NDK jni.h `JNINativeInterface`）
// ---------------------------------------------------------------------------

type JniEnv = *const *const c_void;
type JObject = *mut c_void;
type JString = JObject;
type JByteArray = JObject;
type JBoolean = u8;
type JSize = i32;
type JInt = i32;

const SLOT_GET_STRING_UTF_CHARS: usize = 169;
const SLOT_RELEASE_STRING_UTF_CHARS: usize = 170;
const SLOT_GET_ARRAY_LENGTH: usize = 171;
const SLOT_GET_BYTE_ARRAY_ELEMENTS: usize = 184;
const SLOT_RELEASE_BYTE_ARRAY_ELEMENTS: usize = 192;
const SLOT_NEW_STRING_UTF: usize = 167;

const JNI_ABORT: JInt = 2;

type FnGetStringUtfChars =
    unsafe extern "C" fn(JniEnv, JString, *mut JBoolean) -> *const c_char;
type FnReleaseStringUtfChars =
    unsafe extern "C" fn(JniEnv, JString, *const c_char);
type FnGetArrayLength = unsafe extern "C" fn(JniEnv, JObject) -> JSize;
type FnGetByteArrayElements =
    unsafe extern "C" fn(JniEnv, JByteArray, *mut JBoolean) -> *mut i8;
type FnReleaseByteArrayElements =
    unsafe extern "C" fn(JniEnv, JByteArray, *mut i8, JInt);
type FnNewStringUtf = unsafe extern "C" fn(JniEnv, *const c_char) -> JString;

unsafe fn vtable(env: JniEnv) -> *const usize {
    (*env) as *const usize
}

unsafe fn slot<F: Sized>(env: JniEnv, index: usize) -> F {
    let raw = vtable(env).add(index).read();
    // vtable 槽位即函数指针；transmute_copy 按 F（函数指针，8 字节）拷贝，
    // 规避泛型 F 无法直接 transmute 的大小检查。
    std::mem::transmute_copy::<usize, F>(&raw)
}

/// 读取 jstring 为 UTF-8 `String`；空指针返回错误。
unsafe fn read_jstring(env: JniEnv, value: JString) -> Result<String, CoreError> {
    if value.is_null() {
        return Err(CoreError::BadRequest("null string argument".into()));
    }
    let get_chars = slot::<FnGetStringUtfChars>(env, SLOT_GET_STRING_UTF_CHARS);
    let release = slot::<FnReleaseStringUtfChars>(env, SLOT_RELEASE_STRING_UTF_CHARS);
    let chars = get_chars(env, value, std::ptr::null_mut());
    if chars.is_null() {
        return Err(CoreError::BadRequest("cannot read JNI string".into()));
    }
    // 先做 UTF-8 校验并拷出拥有的 String，随后**无条件** release 本地 UTF 副本；
    // 否则非法 UTF-8 路径上的提前 `?` 会跳过 release，造成 JNI 本地引用泄漏。
    let decoded = CStr::from_ptr(chars).to_str().map(str::to_owned);
    release(env, value, chars);
    decoded.map_err(|e| CoreError::BadRequest(e.to_string()))
}

/// 读取 jbyteArray 为字节切片的本地拷贝；数组为空返回空切片。
unsafe fn read_jbyte_array(env: JniEnv, array: JByteArray) -> Result<Vec<u8>, CoreError> {
    if array.is_null() {
        return Err(CoreError::BadRequest("null bytes argument".into()));
    }
    let get_len = slot::<FnGetArrayLength>(env, SLOT_GET_ARRAY_LENGTH);
    let get_elems = slot::<FnGetByteArrayElements>(env, SLOT_GET_BYTE_ARRAY_ELEMENTS);
    let release = slot::<FnReleaseByteArrayElements>(env, SLOT_RELEASE_BYTE_ARRAY_ELEMENTS);

    let len = get_len(env, array) as usize;
    if len == 0 {
        return Ok(Vec::new());
    }
    let elems = get_elems(env, array, std::ptr::null_mut());
    if elems.is_null() {
        return Err(CoreError::BadRequest("cannot read JNI byte array".into()));
    }
    // jbyte 为 i8；按位转 u8 后拷出，释放本地副本（JNI_ABORT 不再回拷）。
    let copy = std::slice::from_raw_parts(elems, len)
        .iter()
        .map(|b| *b as u8)
        .collect();
    release(env, array, elems, JNI_ABORT);
    Ok(copy)
}

/// 构造返回给 JVM 的 `jstring`；失败包络也走同一通道。
unsafe fn new_jstring(env: JniEnv, text: &str) -> JString {
    let new_string = slot::<FnNewStringUtf>(env, SLOT_NEW_STRING_UTF);
    let c = CString::new(text).unwrap_or_else(|_| {
        CString::new("{\"ok\":false,\"error\":\"response contains NUL\"}").unwrap()
    });
    new_string(env, c.as_ptr())
}

// ---------------------------------------------------------------------------
// 条目提取（进程内内存映射；字段别名与 format.rs / index.rs 保持一致）
// ---------------------------------------------------------------------------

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
                        if !s.is_empty() && !out.iter().any(|o| o == &s) {
                            out.push(s);
                        }
                    }
                }
            }
            Value::String(s) => {
                let s = s.trim().to_lowercase();
                if !s.is_empty() && !out.iter().any(|o| o == &s) {
                    out.push(s);
                }
            }
            _ => {}
        }
    }
    out
}

fn host_of(raw: &str) -> String {
    let s = raw.trim().to_lowercase();
    let after = s.split_once("://").map(|(_, r)| r).unwrap_or(&s);
    let authority = after
        .trim_start_matches('/')
        .rsplit('@')
        .next()
        .unwrap_or("")
        .split('/')
        .next()
        .unwrap_or("")
        .split('?')
        .next()
        .unwrap_or("")
        .rsplit(':')
        .next()
        .unwrap_or("");
    authority.strip_prefix("www.").unwrap_or(authority).to_string()
}

/// 把解密后的条目映射为进程内返回给 Kotlin 的 JSON 对象。
///
/// 注意：`password` / `userHandle` 等机密字段只出现在本 JSON 中，供同进程 Activity
/// 组装凭据响应使用；落盘的最小索引（`index` 模块）不会包含这些字段。
fn summarize_item(item: &Value) -> Option<Value> {
    let id = first_str(item, &["id"])?;
    if id.is_empty() {
        return None;
    }

    let title = first_str(item, &["title", "name", "label"]).unwrap_or_default();
    let username = first_str(item, &["username", "login", "user", "account"]).unwrap_or_default();
    let password = first_str(item, &["password"]).unwrap_or_default();

    let urls = str_list(item, &["urls", "url", "website"]);
    let mut domains = str_list(item, &["domains", "webDomains"]);
    for u in &urls {
        let host = host_of(u);
        if !host.is_empty() && !domains.iter().any(|d| d == &host) {
            domains.push(host);
        }
    }
    let package_names = str_list(item, &["packageNames", "package_names", "androidPackages"]);

    let passkeys: Vec<Value> = ["passkeys", "passkey", "webauthnCredentials", "credential"]
        .iter()
        .filter_map(|k| item.get(*k))
        .flat_map(|v| match v {
            Value::Array(arr) => arr.iter().collect(),
            Value::Object(_) => vec![v],
            _ => Vec::new(),
        })
        .filter_map(|pk| {
            let credential_id = first_str(pk, &["credentialId", "credential_id"])?;
            Some(json!({
                "credentialId": credential_id,
                "rpId": first_str(pk, &["rpId", "rp_id"]).unwrap_or_default(),
                "username": first_str(pk, &["username", "userName"]).unwrap_or_default(),
                "userHandle": first_str(pk, &["userHandle", "user_handle"]).unwrap_or_default(),
            }))
        })
        .collect();

    Some(json!({
        "id": id,
        "title": title,
        "username": username,
        "password": password,
        "urls": urls,
        "domains": domains,
        "packageNames": package_names,
        "passkeys": passkeys,
    }))
}

/// 解锁并提取条目；成功后关闭句柄，不在注册表常驻。
fn unlock_and_collect(
    bytes: &[u8],
    unlock: impl FnOnce(&[u8]) -> Result<handle::UnlockedVault, CoreError>,
) -> Result<Value, CoreError> {
    let unlocked = unlock(bytes)?;
    let vault_id = unlocked
        .vault_json
        .get("id")
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string();

    let items = unlocked
        .vault_json
        .get("items")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let entries: Vec<Value> = items.iter().filter_map(summarize_item).collect();

    Ok(json!({ "vaultId": vault_id, "entries": entries }))
}

// ---------------------------------------------------------------------------
// JNI 导出
// ---------------------------------------------------------------------------

/// 主密码解锁。
///
/// Kotlin 侧对应：`NativeVaultBridge.nativeUnlockPassword(bytes, password)`。
#[no_mangle]
pub extern "C" fn Java_app_pinevault_client_credential_NativeVaultBridge_nativeUnlockPassword(
    env: JniEnv,
    _class: JObject,
    vault: JByteArray,
    password: JString,
) -> JString {
    let result = catch_unwind(AssertUnwindSafe(|| -> Result<Value, CoreError> {
        let bytes = unsafe { read_jbyte_array(env, vault) }?;
        let secret = unsafe { read_jstring(env, password) }?;
        let unlocked = unlock_and_collect(bytes.as_slice(), |b| {
            handle::unlock_with_password(b, secret.as_str())
        })?;
        let mut value = unlocked;
        value["ok"] = json!(true);
        Ok(value)
    }));

    let text = match result {
        Ok(Ok(v)) => serde_json::to_string(&v)
            .unwrap_or_else(|_| "{\"ok\":false,\"error\":\"json encode failed\"}".into()),
        Ok(Err(e)) => json!({"ok": false, "error": e.to_string()}).to_string(),
        Err(_) => "{\"ok\":false,\"error\":\"internal panic in native core\"}".to_string(),
    };
    unsafe { new_jstring(env, &text) }
}

/// VaultKey（base64）免主密码解锁。
///
/// Kotlin 侧对应：`NativeVaultBridge.nativeUnlockWithKey(bytes, vaultKeyB64)`。
#[no_mangle]
pub extern "C" fn Java_app_pinevault_client_credential_NativeVaultBridge_nativeUnlockWithKey(
    env: JniEnv,
    _class: JObject,
    vault: JByteArray,
    vault_key_b64: JString,
) -> JString {
    let result = catch_unwind(AssertUnwindSafe(|| -> Result<Value, CoreError> {
        let bytes = unsafe { read_jbyte_array(env, vault) }?;
        let key_b64 = unsafe { read_jstring(env, vault_key_b64) }?;
        let unlocked = unlock_and_collect(bytes.as_slice(), |b| {
            handle::unlock_with_key(b, key_b64.as_str())
        })?;
        let mut value = unlocked;
        value["ok"] = json!(true);
        Ok(value)
    }));

    let text = match result {
        Ok(Ok(v)) => serde_json::to_string(&v)
            .unwrap_or_else(|_| "{\"ok\":false,\"error\":\"json encode failed\"}".into()),
        Ok(Err(e)) => json!({"ok": false, "error": e.to_string()}).to_string(),
        Err(_) => "{\"ok\":false,\"error\":\"internal panic in native core\"}".to_string(),
    };
    unsafe { new_jstring(env, &text) }
}
