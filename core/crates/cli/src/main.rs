//! `cadence` — command-line front end to the Cadence core.
//!
//! Mostly a development and testing tool: it exercises the same library,
//! queue and downloader that the apps use.

use anyhow::{bail, Context, Result};
use cadence_db::Library;
use cadence_ingest::{Engine, Enqueued, Event, LibraryPaths, Step, YtDlp};
use cadence_model::*;
use clap::{Parser, Subcommand};
use std::io::Write;
use std::path::PathBuf;

#[derive(Parser)]
#[command(name = "cadence", version, about = "Personal offline music library")]
struct Cli {
    /// Library folder (database and audio files).
    #[arg(long, env = "CADENCE_LIBRARY", global = true)]
    library: Option<PathBuf>,

    /// yt-dlp executable to use.
    #[arg(long, env = "CADENCE_YT_DLP", default_value = "yt-dlp", global = true)]
    yt_dlp: PathBuf,

    /// JavaScript runtime for yt-dlp, e.g. `deno` or `deno:/path/to/deno`.
    #[arg(long, env = "CADENCE_JS_RUNTIME", global = true)]
    js_runtime: Option<String>,

    /// Borrow a signed-in session from this browser (safari, chrome, …).
    #[arg(long, env = "CADENCE_COOKIES_FROM_BROWSER", global = true)]
    cookies_from_browser: Option<String>,

    #[command(subcommand)]
    command: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// Queue one or more YouTube links and download them.
    Add {
        /// Video or playlist links.
        #[arg(required = true)]
        links: Vec<String>,
        /// For a video opened inside a playlist, take the whole playlist.
        #[arg(long)]
        playlist: bool,
        /// Only queue; do not start downloading.
        #[arg(long)]
        no_run: bool,
    },
    /// Copy music files, or whole folders of them, into the library.
    Import {
        /// Files or folders.
        #[arg(required = true)]
        paths: Vec<std::path::PathBuf>,
    },
    /// Copy songs out of the library, as they are kept: into a folder, or
    /// all of them into one zip when the destination ends in `.zip`.
    Export {
        /// A folder, or a `.zip` file to make.
        destination: PathBuf,
    },
    /// Work through the download queue.
    Run {
        /// Also wait for and run delayed retries.
        #[arg(long)]
        wait: bool,
    },
    /// Re-check followed playlists for new songs, then download them.
    Refresh,
    /// List songs.
    List {
        #[arg(long, value_enum, default_value = "added")]
        sort: Sort,
        #[arg(long, default_value_t = 50)]
        limit: i64,
    },
    /// Search songs by title, artist or album.
    Search { query: Vec<String> },
    /// List playlists, or the songs of one playlist.
    Playlists { name: Option<String> },
    /// Show the download queue.
    Jobs {
        /// Include finished jobs.
        #[arg(long)]
        all: bool,
    },
    /// Put failed downloads back in the queue.
    Retry,
    /// Library totals and estimated data saved.
    Stats,
    /// Check that the downloader is installed.
    Doctor,
}

#[derive(Clone, Copy, clap::ValueEnum)]
enum Sort {
    Added,
    Title,
    Artist,
    Album,
    Played,
    Top,
}

impl From<Sort> for TrackSort {
    fn from(s: Sort) -> Self {
        match s {
            Sort::Added => TrackSort::RecentlyAdded,
            Sort::Title => TrackSort::Title,
            Sort::Artist => TrackSort::Artist,
            Sort::Album => TrackSort::Album,
            Sort::Played => TrackSort::RecentlyPlayed,
            Sort::Top => TrackSort::MostPlayed,
        }
    }
}

fn default_library_dir() -> Result<PathBuf> {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .context("HOME is not set; pass --library")?;
    Ok(if cfg!(target_os = "macos") {
        home.join("Library/Application Support/Cadence")
    } else {
        home.join(".local/share/cadence")
    })
}

fn human_bytes(bytes: i64) -> String {
    const UNITS: [&str; 4] = ["B", "KB", "MB", "GB"];
    let mut value = bytes as f64;
    let mut unit = 0;
    while value >= 1024.0 && unit < UNITS.len() - 1 {
        value /= 1024.0;
        unit += 1;
    }
    if unit == 0 {
        format!("{bytes} B")
    } else {
        format!("{value:.1} {}", UNITS[unit])
    }
}

fn human_duration(ms: i64) -> String {
    let secs = ms / 1000;
    if secs >= 3600 {
        format!("{}:{:02}:{:02}", secs / 3600, (secs % 3600) / 60, secs % 60)
    } else {
        format!("{}:{:02}", secs / 60, secs % 60)
    }
}

fn print_tracks(tracks: &[Track]) {
    if tracks.is_empty() {
        println!("(nothing here yet)");
        return;
    }
    for t in tracks {
        let quality = match (t.bitrate_kbps, t.codec.as_str()) {
            (Some(kbps), codec) => format!("{codec} {kbps}k"),
            (None, codec) => codec.to_string(),
        };
        println!(
            "{:>7}  {} – {}{}  [{}, {}]",
            human_duration(t.duration_ms),
            t.artist,
            t.title,
            t.album
                .as_deref()
                .map(|a| format!("  ({a})"))
                .unwrap_or_default(),
            quality,
            human_bytes(t.file_bytes),
        );
    }
}

