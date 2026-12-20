fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-env-changed=CARGO_PKG_VERSION");

    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() != Ok("macos") {
        return;
    }

    let version = std::env::var("CARGO_PKG_VERSION").unwrap_or_else(|_| "0.0.0".to_string());
    let out_dir = std::path::PathBuf::from(
        std::env::var("OUT_DIR").expect("OUT_DIR must be set by Cargo"),
    );
    let plist_path = out_dir.join("Info.plist");

    // Embed a standard Info.plist into the Mach-O __TEXT,__info_plist section so macOS TCC,
    // codesign, and launchd recognize the standalone nyaterminald binary with a stable bundle
    // identifier without needing a wrapper .app bundle.
    let plist = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>NyaTerminal Daemon</string>
    <key>CFBundleExecutable</key>
    <string>nyaterminald</string>
    <key>CFBundleIdentifier</key>
    <string>moe.lyn.nyaterminald</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>nyaterminald</string>
    <key>CFBundleShortVersionString</key>
    <string>{version}</string>
    <key>CFBundleVersion</key>
    <string>{version}</string>
    <key>NSDesktopFolderUsageDescription</key>
    <string>NyaTerminal Daemon runs local terminal sessions and accesses Desktop when requested by your shell.</string>
    <key>NSDocumentsFolderUsageDescription</key>
    <string>NyaTerminal Daemon runs local terminal sessions and accesses Documents when requested by your shell.</string>
    <key>NSDownloadsFolderUsageDescription</key>
    <string>NyaTerminal Daemon runs local terminal sessions and accesses Downloads when requested by your shell.</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>Allows NyaTerminal clients on your local network to connect directly to nyaterminald.</string>
</dict>
</plist>
"#
    );

    std::fs::write(&plist_path, plist).expect("failed to write embedded macOS Info.plist");
    println!(
        "cargo:rustc-link-arg-bin=nyaterminald=-Wl,-sectcreate,__TEXT,__info_plist,{}",
        plist_path.display()
    );
}
