//! PineVault Native Messaging Host 二进制入口。
//!
//! - macOS / Windows：本地独立模式，由 Native Host 本地解封 VaultKey（macOS Touch ID /
//!   Windows DPAPI）并直接读本地密码库供数据，不依赖松匣主 App 运行。
//! - 其他平台：读取共享 token 与主 App 完成 `hello` 握手，stdio ↔ socket 转发。
//! - 诊断 / 日志只写 stderr，stdout 绝不输出非帧文本。

#[cfg(any(target_os = "macos", windows))]
mod local_vault;
mod origin_check;
mod protocol;
mod transport;

use std::io::{self};

use origin_check::{is_allowed, parse_cli, parse_origin};

#[cfg(not(any(target_os = "macos", windows)))]
use std::io::{BufReader, BufWriter, Write};
#[cfg(not(any(target_os = "macos", windows)))]
use protocol::{
    build_error_frame, default_endpoint, decode_frame, error_code, read_token_file,
    resolve_token_path, HostSession, TransportLike,
};

#[cfg(not(any(target_os = "macos", windows)))]
struct BridgeAdapter(Box<dyn transport::BridgeTransport>);

#[cfg(not(any(target_os = "macos", windows)))]
impl TransportLike for BridgeAdapter {
    fn exchange(&mut self, framed_request: &[u8]) -> io::Result<Vec<u8>> {
        self.0.exchange(framed_request)
    }
}

fn log_diag(message: &str) {
    eprintln!("[pinevault-native-host] {message}");
}

fn env_var(name: &str) -> Option<String> {
    std::env::var(name).ok().filter(|v| !v.is_empty())
}

fn main() -> io::Result<()> {
    let argv: Vec<String> = std::env::args().collect();
    let cli = parse_cli(&argv);

    let mut whitelist: Vec<String> = cli.allowed_origins.clone();
    if let Some(env_origins) = env_var("PINEVAULT_ALLOWED_ORIGINS") {
        whitelist.extend(
            env_origins
                .split(',')
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string),
        );
    }

    let origin_arg = match cli.origin_arg.as_deref() {
        Some(arg) => arg,
        None => {
            log_diag("missing caller origin argument");
            std::process::exit(2);
        }
    };
    let origin = match parse_origin(origin_arg) {
        Ok(origin) => origin,
        Err(e) => {
            log_diag(&format!("origin rejected: {e}"));
            std::process::exit(2);
        }
    };
    if !is_allowed(&origin, &whitelist) {
        log_diag(&format!("origin not in whitelist: {}", origin.normalized));
        std::process::exit(3);
    }

    #[cfg(any(target_os = "macos", windows))]
    {
        local_vault::run()
    }

    #[cfg(not(any(target_os = "macos", windows)))]
    run_app_bridge(cli, origin.normalized)
}

#[cfg(not(any(target_os = "macos", windows)))]
fn run_app_bridge(cli: origin_check::CliConfig, verified_origin: String) -> io::Result<()> {
    let endpoint = cli.endpoint.clone().unwrap_or_else(default_endpoint);
    let token_file = resolve_token_path(cli.token_file.as_ref(), env_var("PINEVAULT_BRIDGE_TOKEN_FILE").as_deref());

    // ---- 2. 读取本机共享 token ----
    let token = match read_token_file(&token_file) {
        Ok(token) if !token.is_empty() => token,
        Ok(_) => {
            log_diag(&format!("token file is empty: {}", token_file.display()));
            std::process::exit(4);
        }
        Err(e) => {
            log_diag(&format!("cannot read token file {}: {e}", token_file.display()));
            std::process::exit(4);
        }
    };

    // ---- 3. 建立到主 App 的传输并握手 ----
    let transport_config = transport::TransportConfig {
        endpoint,
        timeout_ms: 10_000,
    };
    let bridge = match transport::create_transport(&transport_config) {
        Ok(bridge) => bridge,
        Err(e) => {
            log_diag(&format!("transport init failed: {e}"));
            std::process::exit(5);
        }
    };
    let mut session = HostSession::new(BridgeAdapter(bridge), token);
    if let Err(e) = session.handshake() {
        log_diag(&format!("app handshake failed: {e}"));
        std::process::exit(6);
    }

    // ---- 4. stdio 帧循环 ----
    let stdin = io::stdin();
    let mut reader = BufReader::new(stdin.lock());
    let stdout = io::stdout();
    let mut writer = BufWriter::new(stdout.lock());

    loop {
        let raw = match decode_frame(&mut reader) {
            Ok(Some(frame)) => frame,
            Ok(None) => break,
            Err(frame_err) => {
                log_diag(&format!("input frame error: {}", frame_err.code()));
                let fallback = build_error_frame("", "health", frame_err.code(), "invalid frame")
                    .unwrap_or_default();
                let _ = writer.write_all(&fallback);
                let _ = writer.flush();
                break;
            }
        };

        let framed_input = match protocol::encode_frame(&raw) {
            Ok(frame) => frame,
            Err(e) => {
                log_diag(&format!("failed to frame input: {}", e.code()));
                break;
            }
        };
        match session.process_extension_frame(&framed_input, &verified_origin) {
            Ok(response) => {
                if writer.write_all(&response).is_err() || writer.flush().is_err() {
                    log_diag("stdout write failed; closing");
                    break;
                }
            }
            Err(e) => {
                log_diag(&format!("request failed: {e}"));
                let error_frame = build_error_frame("", "health", &e.code, &e.message).unwrap_or_default();
                let _ = writer.write_all(&error_frame);
                let _ = writer.flush();
                if e.code == error_code::INTERNAL_ERROR || e.code == error_code::UNAUTHORIZED {
                    break;
                }
            }
        }
    }

    Ok(())
}
