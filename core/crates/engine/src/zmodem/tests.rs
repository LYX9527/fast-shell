use super::*;
use std::fs;
use std::path::PathBuf;
use std::sync::atomic::{AtomicUsize, Ordering};

fn make_temp_dir(tag: &str) -> PathBuf {
    static SEQ: AtomicUsize = AtomicUsize::new(1);
    let dir = std::env::temp_dir().join(format!(
        "fastshell-zmodem-test-{tag}-{}-{}",
        std::process::id(),
        SEQ.fetch_add(1, Ordering::Relaxed)
    ));
    fs::create_dir_all(&dir).unwrap();
    dir
}

#[test]
fn crc16_and_crc32_match_lrzsz_reference_vectors() {
    // Real `lrzsz` `rz` ZRINIT header: `**\x18B0100000023be50`
    assert_eq!(crc16_xmodem(&[0x01, 0x00, 0x00, 0x00, 0x23]), 0xbe50);
    // Real `lrzsz` `sz` ZRQINIT header: `**\x18B00000000000000`
    assert_eq!(crc16_xmodem(&[0x00, 0x00, 0x00, 0x00, 0x00]), 0x0000);
    // IEEE 802.3 standard check value
    assert_eq!(crc32_zmodem(b"123456789"), 0xCBF4_3926);
}

#[test]
fn detector_catches_zrqinit_and_zrinit_across_split_pty_chunks() {
    let mut detector = ZmodemDetector::new();
    let sz_stream = b"rz\r**\x18B00000000000000\r\x8a";
    assert_eq!(detector.feed(&sz_stream[..4]), None);
    let det = detector.feed(&sz_stream[4..]).expect("should detect ZRQINIT");
    assert_eq!(det.direction, ZmodemDirection::Download);
    assert_eq!(det.prefix_len, 0); // '**' began in first chunk

    // Single-chunk with prefix text before `**`
    let rz_stream = b"rz waiting to receive.**\x18B0100000023be50\r\x8a\x11";
    let det2 = detector.feed(rz_stream).expect("should detect ZRINIT");
    assert_eq!(det2.direction, ZmodemDirection::Upload);
    assert_eq!(det2.receiver_flags_zf0, 0x23);
    assert_eq!(&rz_stream[..det2.prefix_len], b"rz waiting to receive.");
}

#[test]
fn full_duplex_multi_file_send_and_receive_with_control_bytes_and_windowing() {
    let src_dir = make_temp_dir("src");
    let dst_dir = make_temp_dir("dst");

    // File 1: 40 KiB (> two 16 KiB ZCRCW windows!) containing every byte 0x00..=0xFF
    // including ZDLE (0x18), Ctrl+C (0x03), XON (0x11), XOFF (0x13), DEL (0x7F), and 0xFF!
    let file1_path = src_dir.join("binary-dump.bin");
    let file1_bytes: Vec<u8> = (0..40_965).map(|i| ((i * 7 + 13) & 0xff) as u8).collect();
    fs::write(&file1_path, &file1_bytes).unwrap();

    // File 2: Empty 0-byte file edge case
    let file2_path = src_dir.join("empty.txt");
    fs::write(&file2_path, b"").unwrap();

    // File 3: Small config file
    let file3_path = src_dir.join("nginx.conf");
    let file3_bytes = b"server {\n  listen 443 ssl;\n}\n";
    fs::write(&file3_path, file3_bytes).unwrap();

    let mut receiver = ZmodemSession::new_receive(dst_dir.clone(), true).unwrap();
    let rx_init = receiver.take_outgoing();

    // Detector recognizes receiver's initial ZRINIT
    let mut det = ZmodemDetector::new();
    let offer = det.feed(&rx_init).expect("ZRINIT detected");
    assert_eq!(offer.direction, ZmodemDirection::Upload);

    let mut sender = ZmodemSession::new_send(
        vec![file1_path, file2_path, file3_path],
        offer.receiver_flags_zf0,
    )
    .unwrap();

    // Pump bytes back and forth in deliberately tiny prime-sized 37-byte chunks
    // to stress-test incremental byte-boundary parsing!
    let mut to_rx = sender.take_outgoing();
    let mut rounds = 0usize;
    while (receiver.status() == ZmodemStatus::Running || sender.status() == ZmodemStatus::Running)
        && (!to_rx.is_empty())
    {
        rounds += 1;
        assert!(rounds < 500, "ZMODEM loopback did not converge");
        for slice in to_rx.chunks(37) {
            receiver.feed(slice);
        }
        let to_tx = receiver.take_outgoing();
        for slice in to_tx.chunks(29) {
            sender.feed(slice);
        }
        to_rx = sender.take_outgoing();
    }
    if !to_rx.is_empty() {
        receiver.feed(&to_rx);
    }

    assert_eq!(sender.status(), ZmodemStatus::Completed);
    assert_eq!(receiver.status(), ZmodemStatus::Completed);
    assert_eq!(receiver.progress().files_completed, 3);
    assert_eq!(fs::read(dst_dir.join("binary-dump.bin")).unwrap(), file1_bytes);
    assert_eq!(fs::read(dst_dir.join("empty.txt")).unwrap(), b"");
    assert_eq!(fs::read(dst_dir.join("nginx.conf")).unwrap(), file3_bytes);

    let _ = fs::remove_dir_all(&src_dir);
    let _ = fs::remove_dir_all(&dst_dir);
}

