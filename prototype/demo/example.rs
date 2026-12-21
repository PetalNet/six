use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::process::Command;

fn main() {
    // Artifact snapshots are read-only data. Execute a private copy.
    fs::copy("six-demo", "/tmp/six-demo").unwrap();
    fs::set_permissions("/tmp/six-demo", fs::Permissions::from_mode(0o700)).unwrap();
    let run = Command::new("/tmp/six-demo").output().unwrap();
    assert!(run.status.success(), "demo exited with {}", run.status);
    let stdout = String::from_utf8(run.stdout).unwrap();
    let mut args = std::env::args().skip(1);
    let report = match args.next().as_deref() {
        Some("test") => {
            let source = fs::read_to_string("message.txt").unwrap();
            assert_eq!(
                stdout,
                format!("{}\n", source.trim().to_uppercase()),
                "unexpected demo output"
            );
            "ok: six-demo prints the uppercase message\n".to_string()
        }
        Some("docs") => {
            let example = stdout
                .lines()
                .map(|line| format!("    {line}\n"))
                .collect::<String>();
            format!(
                "# six-demo\n\nRun `six build runtime`, then run the printed six-demo artifact.\n\n\
                 The executable prints the message compiled into it:\n\n{example}"
            )
        }
        _ => panic!("expected test or docs"),
    };
    fs::write(args.next().unwrap(), report).unwrap();
}
