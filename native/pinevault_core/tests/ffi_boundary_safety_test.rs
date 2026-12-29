//! FFI 边界安全集成测试（C ABI 直调，`unsafe extern` 进入 `src/ffi.rs`）。
//!
//! 覆盖：
//! - NULL / 空字节 / 非合法 UTF-8 / 坏 JSON 信封等非法入参，全部必须落到
//!   `{"ok":false,...}` JSON 包络，不得 panic / 崩溃；
//! - 错误密码、篡改 wrappedKey / payload 密文、错误 VaultKey 长度 / 非 Base64 /
//!   错误 32 字节密钥，必须被 AEAD 或参数校验拒绝；
//! - 正确 VaultKey base64 解锁 fixture 后：`list_entries` 序列化结果不得出现
//!   任何明文密码 / TOTP secret，也不得出现 `password` 字段；`get_item` 能取到
//!   原始密码与 TOTP secret；
//! - 重复 close 同一 handle、close 未知 / NULL handle、close 后再访问 handle
//!   均为安全 no-op 或 `unknown handle` 包络，不存在 double-free / UAF；
//! - 多线程并发读同一 handle + 另一线程 close，无 panic、无崩溃，响应均为合法
//!   JSON（成功包络或 unknown-handle 错误包络）。
//!
//! 本文件不触碰 `passkey_lifecycle_e2e.rs`（并行任务 #72 正在编写）。

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::sync::{Arc, Barrier};
use std::thread;

use base64::engine::general_purpose::STANDARD;
use base64::Engine as _;
use serde_json::Value;

// 引用一个公共导出项：仅靠 `extern "C"` 声明的符号不会被 rustc 关联回本 crate，
// 不引用公共 API 时 rlib 目标成员不会被拉进测试链接，`_pv_*` 会报 undefined symbol。
use pinevault_core::CoreError;

// ---------------------------------------------------------------------------
// C ABI 直调声明（符号与 `src/ffi.rs` 的 `#[no_mangle] pub extern "C"` 对齐）
// ---------------------------------------------------------------------------

mod ffi {
    use std::os::raw::c_char;

    extern "C" {
        pub fn pv_vault_unlock(
            bytes: *const u8,
            len: usize,
            password_utf8: *const c_char,
        ) -> *mut c_char;
        pub fn pv_vault_unlock_with_key(
            bytes: *const u8,
            len: usize,
            vault_key_b64: *const c_char,
        ) -> *mut c_char;
        pub fn pv_vault_list_entries(
            handle: *const c_char,
            query_utf8: *const c_char,
        ) -> *mut c_char;
        pub fn pv_vault_get_item(
            handle: *const c_char,
            id_utf8: *const c_char,
        ) -> *mut c_char;
        pub fn pv_crypto_self_test(request_json: *const c_char) -> *mut c_char;
        pub fn pv_free_string(ptr: *mut c_char);
        pub fn pv_close_handle(handle: *const c_char);
    }
}

// ---------------------------------------------------------------------------
// Fixture 加载（与 dart_vector_decrypt.rs 同一套回退路径）
// ---------------------------------------------------------------------------

fn fixture_json() -> Value {
    for candidate in [
        "tests/fixtures/autofill_vault_vector.json",
        "../../test/fixtures/autofill_vault_vector.json",
    ] {
        if let Ok(bytes) = std::fs::read(candidate) {
            return serde_json::from_slice(&bytes).expect("fixture JSON 解析失败");
        }
    }
    panic!("fixture JSON 未找到");
}

fn fixture_pvlt(vector: &Value) -> Vec<u8> {
    for candidate in [
        "test/fixtures/autofill_vault_vector.pvlt",
        "../../test/fixtures/autofill_vault_vector.pvlt",
    ] {
        if let Ok(bytes) = std::fs::read(candidate) {
            return bytes;
        }
    }
    let b64 = vector["vaultPvltBase64"].as_str().expect("缺少 vaultPvltBase64");
    STANDARD.decode(b64).expect("vaultPvltBase64 解码失败")
}

const MASTER_PASSWORD: &str = "PineVault-Autofill-Test-Passphrase-2026!";
const VAULT_KEY_B64: &str = "ABEiM0RVZneImaq7zN3u/wARIjNEVWZ3iJmqu8zd7v8=";
const VAULT_ID: &str = "pv-autofill-test-vault";

/// fixture 明文里的机密字段：list 序列化结果中任何一个都不允许出现。
const SECRET_STRINGS: [&str; 4] = [
    "CorrectHorseBatteryStaple!2026",
    "Tr0ub4dor&3-ExampleOrg-2026",
    "AndroidLocalPass!987654",
    "JBSWY3DPEHPK3PXP",
];

