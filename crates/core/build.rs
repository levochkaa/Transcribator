// The private part (chatgpt-dictation) is a git-ignored symlink, src/private -> private/rust.
// It is compiled in when present, so the public build works without it.
fn main() {
    println!("cargo::rustc-check-cfg=cfg(transcribator_private)");
    println!("cargo::rerun-if-changed=src/private");
    if std::path::Path::new("src/private/mod.rs").exists() {
        println!("cargo::rustc-cfg=transcribator_private");
    }
}
