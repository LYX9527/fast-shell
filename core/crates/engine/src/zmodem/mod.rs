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

mod framing;
mod transfer;

#[cfg(test)]
mod tests;

pub use framing::{
    crc16_xmodem, crc32_zmodem, encode_subpacket, zdle_encode_byte, zdle_encode_slice,
    ZmodemHeader,
};
pub use transfer::ZmodemSession;

use framing::{decode_hex_14, hex_nibble};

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
const ABORT_SEQUENCE: &[u8; 18] =
    b"\x18\x18\x18\x18\x18\x18\x18\x18\x08\x08\x08\x08\x08\x08\x08\x08\r\n";

/// Returns the standard ZMODEM abort sequence (`8 x CAN + 8 x BS + CRLF`).
pub fn abort_sequence() -> &'static [u8] {
    ABORT_SEQUENCE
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
