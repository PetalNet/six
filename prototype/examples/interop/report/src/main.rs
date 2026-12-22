extern "C" {
    fn checksum(bytes: *const u8, length: usize) -> u32;
}

fn main() {
    let text = "built by Zig, called from Rust";
    println!("{text}: {:08x}", unsafe { checksum(text.as_ptr(), text.len()) });
}
