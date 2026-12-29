use super::{
    MAX_SUBPACKET_BYTES, SUBPACKET_CHUNK, XOFF, XON, ZACK, ZBIN, ZBIN32, ZCRCE, ZCRCG, ZCRCQ,
    ZCRCW, ZDLE, ZFIN, ZHEX, ZPAD, ZRUB0, ZRUB1,
};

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

pub(super) fn hex_nibble(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

pub(super) fn decode_hex_14(hex_digits: &[u8; 14]) -> Option<ZmodemHeader> {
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

pub(super) enum ParsedEvent {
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

pub(super) struct StreamParser {
    mode: ParserMode,
    consecutive_can: u8,
    pub(super) watch_over_and_out: bool,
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
    pub(super) fn expect_subpacket(&mut self, crc32: bool) {
        self.mode = ParserMode::Subpacket {
            crc32,
            escaped: false,
            buf: Vec::with_capacity(SUBPACKET_CHUNK),
        };
    }

    fn expect_header(&mut self) {
        self.mode = ParserMode::Header(HeaderScan::Idle);
    }

    pub(super) fn feed_byte(&mut self, byte: u8) -> Option<ParsedEvent> {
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