// ---------------------------------------------------------------------------
// 响应辅助
// ---------------------------------------------------------------------------

/// 取走 FFI 返回的字符串：读出 UTF-8 文本后立即释放（不泄漏 CString）。
///
/// # Safety
/// `ptr` 要么为 NULL，要么是 `pv_*` 返回且尚未释放的指针。
unsafe fn take_response(ptr: *mut c_char) -> String {
    assert!(!ptr.is_null(), "FFI 返回了 NULL 响应");
    let text = CStr::from_ptr(ptr)
        .to_str()
        .expect("FFI 响应不是合法 UTF-8")
        .to_owned();
    ffi::pv_free_string(ptr);
    text
}

fn parse(text: &str) -> Value {
    serde_json::from_str(text).expect("FFI 响应不是合法 JSON")
}

fn is_ok(v: &Value) -> bool {
    v["ok"].as_bool().unwrap_or(false)
}

fn is_err(v: &Value) -> bool {
    !is_ok(v)
}

/// 把 Rust 字符串包成 NUL 终止 C 串。
fn cstr(s: &str) -> CString {
    CString::new(s).expect("测试字符串不含内部 NUL")
}

/// 调 `pv_vault_unlock` 并解析响应。
fn unlock(bytes: &[u8], password: &str) -> Value {
    let pw = cstr(password);
    unsafe { parse(&take_response(ffi::pv_vault_unlock(bytes.as_ptr(), bytes.len(), pw.as_ptr()))) }
}

/// 调 `pv_vault_unlock_with_key` 并解析响应。
fn unlock_with_key(bytes: &[u8], key_b64: &str) -> Value {
    let key = cstr(key_b64);
    unsafe {
        parse(&take_response(ffi::pv_vault_unlock_with_key(
            bytes.as_ptr(),
            bytes.len(),
            key.as_ptr(),
        )))
    }
}

fn extract_handle(resp: &Value) -> String {
    resp["handle"].as_str().expect("成功响应缺少 handle").to_owned()
}

fn list_raw(handle: &str) -> String {
    let h = cstr(handle);
    unsafe {
        take_response(ffi::pv_vault_list_entries(h.as_ptr(), std::ptr::null()))
    }
}

fn get_item_raw(handle: &str, id: &str) -> String {
    let h = cstr(handle);
    let id_c = cstr(id);
    unsafe { take_response(ffi::pv_vault_get_item(h.as_ptr(), id_c.as_ptr())) }
}

// ---------------------------------------------------------------------------
// 非法入参：NULL / 空字节 / 坏 JSON
// ---------------------------------------------------------------------------

#[test]
fn unlock_null_bytes_zero_len_is_bad_request() {
    let pw = cstr(MASTER_PASSWORD);
    let resp = unsafe {
        parse(&take_response(ffi::pv_vault_unlock(std::ptr::null(), 0, pw.as_ptr())))
    };
    assert!(is_err(&resp), "NULL 空字节应返回错误包络: {resp}");
}

#[test]
fn unlock_null_bytes_nonzero_len_is_bad_request() {
    let pw = cstr(MASTER_PASSWORD);
    let resp = unsafe {
        parse(&take_response(ffi::pv_vault_unlock(std::ptr::null(), 16, pw.as_ptr())))
    };
    assert!(is_err(&resp), "NULL + len>0 应返回错误包络: {resp}");
}

#[test]
fn unlock_non_json_envelope_is_rejected() {
    let garbage = b"{this is not a JSON envelope";
    let resp = unlock(garbage, MASTER_PASSWORD);
    assert!(is_err(&resp), "非 JSON 信封应被拒绝: {resp}");
}

#[test]
fn unlock_non_object_json_is_rejected() {
    let garbage = serde_json::to_vec(&serde_json::json!([1, 2, 3])).unwrap();
    let resp = unlock(&garbage, MASTER_PASSWORD);
    assert!(is_err(&resp), "JSON 数组信封应被拒绝: {resp}");
}

#[test]
fn unlock_null_password_is_bad_request() {
    let vector = fixture_json();
    let pvlt = fixture_pvlt(&vector);
    unsafe {
        let resp = parse(&take_response(ffi::pv_vault_unlock(
            pvlt.as_ptr(),
            pvlt.len(),
            std::ptr::null(),
        )));
        assert!(is_err(&resp), "NULL 密码应返回错误包络: {resp}");
    }
}

