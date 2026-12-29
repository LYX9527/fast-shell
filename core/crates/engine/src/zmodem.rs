//! Pure-Rust ZMODEM (`rz` / `sz`) stream detector and bidirectional frame engine.
//!
//! Supports:
//! - Sliding-window stream detection of remote `sz` (`ZRQINIT`, `**\x18B00...`) and remote `rz`
//!   (`ZRINIT`, `**\x18B01...`) across arbitrary PTY / SSH chunk boundaries.
//! - `ZHEX` (CRC-16/XMODEM), `ZBIN` (CRC-16/XMODEM), and `ZBIN32` (CRC-32 IEEE 802.3) headers
//!   and data subpackets (`ZCRCE`, `ZCRCG`, `ZCRCQ`, `ZCRCW`) with PTY-safe `ZDLE` control-byte escaping.
//! - Multi-file receive (`rz` downloading from remote `sz`) with path-traversal sanitization,
//!   atomic staging, and `ZRPOS` CRC-error recovery.
//! - Multi-file windowed streaming send (`sz` uploading to remote `rz`) paced by `16 KiB` `ZCRCW`
//!   windows so arbitrarily large files transfer with ~20 KiB constant memory footprint.

use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

pub const ZPAD: u8 = b'*';
pub const ZDLE: u8 = 0x18;
pub const ZDLEE: u8 = 0x58;
pub const ZBIN: u8 = b'A';
pub const ZHEX: u8 = b'B';
pub const ZBIN32: u8 = b'C';

pub const ZRQINIT: u8 = 0;
pub const ZRINIT: u8 = 1;
pub const ZSINIT: u8 = 2;
pub const ZACK: u8 = 3;
pub const ZFILE: u8 = 4;
pub const ZSKIP: u8 = 5;
pub const ZNAK: u8 = 6;
pub const ZABORT: u8 = 7;
pub const ZFIN: u8 = 8;
pub const ZRPOS: u8 = 9;
pub const ZDATA: u8 = 10;
pub const ZEOF: u8 = 11;
pub const ZFERR: u8 = 12;

pub const ZCRCE: u8 = b'h';
pub const ZCRCG: u8 = b'i';
pub const ZCRCQ: u8 = b'j';
pub const ZCRCW: u8 = b'k';
pub const ZRUB0: u8 = b'l';
pub const ZRUB1: u8 = b'm';

pub const CANFDX: u8 = 0x01;
pub const CANOVIO: u8 = 0x02;
pub const CANFC32: u8 = 0x20;
pub const ZCBIN: u8 = 0x01;

const XON: u8 = 0x11;
const XOFF: u8 = 0x13;
const SUBPACKET_CHUNK: usize = 1024;
const SEND_WINDOW_CHUNKS: usize = 16; // 16 KiB per ZCRCW->ZACK burst
const MAX_SUBPACKET_BYTES: usize = 64 * 1024;
const ABORT_SEQUENCE: &[u8; 18] = b"\x18\x18\x18\x18\x18\x18\x18\x18\x08\x08\x08\x08\x08\x08\x08\x08\r\n";

/// Returns the standard ZMODEM abort sequence (`8 x CAN + 8 x BS + CRLF`).
pub fn abort_sequence() -> &'static [u8] {
    ABORT_SEQUENCE
}

/// Computes CRC-16/XMODEM (polynomial `0x1021`, init `0x0000`, no final XOR).
pub fn crc16_xmodem(bytes: &[u8]) -> u16 {
    crc16_update(0, bytes)
}

fn crc16_update(mut crc: u16, bytes: &[u8]) -> u16 {
    for &byte in bytes {
        crc ^= u16::from(byte) << 8;
        for _ in 0..8 {
            if (crc & 0x8000) != 0 {
                crc = (crc << 1) ^ 0x1021;
            } else {
                crc <<= 1;
            }
        }
    }
    crc
}

/// Computes IEEE 802.3 CRC-32 (`0xEDB88320`, init `0xFFFFFFFF`, inverted output).
pub fn crc32_zmodem(bytes: &[u8]) -> u32 {
    !crc32_raw_update(0xFFFF_FFFF, bytes)
}

