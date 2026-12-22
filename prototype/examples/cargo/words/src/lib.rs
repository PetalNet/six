pub fn sentence(greeting: &str, name: &str) -> String {
    let mut length = itoa::Buffer::new();
    format!("{greeting}, {name}! ({} letters)", length.format(name.len()))
}