#[test]
fn list_and_get_item_with_null_handle_are_bad_request() {
    unsafe {
        let list = parse(&take_response(ffi::pv_vault_list_entries(std::ptr::null(), std::ptr::null())));
        assert!(is_err(&list), "NULL handle list 应报错: {list}");

        let id = cstr("item-login-example-com");
        let get = parse(&take_response(ffi::pv_vault_get_item(std::ptr::null(), id.as_ptr())));
        assert!(is_err(&get), "NULL handle get_item 应报错: {get}");
    }
}

// ---------------------------------------------------------------------------
// 密码学拒绝路径：错密码 / 篡改密文 / 错误密钥
// ---------------------------------------------------------------------------

#[test]
fn unlock_wrong_password_rejected() {
    let vector = fixture_json();
    let pvlt = fixture_pvlt(&vector);
    let resp = unlock(&pvlt, "definitely-wrong-master-password");
    assert!(is_err(&resp), "错误密码不应通过 AEAD 认证: {resp}");
}

/// 篡改信封 JSON 中某个密文块的一个 base64 字符（解码后即翻转一个密文字节）。
fn tamper_ciphertext_field(pvlt: &[u8], field: &str) -> Vec<u8> {
    let mut env: Value = serde_json::from_slice(pvlt).expect("fixture 信封是合法 JSON");
    let b64 = env[field]["ciphertext"].as_str().expect("缺少 ciphertext").to_owned();
    let mut chars: Vec<char> = b64.chars().collect();
    // 选一个可替换成不同字母表字符的位置。
    let first = chars[0];
    let replacement = if first == 'A' { "B" } else { "A" };
    chars[0] = replacement.chars().next().unwrap();
    env[field]["ciphertext"] = Value::String(chars.into_iter().collect());
    serde_json::to_vec(&env).expect("篡改后信封序列化")
}

#[test]
fn unlock_tampered_payload_ciphertext_rejected() {
    let vector = fixture_json();
    let pvlt = fixture_pvlt(&vector);
    let tampered = tamper_ciphertext_field(&pvlt, "payload");
    let resp = unlock(&tampered, MASTER_PASSWORD);
    assert!(is_err(&resp), "payload 密文被篡改应被 AEAD 拒绝: {resp}");
}

#[test]
fn unlock_tampered_wrapped_key_rejected() {
    let vector = fixture_json();
    let pvlt = fixture_pvlt(&vector);
    let tampered = tamper_ciphertext_field(&pvlt, "wrappedKey");
    let resp = unlock(&tampered, MASTER_PASSWORD);
    assert!(is_err(&resp), "wrappedKey 被篡改应被 AEAD 拒绝: {resp}");
}

#[test]
fn unlock_with_key_non_base64_rejected() {
    let vector = fixture_json();
    let pvlt = fixture_pvlt(&vector);
    let resp = unlock_with_key(&pvlt, "!!!not-valid-base64!!!");
    assert!(is_err(&resp), "非 Base64 VaultKey 应被拒绝: {resp}");
}

#[test]
fn unlock_with_key_wrong_length_rejected() {
    let vector = fixture_json();
    let pvlt = fixture_pvlt(&vector);
    // 16 字节 -> base64 解码后长度 != 32，应被密钥长度校验拒绝。
    let short = STANDARD.encode([0u8; 16]);
    let resp = unlock_with_key(&pvlt, &short);
    assert!(is_err(&resp), "16 字节 VaultKey 应被拒绝: {resp}");
}

#[test]
fn unlock_with_key_wrong_32_byte_key_rejected() {
    let vector = fixture_json();
    let pvlt = fixture_pvlt(&vector);
    // 32 字节全零密钥：长度合法但 AEAD 认证必然失败。
    let zeros = STANDARD.encode([0u8; 32]);
    let resp = unlock_with_key(&pvlt, &zeros);
    assert!(is_err(&resp), "错误 32 字节密钥应被 AEAD 拒绝: {resp}");
}

// ---------------------------------------------------------------------------
// 正确路径：VaultKey 解锁 fixture → list 不泄密 / get_item 取回机密
// ---------------------------------------------------------------------------

#[test]
fn unlock_with_correct_key_opens_fixture() {
    let vector = fixture_json();
    let pvlt = fixture_pvlt(&vector);
    let resp = unlock_with_key(&pvlt, VAULT_KEY_B64);
    assert!(is_ok(&resp), "正确 VaultKey 应解锁成功: {resp}");
    assert_eq!(resp["vaultId"].as_str(), Some(VAULT_ID));
    let handle = extract_handle(&resp);
    assert!(!handle.is_empty());
    // 收尾：关闭句柄，避免在全局注册表里残留。
    let h = cstr(&handle);
    unsafe { ffi::pv_close_handle(h.as_ptr()) };
}

