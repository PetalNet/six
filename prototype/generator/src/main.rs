fn main() {
    let args: Vec<_> = std::env::args().collect();
    let source = std::fs::read_to_string(&args[1]).expect("declared template");
    std::fs::write(&args[2], source.to_uppercase()).expect("declared output");
}
