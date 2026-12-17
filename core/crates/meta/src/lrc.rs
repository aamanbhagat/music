//! Time-synced lyrics in the LRC format:
//!
//! ```text
//! [ar:Artist]
//! [00:12.34]First line
//! [00:15.00][01:20.50]A line sung twice
//! ```

/// One line of lyrics and when it starts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LyricLine {
    pub time_ms: i64,
    pub text: String,
}

/// The timed lines of an LRC text, in order. Lines without a timestamp and
/// tags such as `[ar:…]` are left out; `[offset:±ms]` is applied.
pub fn parse_lrc(text: &str) -> Vec<LyricLine> {
    let mut offset_ms = 0i64;
    let mut lines = Vec::new();
    for raw in text.lines() {
        let mut rest = raw.trim();
        let mut times = Vec::new();
        while let Some(stripped) = rest.strip_prefix('[') {
            let Some(end) = stripped.find(']') else { break };
            let tag = &stripped[..end];
            if let Some(ms) = parse_time(tag) {
                times.push(ms);
            } else if let Some(value) = tag.strip_prefix("offset:") {
                offset_ms = value.trim().parse().unwrap_or(0);
            }
            rest = stripped[end + 1..].trim_start();
        }
        let text = rest.trim();
        for ms in times {
            lines.push(LyricLine {
                // A positive offset shows lyrics earlier.
                time_ms: (ms - offset_ms).max(0),
                text: text.to_string(),
            });
        }
    }
    lines.sort_by_key(|l| l.time_ms);
    lines
}

/// `mm:ss`, `mm:ss.xx` or `mm:ss.xxx` (also with `:` before the fraction).
fn parse_time(tag: &str) -> Option<i64> {
    let (minutes, rest) = tag.split_once(':')?;
    let minutes: i64 = minutes.trim().parse().ok()?;
    let (seconds, fraction) = match rest.find(['.', ':']) {
        Some(i) => (&rest[..i], &rest[i + 1..]),
        None => (rest, ""),
    };
    if seconds.is_empty() || !seconds.chars().all(|c| c.is_ascii_digit()) {
        return None;
    }
    if !fraction.chars().all(|c| c.is_ascii_digit()) || fraction.len() > 3 {
        return None;
    }
    let seconds: i64 = seconds.parse().ok()?;
    let fraction_ms = match fraction.len() {
        0 => 0,
        1 => fraction.parse::<i64>().ok()? * 100,
        2 => fraction.parse::<i64>().ok()? * 10,
        _ => fraction.parse::<i64>().ok()?,
    };
    Some(minutes * 60_000 + seconds * 1000 + fraction_ms)
}

/// The words without timestamps, for songs that only have synced lyrics.
pub fn plain_text(lines: &[LyricLine]) -> String {
    lines
        .iter()
        .map(|l| l.text.as_str())
        .collect::<Vec<_>>()
        .join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_lines_tags_and_repeats() {
        let text = "[ar:Someone]\n[ti:Song]\n[00:12.34]First line\n\
                    [00:15.00][01:20.5]Twice\n[00:18.123] Spaced  \nno time here\n[00:20]\n";
        let lines = parse_lrc(text);
        let got: Vec<(i64, &str)> = lines.iter().map(|l| (l.time_ms, l.text.as_str())).collect();
        assert_eq!(
            got,
            vec![
                (12_340, "First line"),
                (15_000, "Twice"),
                (18_123, "Spaced"),
                (20_000, ""),
                (80_500, "Twice"),
            ]
        );
    }

    #[test]
    fn applies_offset_and_rejects_bad_times() {
        let lines = parse_lrc("[offset:+500]\n[00:01.00]a\n[00:00.20]b\n[xx:10]c\n[1:2:3:4]d");
        assert_eq!(
            lines,
            vec![
                LyricLine {
                    time_ms: 0,
                    text: "b".into()
                },
                LyricLine {
                    time_ms: 500,
                    text: "a".into()
                },
            ]
        );
        assert_eq!(plain_text(&lines), "b\na");
    }

    #[test]
    fn empty_and_windows_line_endings() {
        assert!(parse_lrc("").is_empty());
        let lines = parse_lrc("[00:01.00]one\r\n[00:02.00]two\r\n");
        assert_eq!(lines[1].text, "two");
    }
}