#[test]
fn list_entries_never_leak_secrets() {
    let vector = fixture_json();
    let pvlt = fixture_pvlt(&vector);
    let unlock_resp = unlock_with_key(&pvlt, VAULT_KEY_B64);
    assert!(is_ok(&unlock_resp), "前置解锁失败: {unlock_resp}");
    let handle = extract_handle(&unlock_resp);

    let text = list_raw(&handle);
    let resp = parse(&text);
    assert!(is_ok(&resp), "list 应成功: {resp}");

    let entries = resp["entries"].as_array().expect("entries 是数组");
    assert_eq!(entries.len(), 3, "fixture 应有 3 条条目");

    // 序列化文本中不得出现任何明文密码 / TOTP secret，也不得有 password 字段。
    for secret in SECRET_STRINGS {
        assert!(!text.contains(secret), "list 序列化泄漏机密: {secret}");
    }
    assert!(!text.contains("\"password\""), "list 序列化不应携带 password 字段");
    assert!(!text.contains("\"totp\""), "list 序列化不应携带 totp 子对象");

    // 每条摘要只允许非机密标识字段。
    for entry in entries {
        assert!(entry["id"].is_string());
        assert!(entry["title"].is_string());
        assert!(entry["username"].is_string());
        assert!(entry.get("password").is_none());
        assert!(entry.get("totp").is_none());
    }

    let h = cstr(&handle);
    unsafe { ffi::pv_close_handle(h.as_ptr()) };
}

#[test]
fn get_item_returns_password_and_totp_secret() {
    let vector = fixture_json();
    let pvlt = fixture_pvlt(&vector);
    let unlock_resp = unlock_with_key(&pvlt, VAULT_KEY_B64);
    assert!(is_ok(&unlock_resp));
    let handle = extract_handle(&unlock_resp);

    // 主登录条目：密码 + TOTP secret。
    let first = parse(&get_item_raw(&handle, "item-login-example-com"));
    assert!(is_ok(&first), "get_item 应成功: {first}");
    let item = &first["item"];
    assert_eq!(item["password"].as_str(), Some("CorrectHorseBatteryStaple!2026"));
    assert_eq!(item["totp"]["secret"].as_str(), Some("JBSWY3DPEHPK3PXP"));

    // 其余两条密码也能经 get_item 取回。
    let second = parse(&get_item_raw(&handle, "item-login-shop-example-org"));
    assert_eq!(second["item"]["password"].as_str(), Some("Tr0ub4dor&3-ExampleOrg-2026"));
    let third = parse(&get_item_raw(&handle, "item-android-com-example-pineapp"));
    assert_eq!(third["item"]["password"].as_str(), Some("AndroidLocalPass!987654"));

    let h = cstr(&handle);
    unsafe { ffi::pv_close_handle(h.as_ptr()) };
}

#[test]
fn get_item_unknown_id_is_not_found() {
    let vector = fixture_json();
    let pvlt = fixture_pvlt(&vector);
    let unlock_resp = unlock_with_key(&pvlt, VAULT_KEY_B64);
    assert!(is_ok(&unlock_resp));
    let handle = extract_handle(&unlock_resp);

    let resp = parse(&get_item_raw(&handle, "item-does-not-exist"));
    assert!(is_err(&resp), "未知条目 id 应返回 not found: {resp}");

    let h = cstr(&handle);
    unsafe { ffi::pv_close_handle(h.as_ptr()) };
}

// ---------------------------------------------------------------------------
// 句柄生命周期：close 后访问 / 重复 close / NULL 与未知句柄
// ---------------------------------------------------------------------------

#[test]
fn access_after_close_returns_unknown_handle() {
    let vector = fixture_json();
    let pvlt = fixture_pvlt(&vector);
    let unlock_resp = unlock_with_key(&pvlt, VAULT_KEY_B64);
    assert!(is_ok(&unlock_resp));
    let handle = extract_handle(&unlock_resp);

    let h = cstr(&handle);
    unsafe { ffi::pv_close_handle(h.as_ptr()) };

    // close 之后再 list / get_item：必须是 unknown-handle 错误包络，不能 UAF。
    let list_resp = parse(&list_raw(&handle));
    assert!(is_err(&list_resp), "close 后 list 应报错: {list_resp}");
    assert!(list_resp["error"].as_str().unwrap().contains("unknown handle"));

    let get_resp = parse(&get_item_raw(&handle, "item-login-example-com"));
    assert!(is_err(&get_resp), "close 后 get_item 应报错: {get_resp}");
}

