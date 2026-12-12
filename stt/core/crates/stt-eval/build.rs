// The prebuilt ONNX Runtime references ___isPlatformVersionAtLeast from clang's runtime
// library, which rustc's link line leaves out. Find it in the active Xcode toolchain.
use std::process::Command;

fn main() {
    println!("cargo:rerun-if-env-changed=DEVELOPER_DIR");
    let parakeet = std::env::var_os("CARGO_FEATURE_PARAKEET").is_some();
    let macos = std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos");
    if !(parakeet && macos) {
        return;
    }
    let out = Command::new("xcrun")
        .args(["clang", "--print-resource-dir"])
        .output();
    let dir = match out {
        Ok(o) if o.status.success() => String::from_utf8_lossy(&o.stdout).trim().to_string(),
        _ => panic!("stt-eval: `xcrun clang --print-resource-dir` failed; is Xcode installed?"),
    };
    println!("cargo:rustc-link-arg={dir}/lib/darwin/libclang_rt.osx.a");
}
