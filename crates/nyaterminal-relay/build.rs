use std::path::PathBuf;

fn main() {
    println!("cargo:rerun-if-changed=../../web/dist/index.html");
    println!("cargo:rerun-if-changed=../../web/dist");

    let manifest_dir =
        PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR not set"));
    let web_dist = manifest_dir.join("../../web/dist");
    let index_html = web_dist.join("index.html");
    let profile = std::env::var("PROFILE").unwrap_or_default();

    let has_valid_index = std::fs::metadata(&index_html)
        .map(|m| m.is_file() && m.len() > 0)
        .unwrap_or(false);

    if !has_valid_index {
        if profile == "release" {
            panic!(
                "Release build of nyaterminal-relay requires built web UI at '{}'. \
                 Run `cd web && npm ci && npm run build` first.",
                index_html.display()
            );
        }
        let _ = std::fs::create_dir_all(&web_dist);
        println!(
            "cargo:warning=web/dist/index.html not found at {}; \
             embedded admin UI will return 404 until `cd web && npm run build` is executed.",
            index_html.display()
        );
    }
}
