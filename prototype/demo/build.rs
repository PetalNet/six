fn main() {
    // A deliberate probe: ordinary Cargo can see this file, but the package
    // action does not declare it, so an isolated build must fail.
    if std::env::var_os("CARGO_FEATURE_PROBE").is_some() {
        std::fs::read_to_string("private.txt").expect("undeclared input was unavailable");
    }
}