fn crc32_raw_update(mut crc: u32, bytes: &[u8]) -> u32 {
    for &byte in bytes {
        crc ^= u32::from(byte);
        for _ in 0..8 {
            if (crc & 1) != 0 {
                crc = (crc >> 1) ^ 0xEDB8_8320;
            } else {
                crc >>= 1;
            }
        }
    }
    crc
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ZmodemHeader {
    pub frame_type: u8,
    pub args: [u8; 4],
}

impl ZmodemHeader {
    pub const fn new(frame_type: u8, args: [u8; 4]) -> Self {
        Self { frame_type, args }
    }

    pub const fn with_offset(frame_type: u8, offset: u32) -> Self {
        Self {
            frame_type,
            args: offset.to_le_bytes(),
        }
    }

    pub const fn offset(self) -> u32 {
        u32::from_le_bytes(self.args)
    }

    pub const fn zf0(self) -> u8 {
        self.args[3]
    }

    /// Encodes a `ZHEX` frame (`**\x18B<14-hex>\r\n[\x11]`).
    pub fn encode_hex(self, out: &mut Vec<u8>) {
        const HEX: &[u8; 16] = b"0123456789abcdef";
        let raw = [
            self.frame_type,
            self.args[0],
            self.args[1],
            self.args[2],
            self.args[3],
        ];
        let crc = crc16_xmodem(&raw).to_be_bytes();
        out.extend_from_slice(&[ZPAD, ZPAD, ZDLE, ZHEX]);
        for &b in raw.iter().chain(crc.iter()) {
            out.push(HEX[(b >> 4) as usize]);
            out.push(HEX[(b & 0x0f) as usize]);
        }
        out.extend_from_slice(b"\r\n");
        if self.frame_type != ZFIN && self.frame_type != ZACK {
            out.push(XON);
        }
    }

    /// Encodes a `ZBIN` (CRC-16) or `ZBIN32` (CRC-32) binary header.
    pub fn encode_binary(self, use_crc32: bool, out: &mut Vec<u8>) {
        let raw = [
            self.frame_type,
            self.args[0],
            self.args[1],
            self.args[2],
            self.args[3],
        ];
        out.push(ZPAD);
        out.push(ZDLE);
        if use_crc32 {
            out.push(ZBIN32);
            let crc = crc32_zmodem(&raw).to_le_bytes();
            zdle_encode_slice(&raw, out);
            zdle_encode_slice(&crc, out);
        } else {
            out.push(ZBIN);
            let crc = crc16_xmodem(&raw).to_be_bytes();
            zdle_encode_slice(&raw, out);
            zdle_encode_slice(&crc, out);
        }
    }
}

/// Escapes all ASCII/C1 control characters (`0x00..=0x1f`, `0x80..=0x9f`), `ZDLE`, `0x7f`,
/// and `0xff` so PTY line disciplines (`ISIG`, `IXON`, `ICRNL`) never corrupt binary payloads.
pub fn zdle_encode_byte(byte: u8, out: &mut Vec<u8>) {
    match byte {
        0x7f => {
            out.push(ZDLE);
            out.push(ZRUB0);
        }
        0xff => {
            out.push(ZDLE);
            out.push(ZRUB1);
        }
        b if (b & 0x60) == 0 || b == ZDLE => {
            out.push(ZDLE);
            out.push(b ^ 0x40);
        }
        b => out.push(b),
    }
}

pub fn zdle_encode_slice(bytes: &[u8], out: &mut Vec<u8>) {
    for &b in bytes {
        zdle_encode_byte(b, out);
    }
}

pub fn encode_subpacket(data: &[u8], frame_end: u8, use_crc32: bool, out: &mut Vec<u8>) {
    zdle_encode_slice(data, out);
    out.push(ZDLE);
    out.push(frame_end);
    if use_crc32 {
        let mut crc = crc32_raw_update(0xFFFF_FFFF, data);
        crc = !crc32_raw_update(crc, &[frame_end]);
        zdle_encode_slice(&crc.to_le_bytes(), out);
    } else {
        let mut crc = crc16_update(0, data);
        crc = crc16_update(crc, &[frame_end]);
        zdle_encode_slice(&crc.to_be_bytes(), out);
    }
    if frame_end == ZCRCW {
        out.push(XON);
    }
}

fn hex_nibble(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

fn decode_hex_14(hex_digits: &[u8; 14]) -> Option<ZmodemHeader> {
    let mut bytes = [0u8; 7];
    for (idx, slot) in bytes.iter_mut().enumerate() {
        let hi = hex_nibble(hex_digits[idx * 2])?;
        let lo = hex_nibble(hex_digits[idx * 2 + 1])?;
        *slot = (hi << 4) | lo;
    }
    let expected_crc = crc16_xmodem(&bytes[..5]);
    let actual_crc = u16::from_be_bytes([bytes[5], bytes[6]]);
    if expected_crc != actual_crc {
        return None;
    }
    Some(ZmodemHeader {
        frame_type: bytes[0],
        args: [bytes[1], bytes[2], bytes[3], bytes[4]],
    })
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ZmodemDirection {
    /// Remote launched `sz` (`ZRQINIT`): remote wants to send file(s) to local host.
    Download = 1,
    /// Remote launched `rz` (`ZRINIT`): remote is waiting to receive file(s) from local host.
    Upload = 2,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ZmodemDetection {
    pub direction: ZmodemDirection,
    pub receiver_flags_zf0: u8,
    /// Number of leading bytes in the current input slice BEFORE the `**\x18B` marker
    /// (safe to render on the terminal screen).
    pub prefix_len: usize,
}

/// Stateful sliding-window detector catching `**\x18B00...` (`ZRQINIT`) and `**\x18B01...` (`ZRINIT`)
/// across arbitrary PTY / SSH read chunk boundaries without false positives.
#[derive(Default)]
pub struct ZmodemDetector {
    state: DetectorState,
}

#[derive(Clone, Copy)]
enum DetectorState {
    Idle,
    OneStar { prefix_in_chunk: Option<usize> },
    TwoStars { prefix_in_chunk: Option<usize> },
    Zdle { prefix_in_chunk: Option<usize> },
    Hex {
        prefix_in_chunk: Option<usize>,
        digits: [u8; 14],
        len: usize,
    },
}

impl Default for DetectorState {
    fn default() -> Self {
        Self::Idle
    }
}

impl ZmodemDetector {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn reset(&mut self) {
        self.state = DetectorState::Idle;
    }

    pub fn feed(&mut self, chunk: &[u8]) -> Option<ZmodemDetection> {
        // Carry across chunk boundary means the `**` started in a previous chunk (`prefix_len = 0`).
        self.state = match self.state {
            DetectorState::Idle => DetectorState::Idle,
            DetectorState::OneStar { .. } => DetectorState::OneStar {
                prefix_in_chunk: None,
            },
            DetectorState::TwoStars { .. } => DetectorState::TwoStars {
                prefix_in_chunk: None,
            },
            DetectorState::Zdle { .. } => DetectorState::Zdle {
                prefix_in_chunk: None,
            },
            DetectorState::Hex { digits, len, .. } => DetectorState::Hex {
                prefix_in_chunk: None,
                digits,
                len,
            },
        };

        for (idx, &byte) in chunk.iter().enumerate() {
            match self.state {
                DetectorState::Idle => {
                    if byte == ZPAD {
                        self.state = DetectorState::OneStar {
                            prefix_in_chunk: Some(idx),
                        };
                    }
                }
                DetectorState::OneStar { prefix_in_chunk } => {
                    if byte == ZPAD {
                        self.state = DetectorState::TwoStars { prefix_in_chunk };
                    } else if byte == ZDLE {
                        // Tolerate single-ZPAD ZHEX if emitted, though standard ZHEX uses two ZPADs.
                        self.state = DetectorState::Zdle { prefix_in_chunk };
                    } else {
                        self.state = DetectorState::Idle;
                    }
                }
                DetectorState::TwoStars { prefix_in_chunk } => {
                    if byte == ZPAD {
                        // Additional '*' padding
                    } else if byte == ZDLE {
                        self.state = DetectorState::Zdle { prefix_in_chunk };
                    } else {
                        self.state = DetectorState::Idle;
                    }
                }
                DetectorState::Zdle { prefix_in_chunk } => {
                    if byte == ZHEX {
                        self.state = DetectorState::Hex {
                            prefix_in_chunk,
                            digits: [0; 14],
                            len: 0,
                        };
                    } else if byte == ZPAD {
                        self.state = DetectorState::OneStar {
                            prefix_in_chunk: Some(idx),
                        };
                    } else {
                        self.state = DetectorState::Idle;
                    }
                }
                DetectorState::Hex {
                    prefix_in_chunk,
                    mut digits,
                    mut len,
                } => {
                    if matches!(byte, XON | XOFF | 0x91 | 0x93) {
                        continue;
                    }
                    if hex_nibble(byte).is_some() {
                        digits[len] = byte;
                        len += 1;
                        if len == 14 {
                            self.state = DetectorState::Idle;
                            if let Some(hdr) = decode_hex_14(&digits) {
                                let prefix_len = prefix_in_chunk.unwrap_or(0);
                                if hdr.frame_type == ZRQINIT {
                                    return Some(ZmodemDetection {
                                        direction: ZmodemDirection::Download,
                                        receiver_flags_zf0: 0,
                                        prefix_len,
                                    });
                                } else if hdr.frame_type == ZRINIT {
                                    return Some(ZmodemDetection {
                                        direction: ZmodemDirection::Upload,
                                        receiver_flags_zf0: hdr.zf0(),
                                        prefix_len,
                                    });
                                }
                            }
                        } else {
                            self.state = DetectorState::Hex {
                                prefix_in_chunk,
                                digits,
                                len,
                            };
                        }
                    } else if byte == ZPAD {
                        self.state = DetectorState::OneStar {
                            prefix_in_chunk: Some(idx),
                        };
                    } else {
                        self.state = DetectorState::Idle;
                    }
                }
            }
        }
        None
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ZmodemStatus {
    Running = 0,
    Completed = 1,
    Aborted = 2,
    Failed = 3,
}

#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct ZmodemProgress {
    pub current_file: String,
    pub file_bytes_done: u64,
    pub file_bytes_total: u64,
    pub files_completed: u32,
    pub files_total: u32,
}

enum ParsedEvent {
    Header {
        header: ZmodemHeader,
        use_crc32: bool,
    },
    Subpacket {
        data: Vec<u8>,
        frame_end: u8,
        crc_valid: bool,
    },
    OverAndOut,
    Abort,
}

enum ParserMode {
    Header(HeaderScan),
    Subpacket {
        crc32: bool,
        escaped: bool,
        buf: Vec<u8>,
    },
    SubpacketCrc {
        crc32: bool,
        escaped: bool,
        frame_end: u8,
        data: Vec<u8>,
        crc_buf: [u8; 4],
        crc_len: usize,
    },
}

enum HeaderScan {
    Idle,
    SawO,
    SawPad,
    SawZdle,
    Hex {
        digits: [u8; 14],
        len: usize,
    },
    Bin {
        crc32: bool,
        escaped: bool,
        buf: [u8; 9],
        len: usize,
    },
}

struct StreamParser {
    mode: ParserMode,
    consecutive_can: u8,
    watch_over_and_out: bool,
}

impl Default for StreamParser {
    fn default() -> Self {
        Self {
            mode: ParserMode::Header(HeaderScan::Idle),
            consecutive_can: 0,
            watch_over_and_out: false,
        }
    }
}

fn decode_zdle_escaped(byte: u8) -> Option<u8> {
    match byte {
        ZRUB0 => Some(0x7f),
        ZRUB1 => Some(0xff),
        b if (b & 0x60) == 0x40 => Some(b ^ 0x40),
        _ => None,
    }
}

impl StreamParser {
    fn expect_subpacket(&mut self, crc32: bool) {
        self.mode = ParserMode::Subpacket {
            crc32,
            escaped: false,
            buf: Vec::with_capacity(SUBPACKET_CHUNK),
        };
    }

    fn expect_header(&mut self) {
        self.mode = ParserMode::Header(HeaderScan::Idle);
    }

    fn feed_byte(&mut self, byte: u8) -> Option<ParsedEvent> {
        if byte == ZDLE {
            self.consecutive_can = self.consecutive_can.saturating_add(1);
            if self.consecutive_can >= 5 {
                self.expect_header();
                return Some(ParsedEvent::Abort);
            }
        } else {
            self.consecutive_can = 0;
        }

        let current_mode = std::mem::replace(&mut self.mode, ParserMode::Header(HeaderScan::Idle));
        match current_mode {
            ParserMode::Header(scan) => self.step_header(scan, byte),
            ParserMode::Subpacket {
                crc32,
                escaped,
                mut buf,
            } => {
                if matches!(byte, XON | XOFF | 0x91 | 0x93) && !escaped {
                    self.mode = ParserMode::Subpacket {
                        crc32,
                        escaped,
                        buf,
                    };
                    return None;
                }
                if !escaped {
                    if byte == ZDLE {
                        self.mode = ParserMode::Subpacket {
                            crc32,
                            escaped: true,
                            buf,
                        };
                    } else if buf.len() < MAX_SUBPACKET_BYTES {
                        buf.push(byte);
                        self.mode = ParserMode::Subpacket {
                            crc32,
                            escaped: false,
                            buf,
                        };
                    } else {
                        self.expect_header();
                        return Some(ParsedEvent::Subpacket {
                            data: Vec::new(),
                            frame_end: ZCRCE,
                            crc_valid: false,
                        });
                    }
                    None
                } else if matches!(byte, ZCRCE | ZCRCG | ZCRCQ | ZCRCW) {
                    self.mode = ParserMode::SubpacketCrc {
                        crc32,
                        escaped: false,
                        frame_end: byte,
                        data: buf,
                        crc_buf: [0; 4],
                        crc_len: 0,
                    };
                    None
                } else if let Some(decoded) = decode_zdle_escaped(byte) {
                    if buf.len() < MAX_SUBPACKET_BYTES {
                        buf.push(decoded);
                        self.mode = ParserMode::Subpacket {
                            crc32,
                            escaped: false,
                            buf,
                        };
                        None
                    } else {
                        self.expect_header();
                        Some(ParsedEvent::Subpacket {
                            data: Vec::new(),
                            frame_end: ZCRCE,
                            crc_valid: false,
                        })
                    }
                } else {
                    self.expect_header();
                    Some(ParsedEvent::Subpacket {
                        data: Vec::new(),
                        frame_end: ZCRCE,
                        crc_valid: false,
                    })
                }
            }
            ParserMode::SubpacketCrc {
                crc32,
                escaped,
                frame_end,
                data,
                mut crc_buf,
                mut crc_len,
            } => {
                if matches!(byte, XON | XOFF | 0x91 | 0x93) && !escaped {
                    self.mode = ParserMode::SubpacketCrc {
                        crc32,
                        escaped,
                        frame_end,
                        data,
                        crc_buf,
                        crc_len,
                    };
                    return None;
                }
                let val = if !escaped {
                    if byte == ZDLE {
                        self.mode = ParserMode::SubpacketCrc {
                            crc32,
                            escaped: true,
                            frame_end,
                            data,
                            crc_buf,
                            crc_len,
                        };
                        return None;
                    }
                    byte
                } else if let Some(decoded) = decode_zdle_escaped(byte) {
                    decoded
                } else {
                    self.expect_header();
                    return Some(ParsedEvent::Subpacket {
                        data: Vec::new(),
                        frame_end,
                        crc_valid: false,
                    });
                };

                crc_buf[crc_len] = val;
                crc_len += 1;
                let needed = if crc32 { 4 } else { 2 };
                if crc_len < needed {
                    self.mode = ParserMode::SubpacketCrc {
                        crc32,
                        escaped: false,
                        frame_end,
                        data,
                        crc_buf,
                        crc_len,
                    };
                    return None;
                }

                let crc_valid = if crc32 {
                    let mut exp = crc32_raw_update(0xFFFF_FFFF, &data);
                    exp = !crc32_raw_update(exp, &[frame_end]);
                    u32::from_le_bytes(crc_buf) == exp
                } else {
                    let mut exp = crc16_update(0, &data);
                    exp = crc16_update(exp, &[frame_end]);
                    u16::from_be_bytes([crc_buf[0], crc_buf[1]]) == exp
                };

                if crc_valid && matches!(frame_end, ZCRCG | ZCRCQ) {
                    self.expect_subpacket(crc32);
                } else {
                    self.expect_header();
                }
                Some(ParsedEvent::Subpacket {
                    data,
                    frame_end,
                    crc_valid,
                })
            }
        }
    }

    fn step_header(&mut self, scan: HeaderScan, byte: u8) -> Option<ParsedEvent> {
        match scan {
            HeaderScan::Idle => {
                if byte == ZPAD {
                    self.mode = ParserMode::Header(HeaderScan::SawPad);
                } else if self.watch_over_and_out && byte == b'O' {
                    self.mode = ParserMode::Header(HeaderScan::SawO);
                }
                None
            }
            HeaderScan::SawO => {
                if byte == b'O' {
                    self.mode = ParserMode::Header(HeaderScan::Idle);
                    return Some(ParsedEvent::OverAndOut);
                } else if byte == ZPAD {
                    self.mode = ParserMode::Header(HeaderScan::SawPad);
                } else {
                    self.mode = ParserMode::Header(HeaderScan::Idle);
                }
                None
            }
            HeaderScan::SawPad => {
                if byte == ZPAD {
                    self.mode = ParserMode::Header(HeaderScan::SawPad);
                } else if byte == ZDLE {
                    self.mode = ParserMode::Header(HeaderScan::SawZdle);
                } else {
                    self.mode = ParserMode::Header(HeaderScan::Idle);
                }
                None
            }
            HeaderScan::SawZdle => {
                match byte {
                    ZHEX => {
                        self.mode = ParserMode::Header(HeaderScan::Hex {
                            digits: [0; 14],
                            len: 0,
                        });
                    }
                    ZBIN => {
                        self.mode = ParserMode::Header(HeaderScan::Bin {
                            crc32: false,
                            escaped: false,
                            buf: [0; 9],
                            len: 0,
                        });
                    }
                    ZBIN32 => {
                        self.mode = ParserMode::Header(HeaderScan::Bin {
                            crc32: true,
                            escaped: false,
                            buf: [0; 9],
                            len: 0,
                        });
                    }
                    ZPAD => {
                        self.mode = ParserMode::Header(HeaderScan::SawPad);
                    }
                    _ => {
                        self.mode = ParserMode::Header(HeaderScan::Idle);
                    }
                }
                None
            }
            HeaderScan::Hex {
                mut digits,
                mut len,
            } => {
                if matches!(byte, XON | XOFF | 0x91 | 0x93) {
                    self.mode = ParserMode::Header(HeaderScan::Hex { digits, len });
                    return None;
                }
                if hex_nibble(byte).is_some() {
                    digits[len] = byte;
                    len += 1;
                    if len == 14 {
                        self.mode = ParserMode::Header(HeaderScan::Idle);
                        if let Some(header) = decode_hex_14(&digits) {
                            return Some(ParsedEvent::Header {
                                header,
                                use_crc32: false,
                            });
                        }
                    } else {
                        self.mode = ParserMode::Header(HeaderScan::Hex { digits, len });
                    }
                } else if byte == ZPAD {
                    self.mode = ParserMode::Header(HeaderScan::SawPad);
                } else {
                    self.mode = ParserMode::Header(HeaderScan::Idle);
                }
                None
            }
            HeaderScan::Bin {
                crc32,
                escaped,
                mut buf,
                mut len,
            } => {
                if matches!(byte, XON | XOFF | 0x91 | 0x93) && !escaped {
                    self.mode = ParserMode::Header(HeaderScan::Bin {
                        crc32,
                        escaped,
                        buf,
                        len,
                    });
                    return None;
                }
                let val = if !escaped {
                    if byte == ZDLE {
                        self.mode = ParserMode::Header(HeaderScan::Bin {
                            crc32,
                            escaped: true,
                            buf,
                            len,
                        });
                        return None;
                    }
                    byte
                } else if let Some(decoded) = decode_zdle_escaped(byte) {
                    decoded
                } else {
                    self.mode = ParserMode::Header(HeaderScan::Idle);
                    return None;
                };

                buf[len] = val;
                len += 1;
                let needed = if crc32 { 9 } else { 7 };
                if len < needed {
                    self.mode = ParserMode::Header(HeaderScan::Bin {
                        crc32,
                        escaped: false,
                        buf,
                        len,
                    });
                    return None;
                }

                self.mode = ParserMode::Header(HeaderScan::Idle);
                let valid = if crc32 {
                    crc32_zmodem(&buf[..5])
                        == u32::from_le_bytes([buf[5], buf[6], buf[7], buf[8]])
                } else {
                    crc16_xmodem(&buf[..5]) == u16::from_be_bytes([buf[5], buf[6]])
                };
                if valid {
                    Some(ParsedEvent::Header {
                        header: ZmodemHeader {
                            frame_type: buf[0],
                            args: [buf[1], buf[2], buf[3], buf[4]],
                        },
                        use_crc32: crc32,
                    })
                } else {
                    None
                }
            }
        }
    }
}

enum Role {
    Receive(ReceiverState),
    Send(SenderState),
}

struct ActiveReceiveFile {
    display_name: String,
    final_path: PathBuf,
    temp_path: PathBuf,
    file: File,
    written: u64,
    expected_size: u64,
}

impl ActiveReceiveFile {
    fn cleanup_temp(&mut self) {
        let _ = fs::remove_file(&self.temp_path);
    }
}

#[derive(Clone, Copy, Eq, PartialEq)]
enum PendingSubpacketKind {
    None,
    Zsinit,
    Zfile,
    Zdata,
}

struct ReceiverState {
    save_dir: PathBuf,
    overwrite: bool,
    pending_subpacket: PendingSubpacketKind,
    active: Option<ActiveReceiveFile>,
    completed_paths: Vec<PathBuf>,
}

struct SendSource {
    path: PathBuf,
    name: String,
    size: u64,
    mtime_secs: u64,
}

struct SenderState {
    sources: Vec<SendSource>,
    index: usize,
    current_file: Option<File>,
    sent_zfile: bool,
    awaiting_zfin: bool,
    use_crc32: bool,
    offset: u64,
}

pub struct ZmodemSession {
    parser: StreamParser,
    role: Role,
    outgoing: Vec<u8>,
    status: ZmodemStatus,
    progress: ZmodemProgress,
    error_message: Option<String>,
}

impl Drop for ZmodemSession {
    fn drop(&mut self) {
        if let Role::Receive(rx) = &mut self.role {
            if let Some(mut active) = rx.active.take() {
                active.cleanup_temp();
            }
        }
    }
}

fn sanitize_remote_filename(raw: &str) -> Option<String> {
    let base = raw
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or(raw)
        .trim_matches(|c: char| c.is_control() || c == ' ');
    let cleaned: String = base
        .chars()
        .filter(|c| !c.is_control() && !matches!(c, '/' | '\\' | '\0'))
        .take(240)
        .collect();
    if cleaned.is_empty() || cleaned == "." || cleaned == ".." {
        None
    } else {
        Some(cleaned)
    }
}

fn parse_zfile_metadata(payload: &[u8]) -> Option<(String, u64, u32)> {
    let nul = payload.iter().position(|&b| b == 0)?;
    let raw_name = std::str::from_utf8(&payload[..nul]).ok()?;
    let name = sanitize_remote_filename(raw_name)?;
    let meta_bytes = payload.get(nul + 1..).unwrap_or_default();
    let meta_end = meta_bytes
        .iter()
        .position(|&b| b == 0)
        .unwrap_or(meta_bytes.len());
    let meta_str = std::str::from_utf8(&meta_bytes[..meta_end]).unwrap_or("");
    let mut fields = meta_str.split_whitespace();
    let size = fields
        .next()
        .and_then(|s| s.parse::<u64>().ok())
        .unwrap_or(0);
    let _mtime = fields.next();
    let _mode = fields.next();
    let _serial = fields.next();
    let files_remaining = fields
        .next()
        .and_then(|s| s.parse::<u32>().ok())
        .unwrap_or(1);
    Some((name, size, files_remaining))
}

fn unique_destination(dir: &Path, name: &str, overwrite: bool) -> PathBuf {
    let direct = dir.join(name);
    if overwrite || !direct.exists() {
        return direct;
    }
    let (stem, ext) = match name.rfind('.') {
        Some(dot) if dot > 0 && dot + 1 < name.len() => (&name[..dot], &name[dot..]),
        _ => (name, ""),
    };
    for idx in 1..=10_000u32 {
        let candidate = dir.join(format!("{stem} ({idx}){ext}"));
        if !candidate.exists() {
            return candidate;
        }
    }
    direct
}

impl ZmodemSession {
    /// Starts a ZMODEM receive (`rz`) session writing incoming files from remote `sz` into `save_dir`.
    /// Immediately queues the initial `ZRINIT` handshake frame in `take_outgoing()`.
    pub fn new_receive(save_dir: PathBuf, overwrite: bool) -> Result<Self, String> {
        if !save_dir.is_dir() {
            return Err(format!(
                "Destination directory '{}' does not exist",
                save_dir.display()
            ));
        }
        let mut outgoing = Vec::with_capacity(32);
        Self::queue_zrinit(&mut outgoing);
        Ok(Self {
            parser: StreamParser::default(),
            role: Role::Receive(ReceiverState {
                save_dir,
                overwrite,
                pending_subpacket: PendingSubpacketKind::None,
                active: None,
                completed_paths: Vec::new(),
            }),
            outgoing,
            status: ZmodemStatus::Running,
            progress: ZmodemProgress::default(),
            error_message: None,
        })
    }

    /// Starts a ZMODEM send (`sz`) session uploading `files` to a remote `rz`.
    /// `initial_receiver_zf0` is the `ZF0` capability byte from the detected `ZRINIT` frame
    /// (pass `CANFDX | CANOVIO | CANFC32` if already received, or `0` to probe with `ZRQINIT`).
    pub fn new_send(files: Vec<PathBuf>, initial_receiver_zf0: u8) -> Result<Self, String> {
        if files.is_empty() {
            return Err("At least one file is required for ZMODEM upload".into());
        }
        let mut sources = Vec::with_capacity(files.len());
        for path in files {
            let meta = fs::metadata(&path)
                .map_err(|e| format!("Cannot read '{}': {e}", path.display()))?;
            if !meta.is_file() {
                return Err(format!("'{}' is not a regular file", path.display()));
            }
            let raw_name = path
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_else(|| "upload.bin".into());
            let name = sanitize_remote_filename(&raw_name).unwrap_or_else(|| "upload.bin".into());
            let mtime_secs = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_secs())
                .unwrap_or(0);
            sources.push(SendSource {
                path,
                name,
                size: meta.len(),
                mtime_secs,
            });
        }

        let files_total = sources.len() as u32;
        let first_name = sources[0].name.clone();
        let first_size = sources[0].size;
        let use_crc32 = (initial_receiver_zf0 & CANFC32) != 0;

        let mut session = Self {
            parser: StreamParser::default(),
            role: Role::Send(SenderState {
                sources,
                index: 0,
                current_file: None,
                sent_zfile: false,
                awaiting_zfin: false,
                use_crc32,
                offset: 0,
            }),
            outgoing: Vec::with_capacity(256),
            status: ZmodemStatus::Running,
            progress: ZmodemProgress {
                current_file: first_name,
                file_bytes_done: 0,
                file_bytes_total: first_size,
                files_completed: 0,
                files_total,
            },
            error_message: None,
        };

        if initial_receiver_zf0 != 0 {
            session.send_current_zfile()?;
        } else {
            ZmodemHeader::new(ZRQINIT, [0; 4]).encode_hex(&mut session.outgoing);
        }
        Ok(session)
    }

    fn queue_zrinit(out: &mut Vec<u8>) {
        ZmodemHeader::new(ZRINIT, [0, 0, 0, CANFDX | CANOVIO | CANFC32]).encode_hex(out);
    }

    pub fn status(&self) -> ZmodemStatus {
        self.status
    }

    pub fn progress(&self) -> &ZmodemProgress {
        &self.progress
    }

    pub fn error_message(&self) -> Option<&str> {
        self.error_message.as_deref()
    }

    pub fn completed_files(&self) -> &[PathBuf] {
        match &self.role {
            Role::Receive(rx) => &rx.completed_paths,
            Role::Send(_) => &[],
        }
    }

    pub fn peek_outgoing(&self) -> &[u8] {
        &self.outgoing
    }

    /// Drains any queued outgoing ZMODEM wire bytes to write back to the PTY / SSH channel.
    pub fn take_outgoing(&mut self) -> Vec<u8> {
        std::mem::take(&mut self.outgoing)
    }

    /// Feeds incoming PTY / SSH output bytes into the ZMODEM state machine.
    pub fn feed(&mut self, bytes: &[u8]) -> ZmodemStatus {
        if self.status != ZmodemStatus::Running {
            return self.status;
        }
        for &byte in bytes {
            if let Some(event) = self.parser.feed_byte(byte) {
                self.handle_event(event);
                if self.status != ZmodemStatus::Running {
                    break;
                }
            }
        }
        self.status
    }

    fn fail(&mut self, reason: impl Into<String>) {
        self.error_message = Some(reason.into());
        self.outgoing.extend_from_slice(ABORT_SEQUENCE);
        if let Role::Receive(rx) = &mut self.role {
            if let Some(mut active) = rx.active.take() {
                active.cleanup_temp();
            }
        }
        self.status = ZmodemStatus::Failed;
    }

    fn handle_event(&mut self, event: ParsedEvent) {
        match event {
            ParsedEvent::Abort => {
                if let Role::Receive(rx) = &mut self.role {
                    if let Some(mut active) = rx.active.take() {
                        active.cleanup_temp();
                    }
                }
                self.status = ZmodemStatus::Aborted;
            }
            ParsedEvent::OverAndOut => {
                if matches!(&self.role, Role::Receive(rx) if rx.active.is_none()) {
                    self.status = ZmodemStatus::Completed;
                }
            }
            ParsedEvent::Header { header, use_crc32 } => match &self.role {
                Role::Receive(_) => self.handle_receive_header(header, use_crc32),
                Role::Send(_) => self.handle_send_header(header),
            },
            ParsedEvent::Subpacket {
                data,
                frame_end,
                crc_valid,
            } => {
                if matches!(&self.role, Role::Receive(_)) {
                    self.handle_receive_subpacket(data, frame_end, crc_valid);
                }
            }
        }
    }

    fn handle_receive_header(&mut self, header: ZmodemHeader, use_crc32: bool) {
        let Role::Receive(rx) = &mut self.role else {
            return;
        };
        rx.pending_subpacket = PendingSubpacketKind::None;
        match header.frame_type {
            ZRQINIT => {
                Self::queue_zrinit(&mut self.outgoing);
            }
            ZSINIT => {
                rx.pending_subpacket = PendingSubpacketKind::Zsinit;
                self.parser.expect_subpacket(use_crc32);
            }
            ZFILE => {
                rx.pending_subpacket = PendingSubpacketKind::Zfile;
                self.parser.expect_subpacket(use_crc32);
            }
            ZDATA => {
                let Some(active) = rx.active.as_ref() else {
                    ZmodemHeader::new(ZSKIP, [0; 4]).encode_hex(&mut self.outgoing);
                    return;
                };
                let offset = u64::from(header.offset());
                if offset != active.written {
                    if let Ok(pos) = u32::try_from(active.written) {
                        ZmodemHeader::with_offset(ZRPOS, pos).encode_hex(&mut self.outgoing);
                    }
                    return;
                }
                rx.pending_subpacket = PendingSubpacketKind::Zdata;
                self.parser.expect_subpacket(use_crc32);
            }
            ZEOF => {
                let Some(mut active) = rx.active.take() else {
                    Self::queue_zrinit(&mut self.outgoing);
                    return;
                };
                let offset = u64::from(header.offset());
                if offset != active.written {
                    let written = active.written;
                    rx.active = Some(active);
                    if let Ok(pos) = u32::try_from(written) {
                        ZmodemHeader::with_offset(ZRPOS, pos).encode_hex(&mut self.outgoing);
                    }
                    return;
                }
                if let Err(e) = active.file.flush().and_then(|()| active.file.sync_all()) {
                    active.cleanup_temp();
                    self.fail(format!("Failed to flush downloaded file: {e}"));
                    return;
                }
                drop(active.file);
                if let Err(e) = fs::rename(&active.temp_path, &active.final_path) {
                    let _ = fs::remove_file(&active.temp_path);
                    self.fail(format!("Failed to publish downloaded file: {e}"));
                    return;
                }
                rx.completed_paths.push(active.final_path);
                self.progress.files_completed += 1;
                if self.progress.files_total < self.progress.files_completed {
                    self.progress.files_total = self.progress.files_completed;
                }
                Self::queue_zrinit(&mut self.outgoing);
            }
            ZFIN => {
                if let Some(mut active) = rx.active.take() {
                    active.cleanup_temp();
                }
                ZmodemHeader::new(ZFIN, [0; 4]).encode_hex(&mut self.outgoing);
                self.parser.watch_over_and_out = true;
                self.status = ZmodemStatus::Completed;
            }
            ZABORT | ZFERR => {
                if let Some(mut active) = rx.active.take() {
                    active.cleanup_temp();
                }
                self.status = ZmodemStatus::Aborted;
            }
            _ => {}
        }
    }

    fn handle_receive_subpacket(&mut self, data: Vec<u8>, frame_end: u8, crc_valid: bool) {
        let Role::Receive(rx) = &mut self.role else {
            return;
        };
        match rx.pending_subpacket {
            PendingSubpacketKind::None => {}
            PendingSubpacketKind::Zsinit => {
                rx.pending_subpacket = PendingSubpacketKind::None;
                if crc_valid {
                    ZmodemHeader::new(ZACK, [0; 4]).encode_hex(&mut self.outgoing);
                } else {
                    ZmodemHeader::new(ZNAK, [0; 4]).encode_hex(&mut self.outgoing);
                }
            }
            PendingSubpacketKind::Zfile => {
                rx.pending_subpacket = PendingSubpacketKind::None;
                if !crc_valid {
                    ZmodemHeader::new(ZNAK, [0; 4]).encode_hex(&mut self.outgoing);
                    return;
                }
                let Some((name, size, files_remaining)) = parse_zfile_metadata(&data) else {
                    ZmodemHeader::new(ZSKIP, [0; 4]).encode_hex(&mut self.outgoing);
                    return;
                };
                if let Some(mut prev) = rx.active.take() {
                    prev.cleanup_temp();
                }
                let final_path = unique_destination(&rx.save_dir, &name, rx.overwrite);
                let nonce = std::time::SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map(|d| d.as_nanos())
                    .unwrap_or(0);
                let temp_path = rx
                    .save_dir
                    .join(format!(".fastshell-zmodem-{nonce:x}-{name}.part"));
                let file = match OpenOptions::new()
                    .create(true)
                    .truncate(true)
                    .write(true)
                    .open(&temp_path)
                {
                    Ok(f) => f,
                    Err(e) => {
                        self.fail(format!("Cannot create local staging file: {e}"));
                        return;
                    }
                };
                let estimated_total = self.progress.files_completed + files_remaining.max(1);
                if estimated_total > self.progress.files_total {
                    self.progress.files_total = estimated_total;
                }
                self.progress.current_file = final_path
                    .file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or(name.clone());
                self.progress.file_bytes_done = 0;
                self.progress.file_bytes_total = size;

                rx.active = Some(ActiveReceiveFile {
                    display_name: name,
                    final_path,
                    temp_path,
                    file,
                    written: 0,
                    expected_size: size,
                });
                ZmodemHeader::with_offset(ZRPOS, 0).encode_hex(&mut self.outgoing);
            }
            PendingSubpacketKind::Zdata => {
                let Some(active) = rx.active.as_mut() else {
                    rx.pending_subpacket = PendingSubpacketKind::None;
                    return;
                };
                if !crc_valid {
                    rx.pending_subpacket = PendingSubpacketKind::None;
                    if let Ok(pos) = u32::try_from(active.written) {
                        ZmodemHeader::with_offset(ZRPOS, pos).encode_hex(&mut self.outgoing);
                    }
                    return;
                }
                if !data.is_empty() {
                    if let Err(e) = active.file.write_all(&data) {
                        let _ = &active.display_name;
                        self.fail(format!("Local disk write error: {e}"));
                        return;
                    }
                    active.written += data.len() as u64;
                    self.progress.file_bytes_done = active.written;
                    if active.written > self.progress.file_bytes_total && active.expected_size == 0 {
                        self.progress.file_bytes_total = active.written;
                    }
                }
                let written = active.written;
                if matches!(frame_end, ZCRCQ | ZCRCW) {
                    if let Ok(pos) = u32::try_from(written) {
                        ZmodemHeader::with_offset(ZACK, pos).encode_hex(&mut self.outgoing);
                    }
                }
                if matches!(frame_end, ZCRCE | ZCRCW) {
                    rx.pending_subpacket = PendingSubpacketKind::None;
                }
            }
        }
    }

    fn send_current_zfile(&mut self) -> Result<(), String> {
        let Role::Send(tx) = &mut self.role else {
            return Ok(());
        };
        if tx.index >= tx.sources.len() {
            tx.awaiting_zfin = true;
            ZmodemHeader::new(ZFIN, [0; 4]).encode_hex(&mut self.outgoing);
            return Ok(());
        }
        let files_left = tx.sources.len() - tx.index;
        let bytes_left: u64 = tx.sources[tx.index..].iter().map(|s| s.size).sum();
        let src = &tx.sources[tx.index];
        let file = File::open(&src.path)
            .map_err(|e| format!("Cannot open '{}': {e}", src.path.display()))?;
        tx.current_file = Some(file);
        tx.offset = 0;
        tx.sent_zfile = true;

        self.progress.current_file = src.name.clone();
        self.progress.file_bytes_done = 0;
        self.progress.file_bytes_total = src.size;

        // ZFILE header: ZF0 = ZCBIN (binary transfer)
        ZmodemHeader::new(ZFILE, [0, 0, 0, ZCBIN]).encode_binary(tx.use_crc32, &mut self.outgoing);
        let meta = format!(
            "{}\0{} {:o} 100644 0 {} {}\0",
            src.name, src.size, src.mtime_secs, files_left, bytes_left
        );
        encode_subpacket(meta.as_bytes(), ZCRCW, tx.use_crc32, &mut self.outgoing);
        Ok(())
    }

    fn send_data_burst(&mut self, include_zdata_header: bool) {
        let Role::Send(tx) = &mut self.role else {
            return;
        };
        if tx.index >= tx.sources.len() {
            return;
        }
        let file_size = tx.sources[tx.index].size;
        let use_crc32 = tx.use_crc32;
        let Ok(start_pos32) = u32::try_from(tx.offset) else {
            self.fail("ZMODEM protocol supports 32-bit file offsets up to 4 GiB; use SFTP for >4 GiB files");
            return;
        };
        let Some(file) = tx.current_file.as_mut() else {
            self.fail("Internal ZMODEM sender error: file handle closed");
            return;
        };
        if let Err(e) = file.seek(SeekFrom::Start(tx.offset)) {
            self.fail(format!("Local file seek error: {e}"));
            return;
        }

        if include_zdata_header {
            ZmodemHeader::with_offset(ZDATA, start_pos32).encode_binary(use_crc32, &mut self.outgoing);
        }

        if tx.offset == file_size {
            encode_subpacket(&[], ZCRCE, use_crc32, &mut self.outgoing);
            ZmodemHeader::with_offset(ZEOF, start_pos32).encode_binary(use_crc32, &mut self.outgoing);
            self.progress.file_bytes_done = file_size;
            return;
        }

        let mut buf = [0u8; SUBPACKET_CHUNK];
        for chunk_idx in 0..SEND_WINDOW_CHUNKS {
            let remaining_before = file_size.saturating_sub(tx.offset);
            let to_read = remaining_before.min(SUBPACKET_CHUNK as u64) as usize;
            let mut filled = 0usize;
            while filled < to_read {
                match file.read(&mut buf[filled..to_read]) {
                    Ok(0) => break,
                    Ok(n) => filled += n,
                    Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                    Err(e) => {
                        self.fail(format!("Local file read error: {e}"));
                        return;
                    }
                }
            }
            tx.offset += filled as u64;
            self.progress.file_bytes_done = tx.offset;
            let at_eof = tx.offset >= file_size || filled == 0;
            let is_window_end = chunk_idx + 1 == SEND_WINDOW_CHUNKS;

            if at_eof {
                encode_subpacket(&buf[..filled], ZCRCE, use_crc32, &mut self.outgoing);
                if let Ok(eof32) = u32::try_from(tx.offset) {
                    ZmodemHeader::with_offset(ZEOF, eof32)
                        .encode_binary(use_crc32, &mut self.outgoing);
                }
                break;
            } else if is_window_end {
                // Request ZACK after 16 KiB window before sending the next burst.
                encode_subpacket(&buf[..filled], ZCRCW, use_crc32, &mut self.outgoing);
                break;
            } else {
                encode_subpacket(&buf[..filled], ZCRCG, use_crc32, &mut self.outgoing);
            }
        }
    }

    fn handle_send_header(&mut self, header: ZmodemHeader) {
        let mut advance_next = false;
        let mut trigger_burst: Option<bool> = None;

        {
            let Role::Send(tx) = &mut self.role else {
                return;
            };
            match header.frame_type {
                ZRINIT => {
                    tx.use_crc32 = (header.zf0() & CANFC32) != 0;
                    if tx.awaiting_zfin {
                        ZmodemHeader::new(ZFIN, [0; 4]).encode_hex(&mut self.outgoing);
                    } else if !tx.sent_zfile {
                        advance_next = true;
                    } else if tx.index < tx.sources.len() && tx.offset >= tx.sources[tx.index].size {
                        // Previous file ZEOF was acknowledged by receiver's new ZRINIT!
                        tx.current_file = None;
                        tx.index += 1;
                        tx.sent_zfile = false;
                        self.progress.files_completed += 1;
                        advance_next = true;
                    } else {
                        // Receiver re-sent initial ZRINIT before seeing our ZFILE; re-emit ZFILE.
                        advance_next = true;
                    }
                }
                ZRPOS => {
                    let requested = u64::from(header.offset());
                    if tx.index < tx.sources.len() && requested <= tx.sources[tx.index].size {
                        tx.offset = requested;
                        trigger_burst = Some(true);
                    }
                }
                ZACK => {
                    if tx.index < tx.sources.len() && tx.offset < tx.sources[tx.index].size {
                        // ZCRCW ended the previous data frame, so start the next 16 KiB burst with ZDATA(offset).
                        trigger_burst = Some(true);
                    }
                }
                ZSKIP => {
                    if tx.index < tx.sources.len() {
                        tx.current_file = None;
                        tx.index += 1;
                        tx.sent_zfile = false;
                        self.progress.files_completed += 1;
                        advance_next = true;
                    }
                }
                ZNAK => {
                    if !tx.sent_zfile {
                        advance_next = true;
                    } else {
                        trigger_burst = Some(true);
                    }
                }
                ZFIN => {
                    self.outgoing.extend_from_slice(b"OO");
                    self.status = ZmodemStatus::Completed;
                }
                ZABORT | ZFERR => {
                    self.status = ZmodemStatus::Aborted;
                }
                _ => {}
            }
        }

        if advance_next {
            if let Err(e) = self.send_current_zfile() {
                self.fail(e);
            }
        } else if let Some(include_zdata) = trigger_burst {
            self.send_data_burst(include_zdata);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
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
        while (receiver.status() == ZmodemStatus::Running
            || sender.status() == ZmodemStatus::Running)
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
}
