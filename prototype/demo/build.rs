fn main() {
    // A deliberate probe: ordinary Cargo can see this file, but the package
    // action does not declare it, so an isolated build must fail.
    if std::env::var_os("CARGO_FEATURE_PROBE").is_some() {
        println!("cargo:rerun-if-changed=private.txt");
        std::fs::read_to_string("private.txt").expect("undeclared input was unavailable");
    }
    // Native Cargo can do the same work locally. The graph supplies a cached
    // artifact instead; this branch must consume its bytes without regenerating.
    let message = if let Some(path) = std::env::var_os("SIX_GENERATED_MESSAGE") {
        println!("cargo:rerun-if-changed={}", path.to_string_lossy());
        std::fs::read_to_string(path).expect("generated message")
    } else {
        println!("cargo:rerun-if-changed=src/message.txt");
        std::fs::read_to_string("src/message.txt")
            .expect("native message source")
            .to_uppercase()
    };
    println!("cargo:rerun-if-env-changed=SIX_GENERATED_MESSAGE");
    let output = std::path::PathBuf::from(std::env::var_os("OUT_DIR").unwrap());
    std::fs::write(output.join("message.txt"), message).expect("message output");
}
