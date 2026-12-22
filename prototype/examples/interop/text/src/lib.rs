use std::{slice, thread};

/// Counts characters on a thread, so the caller's C library must suit Rust's.
#[no_mangle]
pub extern "C" fn count_characters(bytes: *const u8, length: usize) -> usize {
    let text = String::from_utf8_lossy(unsafe { slice::from_raw_parts(bytes, length) }).into_owned();
    thread::spawn(move || text.chars().count()).join().unwrap()
}