/// Run queued jobs, printing progress. Returns the number of failures.
fn run_queue(library: &mut Library, paths: &LibraryPaths, yt: &YtDlp, wait: bool) -> Result<usize> {
    let mut failures = 0;
    loop {
        let mut engine = Engine::new(library, paths, yt);
        let step = engine.run_next(&mut |event| match event {
            Event::Started(job) => {
                let what = job.title.clone().unwrap_or_else(|| job.provider_id.clone());
                eprint!(
                    "{} {what} …",
                    if job.kind == JobKind::Playlist {
                        "Reading playlist"
                    } else {
                        "Downloading"
                    }
                );
            }
            Event::Progress { progress, .. } => {
                let total = progress
                    .bytes_total
                    .map(human_bytes)
                    .unwrap_or_else(|| "?".into());
                eprint!("\r\x1b[K  {} / {total}", human_bytes(progress.bytes_done));
            }
        })?;
        eprint!("\r\x1b[K");
        let _ = std::io::stderr().flush();
        match step {
            Step::Idle { next_at: Some(at) } if wait => {
                let delay = (at - now_ms()).max(0) as u64;
                eprintln!("Waiting {}s before retrying…", delay / 1000);
                std::thread::sleep(std::time::Duration::from_millis(delay + 50));
            }
            Step::Idle { next_at } => {
                if next_at.is_some() {
                    eprintln!("Some downloads will be retried later; run `cadence run --wait` to wait for them.");
                }
                return Ok(failures);
            }
            Step::TrackAdded { track, .. } => {
                println!(
                    "+ {} – {}  [{}]",
                    track.artist,
                    track.title,
                    human_bytes(track.file_bytes)
                );
            }
            Step::TrackSkipped { job } => println!("= already in library: {}", job.provider_id),
            Step::PlaylistSynced {
                playlist, queued, ..
            } => {
                println!(
                    "* playlist \"{}\": {} songs, {} to download",
                    playlist.name,
                    playlist.track_count + playlist.pending_count,
                    queued
                );
            }
            Step::Failed {
                job,
                error,
                will_retry,
            } => {
                failures += 1;
                let what = job.title.unwrap_or(job.provider_id);
                println!(
                    "! {what}: {error}{}",
                    if will_retry { " (will retry)" } else { "" }
                );
            }
        }
    }
}

