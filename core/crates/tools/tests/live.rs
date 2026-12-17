//! Installs the real tools from GitHub. Needs internet, so it only runs
//! when asked: `CADENCE_LIVE_TOOLS=1 cargo test -p cadence-tools --test live`.

use cadence_tools::*;

#[test]
fn installs_the_real_tools_and_they_run() {
    if std::env::var_os("CADENCE_LIVE_TOOLS").is_none() {
        eprintln!("skipped: set CADENCE_LIVE_TOOLS=1 to download the real tools");
        return;
    }
    let home = tempfile::tempdir().unwrap();
    let tools = Toolbox::new(home.path());
    let mut last = None;
    let installed = tools
        .install_missing(&mut |p| {
            if last.as_ref() != Some(&(p.tool, p.step.clone())) {
                eprintln!("{:?} {:?}", p.tool, p.step);
                last = Some((p.tool, p.step));
            }
        })
        .unwrap();
    assert_eq!(installed, vec![Tool::YtDlp, Tool::Deno]);

    let ytdlp = tools.installed(Tool::YtDlp).expect("yt-dlp runs");
    let deno = tools.installed(Tool::Deno).expect("deno runs");
    eprintln!("yt-dlp {:?}, {:?}", ytdlp.version, deno.version);
    assert!(ytdlp.version.unwrap().starts_with("20"));
    assert!(deno.version.unwrap().starts_with("deno"));

    // Just installed, so there is nothing newer.
    assert!(!tools.is_outdated(Tool::YtDlp).unwrap());
    assert!(!tools.is_outdated(Tool::Deno).unwrap());
}
