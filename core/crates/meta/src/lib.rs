//! Metadata cleanup: turn what a video site calls a song into proper
//! artist / title / album fields.

pub mod lrc;

use regex::Regex;
use std::sync::LazyLock;

/// Metadata as reported by the source, before cleanup.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct RawMeta {
    /// The video title.
    pub title: String,
    /// The channel or uploader name.
    pub channel: Option<String>,
    /// Structured fields, present for proper music releases.
    pub artist: Option<String>,
    pub track: Option<String>,
    pub album: Option<String>,
    pub year: Option<i32>,
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct CleanMeta {
    pub title: String,
    pub artist: String,
    pub album: Option<String>,
    pub year: Option<i32>,
}

pub const UNKNOWN_ARTIST: &str = "Unknown Artist";

/// Bracketed chunks that describe the upload rather than the song.
static NOISE_BRACKET: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"(?ix)
        \s*[\(\[\{]\s*
        (?:
            (?:the\s+)?official(?:\s+(?:music|lyric|lyrics|hd|4k))*
                (?:\s+(?:video|audio|visuali[sz]er|mv|m/v|clip|version|trailer))?
          | (?:music|lyric|lyrics|video)\s+(?:video|clip)
          | lyrics? | with\s+lyrics | letra | audio(?:\s+only)? | video(?:\s+oficial)? | videoclip(?:\s+oficial)?
          | visuali[sz]er | m/?v | hd | hq | 4k | 8k | uhd | 1080p | 720p | 60\s*fps
          | (?:hd|hq|4k|high)\s+(?:audio|video|quality)
          | full\s+(?:audio|video|song) | explicit | clean | out\s+now | new | premiere
          | color\s+coded(?:\s+lyrics)? | (?:eng|english)\s+subs? | sub\.?\s+espa[nñ]ol
        )
        \s*[\)\]\}]",
    )
    .unwrap()
});

/// Trailing `| Official Video`-style suffixes.
static NOISE_SUFFIX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"(?ix)
        \s*[|\-–—:]\s*
        (?:the\s+)?(?:official\s+)?(?:music\s+|lyric\s+|lyrics\s+)?
        (?:video|audio|visuali[sz]er|mv|m/v|lyrics?)
        (?:\s+(?:hd|hq|4k))?\s*$",
    )
    .unwrap()
});

static SEPARATOR: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"\s+[-–—]\s+|\s*[–—]\s*").unwrap());
static SPACES: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\s{2,}").unwrap());
static CHANNEL_SUFFIX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)\s*(?:-\s*topic|vevo|official|\(official\)|music|records|tv)\s*$").unwrap()
});
static QUOTED: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r#"^(.+?)\s+["“]([^"”]+)["”]\s*(.*)$"#).unwrap());

fn tidy(s: &str) -> String {
    let s = SPACES.replace_all(s.trim(), " ");
    s.trim_matches(|c: char| c.is_whitespace() || matches!(c, '-' | '–' | '—' | '|' | ':'))
        .to_string()
}

fn non_empty(s: Option<&str>) -> Option<String> {
    s.map(tidy).filter(|s| !s.is_empty())
}

/// Remove upload noise from a title while keeping meaningful parentheticals
/// such as `(feat. X)`, `(Remix)`, `(Live)` or `(Remastered 2011)`.
pub fn strip_noise(title: &str) -> String {
    let mut out = NOISE_BRACKET.replace_all(title, "").into_owned();
    loop {
        let next = NOISE_SUFFIX.replace(&out, "").into_owned();
        if next == out {
            break;
        }
        out = next;
    }
    tidy(&out)
}

/// The artist name hidden in a channel name, e.g. `Some Band - Topic` or
/// `SomeBandVEVO`.
pub fn artist_from_channel(channel: &str) -> Option<String> {
    let mut name = channel.trim().to_string();
    if let Some(stripped) = name.strip_suffix(" - Topic") {
        return non_empty(Some(stripped));
    }
    let stripped = CHANNEL_SUFFIX.replace(&name, "").into_owned();
    if !stripped.trim().is_empty() {
        name = stripped;
    }
    non_empty(Some(&name))
}

/// Produce clean metadata. Structured fields win when present; otherwise the
/// title is parsed as `Artist - Title`, falling back to the channel name.
pub fn clean(raw: &RawMeta) -> CleanMeta {
    let album = non_empty(raw.album.as_deref());
    let channel_artist = raw.channel.as_deref().and_then(artist_from_channel);

    if let (Some(artist), Some(track)) = (
        non_empty(raw.artist.as_deref()),
        non_empty(raw.track.as_deref()),
    ) {
        return CleanMeta {
            title: track,
            artist,
            album,
            year: raw.year,
        };
    }

    let stripped = strip_noise(&raw.title);
    let (artist, title) = split_artist_title(&stripped)
        .map(|(a, t)| (Some(a), t))
        .unwrap_or((None, stripped.clone()));

    let artist = non_empty(raw.artist.as_deref())
        .or(artist)
        .or(channel_artist)
        .unwrap_or_else(|| UNKNOWN_ARTIST.to_string());
    let title = if title.is_empty() {
        tidy(&raw.title)
    } else {
        title
    };
    let title = if title.is_empty() {
        "Untitled".to_string()
    } else {
        title
    };

    CleanMeta {
        title,
        artist,
        album,
        year: raw.year,
    }
}

