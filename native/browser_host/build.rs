use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-changed=mac/pv_mac_unlock.swift");
    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    let out_dir = PathBuf::from(env::var("OUT_DIR").unwrap());
    let obj = out_dir.join("pv_mac_unlock.o");
    let status = Command::new("swiftc")
        .arg("-c")
        .arg("-parse-as-library")
        .arg("-target")
        .arg("arm64-apple-macos11.0")
        .arg("-O")
        .arg("mac/pv_mac_unlock.swift")
        .arg("-o")
        .arg(&obj)
        .status()
        .expect("failed to run swiftc");
    assert!(status.success(), "swiftc failed to build pv_mac_unlock.swift");

    let dev_dir = Command::new("xcode-select")
        .arg("-p")
        .output()
        .ok()
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
        .unwrap_or_else(|| "/Applications/Xcode.app/Contents/Developer".to_string());
    let tc_swift_lib = format!("{dev_dir}/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/macosx");

    println!("cargo:rustc-link-arg={}", obj.display());
    println!("cargo:rustc-link-search=native=/usr/lib/swift");
    println!("cargo:rustc-link-search=native={tc_swift_lib}");
    for lib in [
        "swiftCompatibility50",
        "swiftCompatibility51",
        "swiftCompatibility56",
        "swiftCompatibilityConcurrency",
        "swiftCompatibilityDynamicReplacements",
    ] {
        println!("cargo:rustc-link-lib=static={lib}");
    }
    println!("cargo:rustc-link-lib=framework=LocalAuthentication");
    println!("cargo:rustc-link-lib=framework=Security");
    println!("cargo:rustc-link-lib=framework=Foundation");
    println!("cargo:rustc-link-lib=framework=CryptoKit");
    println!("cargo:rustc-link-lib=dylib=swiftCore");
    println!("cargo:rustc-link-lib=dylib=swiftFoundation");
}