fn main() -> Result<()> {
    let cli = Cli::parse();
    let root = match cli.library {
        Some(dir) => dir,
        None => default_library_dir()?,
    };
    let paths = LibraryPaths::new(&root);
    let yt = YtDlp {
        program: cli.yt_dlp,
        js_runtime: cli.js_runtime,
        cookies_from_browser: cli.cookies_from_browser,
        extra_args: Vec::new(),
    };

    if let Cmd::Doctor = cli.command {
        println!("library: {}", root.display());
        match yt.version() {
            Ok(v) => println!("yt-dlp:  {v} ({})", yt.program.display()),
            Err(e) => bail!("yt-dlp is not usable: {e}\nInstall it from https://github.com/yt-dlp/yt-dlp or pass --yt-dlp"),
        }
        return Ok(());
    }

    std::fs::create_dir_all(&root).with_context(|| format!("cannot create {}", root.display()))?;
    let mut library =
        Library::open(paths.database()).context("cannot open the library database")?;

    match cli.command {
        Cmd::Doctor => unreachable!("handled above"),
        Cmd::Add {
            links,
            playlist,
            no_run,
        } => {
            let mut engine = Engine::new(&mut library, &paths, &yt);
            for link in &links {
                match engine.enqueue(link, playlist) {
                    Ok(Enqueued::Queued(job)) => {
                        println!("queued {} {}", job.kind.as_str(), job.provider_id)
                    }
                    Ok(Enqueued::AlreadyQueued(job)) => {
                        println!("already queued: {}", job.provider_id)
                    }
                    Ok(Enqueued::AlreadyInLibrary(t)) => {
                        println!("already in library: {} – {}", t.artist, t.title)
                    }
                    Err(e) => println!("skipped {link}: {e}"),
                }
            }
            if !no_run {
                start_queue(&mut library, &paths, &yt, false)?;
            }
        }
        Cmd::Import { paths: roots } => {
            let files = cadence_ingest::scan_for_music(&roots).files;
            if files.is_empty() {
                println!("no music files found");
            }
            let shared = std::sync::Mutex::new(library);
            let (mut added, mut already, mut other) = (0, 0, 0);
            for (i, file) in files.iter().enumerate() {
                let name = file
                    .file_name()
                    .map(|n| n.to_string_lossy())
                    .unwrap_or_default();
                match cadence_ingest::import_file(&shared, &paths, file) {
                    Ok(cadence_ingest::ImportOutcome::Added(t)) => {
                        added += 1;
                        println!(
                            "[{}/{}] added {} – {}",
                            i + 1,
                            files.len(),
                            t.artist,
                            t.title
                        );
                    }
                    Ok(cadence_ingest::ImportOutcome::AlreadyInLibrary(_)) => {
                        already += 1;
                        println!("[{}/{}] already in library: {name}", i + 1, files.len());
                    }
                    Ok(cadence_ingest::ImportOutcome::Unsupported(why))
                    | Ok(cadence_ingest::ImportOutcome::Failed(why)) => {
                        other += 1;
                        println!("[{}/{}] skipped {name}: {why}", i + 1, files.len());
                    }
                    Err(e) => return Err(e.into()),
                }
            }
            println!("{added} added, {already} already there, {other} skipped");
            return Ok(());
        }
        Cmd::Export { destination } => {
            let songs = library.tracks(TrackSort::Artist, 1_000_000, 0)?;
            let is_zip = destination
                .extension()
                .is_some_and(|e| e.eq_ignore_ascii_case("zip"));
            let mut done = 0;
            let mut missed = 0;
            if is_zip {
                let mut zip = cadence_ingest::ZipExport::create(&destination)?;
                for song in &songs {
                    match zip.add(&paths, song) {
                        Ok(_) => done += 1,
                        Err(e) => {
                            missed += 1;
                            println!("skipped {} – {}: {e}", song.artist, song.title);
                        }
                    }
                }
                zip.finish()?;
            } else {
                for song in &songs {
                    match cadence_ingest::export_file(&paths, song, &destination) {
                        Ok(_) => done += 1,
                        Err(e) => {
                            missed += 1;
                            println!("skipped {} – {}: {e}", song.artist, song.title);
                        }
                    }
                }
            }
            println!(
                "{done} song(s) exported to {}{}",
                destination.display(),
                if missed > 0 {
                    format!(", {missed} skipped")
                } else {
                    String::new()
                }
            );
        }
        Cmd::Run { wait } => start_queue(&mut library, &paths, &yt, wait)?,
        Cmd::Refresh => {
            let queued = Engine::new(&mut library, &paths, &yt).refresh_followed()?;
            println!("checking {queued} followed playlist(s)");
            start_queue(&mut library, &paths, &yt, false)?;
        }
        Cmd::List { sort, limit } => print_tracks(&library.tracks(sort.into(), limit, 0)?),
        Cmd::Search { query } => print_tracks(&library.search_tracks(&query.join(" "), 50)?),
        Cmd::Playlists { name: None } => {
            for p in library.playlists()? {
                let pending = if p.pending_count > 0 {
                    format!(" (+{} pending)", p.pending_count)
                } else {
                    String::new()
                };
                let followed = if p.followed { "  [followed]" } else { "" };
                println!("{}: {} songs{pending}{followed}", p.name, p.track_count);
            }
        }
        Cmd::Playlists { name: Some(name) } => {
            let wanted = name.to_lowercase();
            let playlist = library
                .playlists()?
                .into_iter()
                .find(|p| p.name.to_lowercase() == wanted)
                .with_context(|| format!("no playlist named \"{name}\""))?;
            print_tracks(&library.playlist_tracks(&playlist.id)?);
        }
        Cmd::Jobs { all } => {
            let jobs = library.jobs(!all, 200)?;
            if jobs.is_empty() {
                println!("(queue is empty)");
            }
            for j in jobs {
                println!(
                    "{:<8} {:<8} {}{}",
                    j.state.as_str(),
                    j.kind.as_str(),
                    j.title.unwrap_or(j.provider_id),
                    j.error.map(|e| format!("  — {e}")).unwrap_or_default(),
                );
            }
        }
        Cmd::Retry => {
            let failed: Vec<Job> = library
                .jobs(true, 1000)?
                .into_iter()
                .filter(|j| j.state == JobState::Failed)
                .collect();
            for job in &failed {
                library.retry_job(&job.id)?;
            }
            println!("re-queued {} download(s)", failed.len());
            start_queue(&mut library, &paths, &yt, false)?;
        }
        Cmd::Stats => {
            let s = library.stats()?;
            println!("songs:       {}", s.track_count);
            println!("playlists:   {}", s.playlist_count);
            println!("on disk:     {}", human_bytes(s.total_bytes));
            println!("total length: {}", human_duration(s.total_duration_ms));
            println!(
                "listened:    {} over {} plays",
                human_duration(s.total_ms_played),
                s.total_plays
            );
        }
    }
    Ok(())
}

fn start_queue(library: &mut Library, paths: &LibraryPaths, yt: &YtDlp, wait: bool) -> Result<()> {
    paths
        .prepare()
        .context("cannot prepare the library folder")?;
    library.requeue_interrupted_jobs()?;
    if library
        .jobs(true, 1)?
        .iter()
        .all(|j| j.state == JobState::Failed)
    {
        return Ok(()); // nothing queued
    }
    let failures = run_queue(library, paths, yt, wait)?;
    if failures > 0 {
        eprintln!("{failures} download(s) had problems; see `cadence jobs`.");
    }
    Ok(())
}
