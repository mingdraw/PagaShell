use std::env;
use std::path::PathBuf;
use std::process::Command;

fn main() {
    if env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }
    // Compile the same snapshot/restore implementation as the GUI. Only the
    // privileged adapter build opens SCPreferences without a second prompt.
    let source = "../../macos/Runner/MacProxyPreferences.swift";
    println!("cargo:rerun-if-changed={source}");
    println!("cargo:rerun-if-changed=src/mac_proxy.swift");
    println!("cargo:rerun-if-changed=src/mac_bypass.swift");
    println!("cargo:rerun-if-changed=src/mac_client.swift");
    let out = PathBuf::from(env::var_os("OUT_DIR").unwrap());
    let target = env::var("TARGET").unwrap().replace("aarch64", "arm64");
    let target = target.replace("-apple-darwin", "-apple-macosx12.0");
    let object = out.join("MacProxyPreferences.o");
    let lookup = Command::new("xcrun")
        .args(["--find", "swiftc"])
        .output()
        .unwrap();
    assert!(lookup.status.success(), "macOS adapter requires swiftc");
    let swiftc = PathBuf::from(String::from_utf8(lookup.stdout).unwrap().trim());
    let libraries = swiftc.parent().unwrap().join("../lib/swift/macosx");
    let status = Command::new("xcrun")
        .args([
            "swiftc",
            "-parse-as-library",
            "-whole-module-optimization",
            "-O",
        ])
        .args(["-target", &target, "-D", "PAGASHELL_TUN_HELPER"])
        .arg("-module-cache-path")
        .arg(out.join("swift-modules"))
        .args([
            "-emit-object",
            source,
            "src/mac_proxy.swift",
            "src/mac_bypass.swift",
            "src/mac_client.swift",
            "-o",
        ])
        .arg(&object)
        .status()
        .expect("macOS adapter needs the Swift compiler");
    assert!(status.success(), "failed to compile macOS proxy settings");
    println!("cargo:rustc-link-arg={}", object.display());
    println!("cargo:rustc-link-search=native={}", libraries.display());
    println!("cargo:rustc-link-search=native=/usr/lib/swift");
    println!("cargo:rustc-link-arg=-Wl,-rpath,/usr/lib/swift");
}
