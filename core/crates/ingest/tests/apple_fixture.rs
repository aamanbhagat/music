//! Keeps the audio file the Apple-side tests decode in step with the
//! repackager: it must be exactly what the current code produces.
//!
//! Regenerate with `CADENCE_UPDATE_FIXTURES=1 cargo test -p cadence-ingest --test apple_fixture`.

use std::path::PathBuf;

#[test]
fn swift_test_fixture_matches_the_repackager() {
    let root = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let source = root.join("tests/fixtures/tone.webm");
    let fixture = root.join("../../../apple/CadenceKit/Tests/CadenceKitTests/Fixtures/tone.caf");

    let dir = tempfile::tempdir().unwrap();
    let fresh = dir.path().join("tone.caf");
    let info = cadence_media::remux_webm_to_caf(&source, &fresh).unwrap();
    // The Swift test asserts these same numbers against the system decoder.
    assert_eq!(info.channels, 2);
    assert_eq!(info.duration_ms, 500);
    let produced = std::fs::read(&fresh).unwrap();

    if std::env::var_os("CADENCE_UPDATE_FIXTURES").is_some() {
        std::fs::create_dir_all(fixture.parent().unwrap()).unwrap();
        std::fs::write(&fixture, &produced).unwrap();
    }
    let committed = std::fs::read(&fixture).expect("fixture missing; see the note at the top");
    assert!(
        committed == produced,
        "tone.caf is out of date; see the note at the top of this file"
    );
}
