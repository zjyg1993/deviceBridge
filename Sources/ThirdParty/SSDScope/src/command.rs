use anyhow::{Context, Result, bail};
use std::{
    fs::File,
    io::{Read, Seek, SeekFrom, Write},
    process::{Command, Stdio},
    thread,
    time::{Duration, Instant},
};

pub struct Output {
    pub code: i32,
    pub stdout: Vec<u8>,
    pub stderr: String,
}
impl Output {
    pub fn text(&self) -> String {
        String::from_utf8_lossy(&self.stdout).into_owned()
    }
    pub fn success(self) -> Result<Self> {
        if self.code != 0 {
            bail!("{}\n{}\n(exit {})", self.text(), self.stderr, self.code)
        }
        Ok(self)
    }
}

/// Bounded private file-backed stdin; the child cannot block on a full stdin pipe.
pub fn run_input(
    executable: &str,
    args: &[&str],
    timeout: Duration,
    input: &[u8],
) -> Result<Output> {
    anyhow::ensure!(input.len() <= 32 * 1024, "Subprocess input too large");
    let mut file = tempfile::tempfile()?;
    file.write_all(input)?;
    file.seek(SeekFrom::Start(0))?;
    run_impl(executable, args, timeout, Some(file))
}

fn run_impl(
    executable: &str,
    args: &[&str],
    timeout: Duration,
    input: Option<File>,
) -> Result<Output> {
    let mut stdout = tempfile::tempfile()?;
    let mut stderr = tempfile::tempfile()?;
    let mut child = Command::new(executable)
        .args(args)
        .current_dir("/")
        .env("LC_ALL", "C")
        .env("LANG", "en_US.UTF-8")
        .stdin(input.map(Stdio::from).unwrap_or_else(Stdio::null))
        .stdout(stdout.try_clone()?)
        .stderr(stderr.try_clone()?)
        .spawn()
        .with_context(|| format!("Cannot launch {executable}"))?;
    let start = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) => {}
            Err(error) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(error.into());
            }
        }
        if start.elapsed() >= timeout {
            let _ = child.kill();
            let _ = child.wait();
            bail!("Timed out: {executable}");
        }
        thread::sleep(Duration::from_millis(100));
    };
    // cloned descriptors share offsets; explicitly rewind before reading.
    stdout.seek(SeekFrom::Start(0))?;
    stderr.seek(SeekFrom::Start(0))?;
    let mut output = Vec::new();
    stdout.take(64 * 1024 * 1024).read_to_end(&mut output)?;
    let mut errors = String::new();
    stderr.take(4 * 1024 * 1024).read_to_string(&mut errors)?;
    Ok(Output {
        code: status.code().unwrap_or(-1),
        stdout: output,
        stderr: errors,
    })
}

pub fn quick(executable: &str, args: &[&str]) -> Result<Output> {
    run_impl(executable, args, Duration::from_secs(40), None)
}
