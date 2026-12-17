//! Recognise the many shapes of YouTube links.

use url::Url;

/// What a shared link points at.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Link {
    Video {
        id: String,
    },
    Playlist {
        id: String,
    },
    /// A video opened from inside a playlist. Which one the user means
    /// depends on context; see [`crate::Engine::enqueue`].
    VideoInPlaylist {
        video_id: String,
        playlist_id: String,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum LinkError {
    #[error("that does not look like a link")]
    NotAUrl,
    #[error("only YouTube and YouTube Music links are supported")]
    UnsupportedSite,
    #[error("this YouTube link does not point at a video or playlist")]
    NoMedia,
}

fn is_video_id(s: &str) -> bool {
    s.len() == 11
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn is_playlist_id(s: &str) -> bool {
    (2..=64).contains(&s.len())
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

/// Auto-generated endless mixes ("radio"). They are different on every
/// visit, so they are never treated as a playlist to mirror.
fn is_mix(playlist_id: &str) -> bool {
    playlist_id.starts_with("RD") || playlist_id.starts_with("UL")
}

/// Pull the first link out of shared text. Share sheets often hand over
/// "Song title https://youtu.be/…" rather than a bare URL.
fn first_url(text: &str) -> Option<&str> {
    text.split_whitespace()
        .find(|w| w.starts_with("http://") || w.starts_with("https://"))
}

pub fn parse_link(input: &str) -> Result<Link, LinkError> {
    let input = input.trim();
    let candidate = first_url(input).unwrap_or(input);
    let with_scheme;
    let candidate = if candidate.contains("://") {
        candidate
    } else {
        with_scheme = format!("https://{candidate}");
        &with_scheme
    };
    let url = Url::parse(candidate).map_err(|_| LinkError::NotAUrl)?;
    let host = url
        .host_str()
        .ok_or(LinkError::NotAUrl)?
        .to_ascii_lowercase();
    let host = host.strip_prefix("www.").unwrap_or(&host);

    let query = |key: &str| -> Option<String> {
        url.query_pairs()
            .find(|(k, _)| k == key)
            .map(|(_, v)| v.into_owned())
    };
    let segments: Vec<&str> = url
        .path_segments()
        .map(|s| s.filter(|p| !p.is_empty()).collect())
        .unwrap_or_default();

    let video_id: Option<String> = match host {
        "youtu.be" => segments.first().map(|s| s.to_string()),
        "youtube.com" | "m.youtube.com" | "music.youtube.com" | "youtube-nocookie.com" => {
            match segments.as_slice() {
                ["watch"] => query("v"),
                ["shorts" | "embed" | "live" | "v", id, ..] => Some(id.to_string()),
                _ => None,
            }
        }
        _ => return Err(LinkError::UnsupportedSite),
    };
    let video_id = video_id.filter(|id| is_video_id(id));
    let playlist_id = query("list").filter(|id| is_playlist_id(id) && !is_mix(id));

    match (video_id, playlist_id) {
        (Some(video_id), Some(playlist_id)) => Ok(Link::VideoInPlaylist {
            video_id,
            playlist_id,
        }),
        (Some(id), None) => Ok(Link::Video { id }),
        (None, Some(id)) => Ok(Link::Playlist { id }),
        (None, None) => Err(LinkError::NoMedia),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const V: &str = "dQw4w9WgXcQ";
    const P: &str = "PLrAXtmErZgOeiKm4sgNOknGvNjby9efdf";

    fn video() -> Result<Link, LinkError> {
        Ok(Link::Video { id: V.into() })
    }

    #[test]
    fn video_links() {
        for url in [
            format!("https://www.youtube.com/watch?v={V}"),
            format!("https://youtube.com/watch?v={V}&t=42s"),
            format!("https://m.youtube.com/watch?feature=share&v={V}"),
            format!("https://music.youtube.com/watch?v={V}&si=abc"),
            format!("https://youtu.be/{V}"),
            format!("https://youtu.be/{V}?si=xyz"),
            format!("https://www.youtube.com/shorts/{V}"),
            format!("https://www.youtube.com/embed/{V}?autoplay=1"),
            format!("https://www.youtube.com/live/{V}"),
            format!("https://www.youtube-nocookie.com/embed/{V}"),
            format!("youtu.be/{V}"),
            format!("  HTTPS://WWW.YOUTUBE.COM/watch?v={V}  "),
            format!("Great song https://youtu.be/{V} listen!"),
        ] {
            assert_eq!(parse_link(&url), video(), "{url}");
        }
    }

    #[test]
    fn playlist_links() {
        for url in [
            format!("https://www.youtube.com/playlist?list={P}"),
            format!("https://music.youtube.com/playlist?list={P}&si=1"),
        ] {
            assert_eq!(
                parse_link(&url),
                Ok(Link::Playlist { id: P.into() }),
                "{url}"
            );
        }
        assert_eq!(
            parse_link(&format!(
                "https://www.youtube.com/watch?v={V}&list={P}&index=3"
            )),
            Ok(Link::VideoInPlaylist {
                video_id: V.into(),
                playlist_id: P.into()
            })
        );
        assert_eq!(
            parse_link(&format!("https://youtu.be/{V}?list={P}")),
            Ok(Link::VideoInPlaylist {
                video_id: V.into(),
                playlist_id: P.into()
            })
        );
    }

    #[test]
    fn mixes_are_treated_as_single_videos() {
        assert_eq!(
            parse_link(&format!("https://www.youtube.com/watch?v={V}&list=RD{V}")),
            video()
        );
        assert_eq!(
            parse_link(&format!("https://www.youtube.com/playlist?list=RD{V}")),
            Err(LinkError::NoMedia)
        );
    }

    #[test]
    fn rejects_everything_else() {
        assert_eq!(
            parse_link("https://example.com/watch?v=dQw4w9WgXcQ"),
            Err(LinkError::UnsupportedSite)
        );
        assert_eq!(
            parse_link("https://notyoutube.com.evil.test/watch?v=dQw4w9WgXcQ"),
            Err(LinkError::UnsupportedSite)
        );
        assert_eq!(
            parse_link("https://www.youtube.com/"),
            Err(LinkError::NoMedia)
        );
        assert_eq!(
            parse_link("https://www.youtube.com/@somechannel"),
            Err(LinkError::NoMedia)
        );
        assert_eq!(
            parse_link("https://www.youtube.com/watch?v=short"),
            Err(LinkError::NoMedia)
        );
        assert_eq!(
            parse_link("https://www.youtube.com/watch?v=dQw4w9WgXc%3B"),
            Err(LinkError::NoMedia),
            "ids with unexpected characters are refused"
        );
        assert_eq!(parse_link(""), Err(LinkError::NotAUrl));
        assert!(parse_link("just some words").is_err());
    }
}
