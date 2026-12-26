mod common;

use common::{TempDirGuard, default_daemon_options};
use nyaterminal_core::PeerClient;
use nyaterminal_crypto::NodeIdentity;
use nyaterminal_proto::{ConflictPolicy, NodeId, RpcOp};
use nyaterminald::start_daemon;
use std::time::Duration;

/// 7. Native File RPC: all 4 ConflictPolicy modes, cancel cleanup, symlinks, nearest parent,
/// and 512KB download + ReadFileRange.
#[tokio::test]
async fn test_07_file_rpc_conflict_policies_cancel_and_large_binary() {
    let tmp = TempDirGuard::new("files");
    let sock = tmp.path().join("nyaterminald.sock");
    let daemon = start_daemon(default_daemon_options(
        NodeIdentity::generate(),
        tmp.path().join("daemon"),
        sock.clone(),
        None,
        true,
    ))
    .await
    .unwrap();

    let (tx, _) = tokio::sync::mpsc::channel(64);
    let client = PeerClient::connect_local_unix(&sock, NodeId("local".into()), tx)
        .await
        .unwrap();

    let work = tmp.path().join("fsroot");
    std::fs::create_dir_all(work.join("subdir")).unwrap();
    let src1 = tmp.path().join("src1.txt");
    let src2 = tmp.path().join("src2.txt");
    std::fs::write(&src1, b"VERSION_ONE").unwrap();
    std::fs::write(&src2, b"VERSION_TWO").unwrap();
    let target = work.join("hello.txt");

    // 1. Initial upload
    let r1 = client
        .upload_file(&src1, target.to_string_lossy().into(), ConflictPolicy::Fail)
        .await
        .unwrap();
    assert_eq!(r1.bytes_written, 11);

    // 2. Fail policy rejects duplicate
    assert!(
        client
            .upload_file(&src2, target.to_string_lossy().into(), ConflictPolicy::Fail)
            .await
            .is_err()
    );

    // 3. Skip policy preserves original (and v4 StartUploadV2 short-circuits without streaming chunks)
    let r_skip = client
        .upload_file(&src2, target.to_string_lossy().into(), ConflictPolicy::Skip)
        .await
        .unwrap();
    assert!(r_skip.skipped);
    assert_eq!(std::fs::read(&target).unwrap(), b"VERSION_ONE");

    // 4. Rename policy creates `hello (1).txt`
    let r_ren = client
        .upload_file(
            &src2,
            target.to_string_lossy().into(),
            ConflictPolicy::Rename,
        )
        .await
        .unwrap();
    assert!(r_ren.final_path.ends_with("hello (1).txt"));
    assert_eq!(std::fs::read(&r_ren.final_path).unwrap(), b"VERSION_TWO");

    // 5. Overwrite replaces original
    let r_ov = client
        .upload_file(
            &src2,
            target.to_string_lossy().into(),
            ConflictPolicy::Overwrite,
        )
        .await
        .unwrap();
    assert!(!r_ov.skipped);
    assert_eq!(std::fs::read(&target).unwrap(), b"VERSION_TWO");

    // 6. Cancel mid-upload removes temporary `.part` file
    client
        .rpc(RpcOp::StartUpload {
            transfer_id: 9999,
            path: work.join("aborted.bin").to_string_lossy().into(),
            total_size: 1000,
            policy: ConflictPolicy::Overwrite,
        })
        .await
        .unwrap();
    client
        .rpc(RpcOp::CancelTransfer { transfer_id: 9999 })
        .await
        .unwrap();
    let listing = client
        .list_dir(work.to_string_lossy().into())
        .await
        .unwrap();
    assert!(listing.exists);
    assert!(
        !listing.entries.iter().any(|e| e.name.contains(".part.")),
        "cancelled upload must leave no .part temp file"
    );

    // 7. Missing nested path resolves to nearest existing parent
    let missing = client
        .list_dir(work.join("no/such/deep/file.rs").to_string_lossy().into())
        .await
        .unwrap();
    assert!(!missing.exists);
    assert_eq!(missing.resolved_path, work.to_string_lossy());

    // 8. 512KB binary download + ReadFileRange exact SHA-256 match
    let big_remote = work.join("blob512k.bin");
    let big_local = tmp.path().join("blob512k-dl.bin");
    let big_data: Vec<u8> = (0..(512 * 1024u32)).map(|i| (i % 253) as u8).collect();
    std::fs::write(&big_remote, &big_data).unwrap();
    let dl_n = client
        .download_file(big_remote.to_string_lossy().into(), &big_local)
        .await
        .unwrap();
    assert_eq!(dl_n, big_data.len() as u64);
    assert_eq!(std::fs::read(&big_local).unwrap(), big_data);

    let range = client
        .read_file_range(big_remote.to_string_lossy().into(), 4096, 512)
        .await
        .unwrap();
    assert_eq!(range.data, big_data[4096..4608]);
    assert!(!range.eof);

    daemon.shutdown();
}

