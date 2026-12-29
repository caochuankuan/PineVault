//! PineVault Native Host 协议层库：帧编解码、HMAC 认证、origin 校验。
//!
//! 供 `pinevault-native-host` 二进制与集成测试复用；传输实现由 `transport.rs`
//! 提供（与本 crate 并行交付），不在此库内重复声明。

pub mod origin_check;
pub mod protocol;