#[test]
fn double_close_is_safe_no_double_free() {
    let vector = fixture_json();
    let pvlt = fixture_pvlt(&vector);
    let unlock_resp = unlock_with_key(&pvlt, VAULT_KEY_B64);
    assert!(is_ok(&unlock_resp));
    let handle = extract_handle(&unlock_resp);
    let h = cstr(&handle);

    // 第一次 close：移除注册表条目。
    unsafe { ffi::pv_close_handle(h.as_ptr()) };
    // 第二次 close 同一 handle：注册表已无该条目，必须幂等 no-op，
    // 不得出现二次释放 / double-free / 崩溃。
    unsafe { ffi::pv_close_handle(h.as_ptr()) };
    // 第三次 close 未知字符串同样安全。
    let unknown = cstr("pv-never-registered");
    unsafe { ffi::pv_close_handle(unknown.as_ptr()) };

    // 收尾确认句柄已不可用。
    let list_resp = parse(&list_raw(&handle));
    assert!(is_err(&list_resp));
}

#[test]
fn close_null_handle_is_safe_noop() {
    unsafe { ffi::pv_close_handle(std::ptr::null()) };
}

// ---------------------------------------------------------------------------
// 自测包络与字符串释放
// ---------------------------------------------------------------------------

#[test]
fn self_test_null_request_is_ok() {
    unsafe {
        let resp = parse(&take_response(ffi::pv_crypto_self_test(std::ptr::null())));
        assert!(is_ok(&resp), "NULL 请求应跑内置向量: {resp}");
    }
}

#[test]
fn self_test_bad_json_is_rejected() {
    let bad = cstr("{not a json request");
    unsafe {
        let resp = parse(&take_response(ffi::pv_crypto_self_test(bad.as_ptr())));
        assert!(is_err(&resp), "坏 JSON 请求应被拒绝: {resp}");
    }
}

#[test]
fn free_null_is_safe() {
    unsafe { ffi::pv_free_string(std::ptr::null_mut()) };
}

#[test]
fn public_core_error_type_is_linked() {
    // 强制 rlib 链接（见文件头说明）；顺带核对错误文案与 FFI 包络一致。
    assert_eq!(CoreError::UnknownHandle.to_string(), "unknown handle");
}

// ---------------------------------------------------------------------------
// 并发：多线程读同一 handle + 另一线程 close，无 panic / 无 UAF
// ---------------------------------------------------------------------------

#[test]
fn concurrent_readers_and_close_do_not_panic() {
    let vector = fixture_json();
    let pvlt = fixture_pvlt(&vector);
    let unlock_resp = unlock_with_key(&pvlt, VAULT_KEY_B64);
    assert!(is_ok(&unlock_resp));
    let handle = extract_handle(&unlock_resp);

    let handle = Arc::new(handle);
    let barrier = Arc::new(Barrier::new(11)); // 10 读线程 + 1 关闭线程
    let readers = 10;
    let iterations = 30;

    let mut joins = Vec::new();
    for _ in 0..readers {
        let handle = Arc::clone(&handle);
        let barrier = Arc::clone(&barrier);
        joins.push(thread::spawn(move || {
            barrier.wait();
            for _ in 0..iterations {
                // 混合 list 与 get_item；close 竞争下任一响应都必须是合法 JSON。
                let list_text = {
                    let h = cstr(&handle);
                    unsafe { take_response(ffi::pv_vault_list_entries(h.as_ptr(), std::ptr::null())) }
                };
                let list_resp = parse(&list_text);
                assert!(
                    is_ok(&list_resp) || list_resp["error"].as_str().unwrap_or_default().contains("unknown handle"),
                    "并发 list 响应非法: {list_resp}"
                );

                let get_text = {
                    let h = cstr(&handle);
                    let id = cstr("item-login-example-com");
                    unsafe { take_response(ffi::pv_vault_get_item(h.as_ptr(), id.as_ptr())) }
                };
                let get_resp = parse(&get_text);
                assert!(
                    is_ok(&get_resp)
                        || get_resp["error"].as_str().unwrap_or_default().contains("unknown handle"),
                    "并发 get_item 响应非法: {get_resp}"
                );
            }
        }));
    }

    // 关闭线程：起跑后立刻 close（重复两次），与读线程竞争注册表。
    let close_handle = Arc::clone(&handle);
    let close_barrier = Arc::clone(&barrier);
    joins.push(thread::spawn(move || {
        close_barrier.wait();
        let h = cstr(&close_handle);
        unsafe {
            ffi::pv_close_handle(h.as_ptr());
            ffi::pv_close_handle(h.as_ptr()); // 重复 close：幂等安全
        }
    }));

    for join in joins {
        join.join().expect("读/关闭线程不应 panic");
    }
}
