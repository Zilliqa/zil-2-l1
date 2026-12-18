//! Embeds the relayer's version, `git describe --tags --always --dirty`, as `RELAYER_GIT_VERSION`. A build without
//! the repository (a Docker build) takes it from the `GIT_VERSION` environment variable, else `unknown`.

use std::process::Command;

fn git(args: &[&str]) -> Option<String> {
    let output = Command::new("git").args(args).output().ok()?;
    let text = String::from_utf8(output.stdout).ok()?;
    (output.status.success() && !text.trim().is_empty()).then(|| text.trim().to_owned())
}

fn main() {
    println!("cargo:rerun-if-env-changed=GIT_VERSION");
    let version = match std::env::var("GIT_VERSION") {
        Ok(version) if !version.trim().is_empty() => version.trim().to_owned(),
        _ => {
            // rebuild when HEAD moves, a tag is added or the working tree's index changes
            if let Some(dir) = git(&["rev-parse", "--absolute-git-dir"]) {
                for path in ["HEAD", "index", "packed-refs", "refs/tags"] {
                    println!("cargo:rerun-if-changed={dir}/{path}");
                }
                if let Some(head) = git(&["symbolic-ref", "-q", "HEAD"]) {
                    println!("cargo:rerun-if-changed={dir}/{head}");
                }
            }
            git(&["describe", "--tags", "--always", "--dirty"]).unwrap_or_else(|| "unknown".into())
        }
    };
    println!("cargo:rustc-env=RELAYER_GIT_VERSION={version}");
}
