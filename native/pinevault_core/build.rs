//! Build script for the PineVault shared core.
//!
//! The public C header is hand-maintained in `include/pinevault_core.h` and
//! kept in lock-step with the exports in `src/ffi.rs`. This script verifies the
//! header is present and copies it to `OUT_DIR` so downstream build scripts can
//! locate it without reaching into the source tree.

use std::fs;
use std::path::Path;

fn main() {
    let header = Path::new("include").join("pinevault_core.h");

    if !header.exists() {
        println!("cargo:warning=pinevault_core.h not found in include/");
    }

    if let Ok(out_dir) = std::env::var("OUT_DIR") {
        let _ = fs::copy(&header, Path::new(&out_dir).join("pinevault_core.h"));
    }

    println!("cargo:rerun-if-changed=include/pinevault_core.h");
    println!("cargo:rerun-if-changed=build.rs");
}