fn split_artist_title(s: &str) -> Option<(String, String)> {
    if let Some(m) = SEPARATOR.find(s) {
        let artist = tidy(&s[..m.start()]);
        let title = tidy(&s[m.end()..]);
        if !artist.is_empty() && !title.is_empty() {
            return Some((artist, title));
        }
    }
    // `Artist "Title" extra`
    if let Some(c) = QUOTED.captures(s) {
        let artist = tidy(&c[1]);
        let rest = tidy(&c[3]);
        let title = if rest.is_empty() {
            tidy(&c[2])
        } else {
            format!("{} {}", tidy(&c[2]), rest)
        };
        if !artist.is_empty() && !title.is_empty() {
            return Some((artist, title));
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn from_title(title: &str, channel: &str) -> (String, String) {
        let m = clean(&RawMeta {
            title: title.into(),
            channel: Some(channel.into()),
            ..Default::default()
        });
        (m.artist, m.title)
    }

    fn pair(a: &str, t: &str) -> (String, String) {
        (a.to_string(), t.to_string())
    }

    #[test]
    fn strips_upload_noise() {
        for (input, want) in [
            ("North Road (Official Video)", "North Road"),
            ("North Road [Official Music Video]", "North Road"),
            ("North Road (Official Audio) [4K]", "North Road"),
            ("North Road (Lyrics)", "North Road"),
            ("North Road (Official Lyric Video) (HD)", "North Road"),
            ("North Road | Official Video", "North Road"),
            ("North Road - Official Music Video", "North Road"),
            ("North Road (Visualizer)", "North Road"),
            ("North Road [MV]", "North Road"),
            ("  North   Road  ", "North Road"),
        ] {
            assert_eq!(strip_noise(input), want, "input: {input}");
        }
    }

    #[test]
    fn keeps_meaningful_parentheticals() {
        for input in [
            "North Road (feat. Ada Vale)",
            "North Road (Acoustic)",
            "North Road (Live at the Hall)",
            "North Road (Remastered 2011)",
            "North Road (Dusk Remix)",
            "North Road (Part 2)",
        ] {
            assert_eq!(strip_noise(input), input);
        }
        assert_eq!(
            strip_noise("North Road (feat. Ada Vale) (Official Video)"),
            "North Road (feat. Ada Vale)"
        );
    }

    #[test]
    fn splits_artist_and_title() {
        assert_eq!(
            from_title("The Lanterns - North Road (Official Video)", "LanternsVEVO"),
            pair("The Lanterns", "North Road")
        );
        assert_eq!(
            from_title("The Lanterns – North Road [Official Audio]", "x"),
            pair("The Lanterns", "North Road")
        );
        assert_eq!(
            from_title("The Lanterns — North Road (Dusk Remix)", "x"),
            pair("The Lanterns", "North Road (Dusk Remix)")
        );
        // Only the first separator splits; hyphenated words are left alone.
        assert_eq!(
            from_title("Semi-Tone - Day-Break - Live", "x"),
            pair("Semi-Tone", "Day-Break - Live")
        );
        assert_eq!(
            from_title("The Lanterns \"North Road\" (Official Video)", "x"),
            pair("The Lanterns", "North Road")
        );
    }

    #[test]
    fn falls_back_to_channel() {
        assert_eq!(
            from_title("North Road", "The Lanterns - Topic"),
            pair("The Lanterns", "North Road")
        );
        assert_eq!(
            from_title("North Road (Lyrics)", "LanternsVEVO"),
            pair("Lanterns", "North Road")
        );
        assert_eq!(
            from_title("North Road", "Music"),
            pair("Music", "North Road")
        );
        let m = clean(&RawMeta {
            title: "North Road".into(),
            ..Default::default()
        });
        assert_eq!(m.artist, UNKNOWN_ARTIST);
    }

    #[test]
    fn structured_fields_win() {
        let m = clean(&RawMeta {
            title: "The Lanterns - North Road (Official Video) [4K]".into(),
            channel: Some("Some Label".into()),
            artist: Some("The Lanterns, Ada Vale".into()),
            track: Some("North Road".into()),
            album: Some("  Map of Hours ".into()),
            year: Some(2019),
        });
        assert_eq!(
            m,
            CleanMeta {
                title: "North Road".into(),
                artist: "The Lanterns, Ada Vale".into(),
                album: Some("Map of Hours".into()),
                year: Some(2019),
            }
        );
    }

    #[test]
    fn never_returns_empty_fields() {
        let m = clean(&RawMeta {
            title: "(Official Video)".into(),
            ..Default::default()
        });
        assert!(!m.title.is_empty());
        assert!(!m.artist.is_empty());
        let m = clean(&RawMeta::default());
        assert_eq!(m.title, "Untitled");
    }
}