/// Protocol v4 File RPC security & usability extensions:
/// - `CreateDir` creates empty & nested directories (idempotent on existing dir, rejects regular file)
/// - `ListDirV2` enforces `max_entries` and reports `truncated`
/// - `ReadFileRangeV2` with `confined_root` blocks `..` traversal, symlink escapes outside root,
///   and non-regular files (directories/FIFOs) while permitting legitimate reads inside root.
#[tokio::test]
async fn test_v4_create_dir_list_dir_truncation_and_confined_root_blocks_symlink_escape() {
    let tmp = TempDirGuard::new("files-v4");
    let sock = tmp.path().join("nyaterminald.sock");
    let daemon = start_daemon(default_daemon_options(
        NodeIdentity::generate(),
        tmp.path().join("daemon"),
        sock.clone(),
        None,
        true,
    ))
    .await
    .unwrap();

    let (tx, _) = tokio::sync::mpsc::channel(64);
    let client = PeerClient::connect_local_unix(&sock, NodeId("local".into()), tx)
        .await
        .unwrap();

    let root = tmp.path().join("confined-root");
    let outside = tmp.path().join("outside-secret.txt");
    std::fs::create_dir_all(&root).unwrap();
    std::fs::write(&outside, b"TOP_SECRET_OUTSIDE_ROOT").unwrap();

    // 1. CreateDir creates empty + nested folders and is idempotent
    let empty_dir = root.join("empty-folder");
    let nested_dir = root.join("a/b/c");
    client
        .create_dir(empty_dir.to_string_lossy().into())
        .await
        .unwrap();
    client
        .create_dir(nested_dir.to_string_lossy().into())
        .await
        .unwrap();
    client
        .create_dir(nested_dir.to_string_lossy().into())
        .await
        .unwrap(); // idempotent
    assert!(empty_dir.is_dir());
    assert!(nested_dir.is_dir());

    // CreateDir must reject overwriting an existing regular file
    let reg_file = root.join("notes.md");
    std::fs::write(&reg_file, b"# Hello Confined\n").unwrap();
    assert!(
        client
            .create_dir(reg_file.to_string_lossy().into())
            .await
            .is_err(),
        "CreateDir must fail when target path is an existing file"
    );

    // 2. ListDirV2 truncation flag
    let many_dir = root.join("many");
    std::fs::create_dir_all(&many_dir).unwrap();
    for i in 0..12 {
        std::fs::write(many_dir.join(format!("item-{i:02}.txt")), b"x").unwrap();
    }
    let (res_trunc, truncated) = client
        .list_dir_v2(many_dir.to_string_lossy().into(), 5)
        .await
        .unwrap();
    assert!(res_trunc.exists);
    assert_eq!(res_trunc.entries.len(), 5);
    assert!(
        truncated,
        "ListDirV2 must report truncated=true when entries exceed max_entries"
    );

    let (res_full, not_truncated) = client
        .list_dir_v2(many_dir.to_string_lossy().into(), 50)
        .await
        .unwrap();
    assert_eq!(res_full.entries.len(), 12);
    assert!(
        !not_truncated,
        "ListDirV2 must report truncated=false when all entries fit"
    );

    // 3. ReadFileRangeV2 confined_root enforcement
    let root_str = root.to_string_lossy().to_string();

    // Legitimate file inside confined_root succeeds
    let ok_read = client
        .read_file_range_v2(
            reg_file.to_string_lossy().into(),
            0,
            1024,
            Some(root_str.clone()),
        )
        .await
        .unwrap();
    assert_eq!(ok_read.data, b"# Hello Confined\n");

    // Direct `..` traversal escaping confined_root MUST be rejected
    let traversal_path = format!("{}/../outside-secret.txt", root.display());
    assert!(
        client
            .read_file_range_v2(traversal_path, 0, 1024, Some(root_str.clone()))
            .await
            .is_err(),
        "ReadFileRangeV2 must reject .. traversal outside confined_root"
    );

    // Sibling-prefix directory (`confined-root-evil`) must NOT bypass component-wise confinement
    let sibling_dir = tmp.path().join("confined-root-evil");
    std::fs::create_dir_all(&sibling_dir).unwrap();
    let sibling_secret = sibling_dir.join("secret.txt");
    std::fs::write(&sibling_secret, b"SIBLING_PREFIX_SECRET").unwrap();
    assert!(
        client
            .read_file_range_v2(
                sibling_secret.to_string_lossy().into(),
                0,
                1024,
                Some(root_str.clone()),
            )
            .await
            .is_err(),
        "ReadFileRangeV2 must reject sibling-prefix directory outside confined_root"
    );

    // Symlink inside confined_root pointing outside MUST be rejected
    #[cfg(unix)]
    {
        let escape_link = root.join("evil-link.txt");
        std::os::unix::fs::symlink(&outside, &escape_link).unwrap();
        assert!(
            client
                .read_file_range_v2(
                    escape_link.to_string_lossy().into(),
                    0,
                    1024,
                    Some(root_str.clone()),
                )
                .await
                .is_err(),
            "ReadFileRangeV2 must block symlink escaping confined_root"
        );

        // Symlink inside confined_root pointing to another file INSIDE confined_root succeeds
        let safe_link = root.join("safe-link.md");
        std::os::unix::fs::symlink(&reg_file, &safe_link).unwrap();
        let safe_read = client
            .read_file_range_v2(
                safe_link.to_string_lossy().into(),
                0,
                1024,
                Some(root_str.clone()),
            )
            .await
            .unwrap();
        assert_eq!(safe_read.data, b"# Hello Confined\n");

        // Named pipe (FIFO) must be rejected immediately without blocking!
        let fifo_path = root.join("nonblock.fifo");
        let c_fifo = std::ffi::CString::new(fifo_path.to_str().unwrap()).unwrap();
        let mk = unsafe { libc::mkfifo(c_fifo.as_ptr(), 0o600) };
        assert_eq!(mk, 0, "mkfifo failed: {}", std::io::Error::last_os_error());
        let fifo_res = tokio::time::timeout(
            Duration::from_secs(2),
            client.read_file_range_v2(
                fifo_path.to_string_lossy().into(),
                0,
                64,
                Some(root_str.clone()),
            ),
        )
        .await
        .expect("reading FIFO must fail fast without blocking");
        assert!(fifo_res.is_err(), "reading FIFO must be rejected");
    }

    // Reading a directory as a file must be rejected
    assert!(
        client
            .read_file_range_v2(empty_dir.to_string_lossy().into(), 0, 64, Some(root_str),)
            .await
            .is_err(),
        "ReadFileRangeV2 must reject directories"
    );

    daemon.shutdown();
}