#[test]
fn receiver_sanitizes_path_traversal_and_recovers_from_corrupted_subpacket_via_zrpos() {
    let dst_dir = make_temp_dir("security");
    let mut rx = ZmodemSession::new_receive(dst_dir.clone(), false).unwrap();
    let _ = rx.take_outgoing();

    // Sender offers malicious `../../etc/passwd` filename
    let mut wire = Vec::new();
    ZmodemHeader::new(ZFILE, [0, 0, 0, ZCBIN]).encode_binary(true, &mut wire);
    encode_subpacket(b"../../etc/passwd\011 0 100644 0 1 11\0", ZCRCW, true, &mut wire);
    rx.feed(&wire);

    let reply = rx.take_outgoing();
    assert!(!reply.is_empty());

    // Send corrupted ZDATA packet (flip a payload byte after encoding CRC)
    let mut bad_data = Vec::new();
    ZmodemHeader::with_offset(ZDATA, 0).encode_binary(true, &mut bad_data);
    let before_sub = bad_data.len();
    encode_subpacket(b"hello world", ZCRCE, true, &mut bad_data);
    bad_data[before_sub + 2] ^= 0x01; // corrupt payload!
    rx.feed(&bad_data);

    // Receiver must reject bad CRC and emit ZRPOS(0), NOT write corrupted bytes!
    let recovery = rx.take_outgoing();
    let mut expected_zrpos = Vec::new();
    ZmodemHeader::with_offset(ZRPOS, 0).encode_hex(&mut expected_zrpos);
    assert_eq!(recovery, expected_zrpos);
    assert_eq!(rx.progress().file_bytes_done, 0);

    // Retransmit clean ZDATA(0) + ZEOF(11) + ZFIN
    let mut good = Vec::new();
    ZmodemHeader::with_offset(ZDATA, 0).encode_binary(true, &mut good);
    encode_subpacket(b"hello world", ZCRCE, true, &mut good);
    ZmodemHeader::with_offset(ZEOF, 11).encode_binary(true, &mut good);
    ZmodemHeader::new(ZFIN, [0; 4]).encode_hex(&mut good);
    rx.feed(&good);

    assert_eq!(rx.status(), ZmodemStatus::Completed);
    // Must have been confined inside `dst_dir/passwd`, NEVER escaping via `../`!
    assert_eq!(fs::read(dst_dir.join("passwd")).unwrap(), b"hello world");

    let _ = fs::remove_dir_all(&dst_dir);
}
