fn main() {
    // Declaring the app's commands makes each one need an explicit permission,
    // granted per window in capabilities/: the audience window can only ask for
    // what it needs to show a deck, not compile, convert or read files.
    tauri_build::try_build(tauri_build::Attributes::new().app_manifest(
        tauri_build::AppManifest::new().commands(&[
            "pick_file",
            "file_exists",
            "allow_deck",
            "read_text",
            "compile_tex",
            "latex_engine",
            "convert_office",
            "office_engine",
            "pptx_notes",
            "show_audience",
            "hide_audience",
            "toggle_audience_fullscreen",
            "quit_app",
        ]),
    ))
    .expect("failed to run tauri-build");
}
