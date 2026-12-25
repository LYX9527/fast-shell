//! Pure-Rust ASN.1 DER / PEM X.509 Certificate Chain Parser (`x509_inspect.rs`):
//! - Extracts Subject, Issuer, Serial, NotBefore, NotAfter, DaysRemaining, SANs (`dNSName` & `iPAddress`),
//!   SHA-256 fingerprint, self-signed flag, and PEM block without external X.509 crates.

use crate::services_host::parse_all_pem_cert_ders;
use base64::Engine as _;
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::net::{Ipv4Addr, Ipv6Addr};
use std::time::{SystemTime, UNIX_EPOCH};

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct TlsCertificateHop {
    pub depth: usize,
    pub role: String,
    pub subject: String,
    pub issuer: String,
    pub valid_from: String,
    pub valid_to: String,
    pub days_remaining: i64,
    pub serial_hex: String,
    pub sha256_fingerprint: String,
    pub san_list: Vec<String>,
    pub pem: String,
    pub is_self_signed: bool,
}

fn read_der_tlv(buf: &[u8]) -> Option<(u8, &[u8], &[u8])> {
    let tag = *buf.first()?;
    let b1 = *buf.get(1)?;
    let (len, hdr_len) = if (b1 & 0x80) == 0 {
        (b1 as usize, 2usize)
    } else {
        let nbytes = (b1 & 0x7f) as usize;
        if nbytes == 0 || nbytes > 4 || buf.len() < 2 + nbytes {
            return None;
        }
        let mut l = 0usize;
        for i in 0..nbytes {
            l = (l << 8) | (buf[2 + i] as usize);
        }
        (l, 2 + nbytes)
    };
    let val = buf.get(hdr_len..hdr_len + len)?;
    let rest = &buf[hdr_len + len..];
    Some((tag, val, rest))
}

fn decode_oid(bytes: &[u8]) -> String {
    if bytes.is_empty() {
        return String::new();
    }
    let first = bytes[0];
    let mut parts = vec![(first / 40).min(2).to_string(), (if first >= 80 { first - 80 } else { first % 40 }).to_string()];
    let mut acc = 0u64;
    for &b in &bytes[1..] {
        acc = (acc << 7) | u64::from(b & 0x7f);
        if (b & 0x80) == 0 {
            parts.push(acc.to_string());
            acc = 0;
        }
    }
    parts.join(".")
}

fn decode_asn1_string(tag: u8, val: &[u8]) -> String {
    if tag == 0x1e {
        // BMPString (UTF-16BE)
        let units: Vec<u16> = val.chunks_exact(2).map(|c| u16::from_be_bytes([c[0], c[1]])).collect();
        String::from_utf16_lossy(&units)
    } else {
        String::from_utf8_lossy(val).into_owned()
    }
}

fn parse_x509_name(seq: &[u8]) -> String {
    let mut attrs = Vec::new();
    let mut rem = seq;
    while let Some((0x31, rdn_set, next_rem)) = read_der_tlv(rem) {
        rem = next_rem;
        let mut srem = rdn_set;
        while let Some((0x30, atv, next_s)) = read_der_tlv(srem) {
            srem = next_s;
            if let Some((0x06, oid_b, val_rem)) = read_der_tlv(atv) {
                if let Some((vtag, vbytes, _)) = read_der_tlv(val_rem) {
                    let oid = decode_oid(oid_b);
                    let label = match oid.as_str() {
                        "2.5.4.3" => "CN",
                        "2.5.4.10" => "O",
                        "2.5.4.11" => "OU",
                        "2.5.4.6" => "C",
                        "2.5.4.7" => "L",
                        "2.5.4.8" => "ST",
                        _ => continue,
                    };
                    attrs.push(format!("{label}={}", decode_asn1_string(vtag, vbytes)));
                }
            }
        }
    }
    attrs.join(", ")
}

fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let yr = y - i64::from(m <= 2);
    let era = if yr >= 0 { yr } else { yr - 399 } / 400;
    let yoe = yr - era * 400;
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

fn parse_asn1_time(tag: u8, val: &[u8]) -> (String, i64) {
    let s = String::from_utf8_lossy(val);
    let digits: String = s.chars().take_while(|c| c.is_ascii_digit()).collect();
    let (year, rest) = if tag == 0x17 && digits.len() >= 10 {
        let yy: i64 = digits[..2].parse().unwrap_or(0);
        (if yy >= 50 { 1900 + yy } else { 2000 + yy }, &digits[2..])
    } else if digits.len() >= 12 {
        (digits[..4].parse().unwrap_or(1970), &digits[4..])
    } else {
        return (s.into_owned(), 0);
    };
    let mon: i64 = rest.get(0..2).and_then(|x| x.parse().ok()).unwrap_or(1);
    let day: i64 = rest.get(2..4).and_then(|x| x.parse().ok()).unwrap_or(1);
    let hr: i64 = rest.get(4..6).and_then(|x| x.parse().ok()).unwrap_or(0);
    let min: i64 = rest.get(6..8).and_then(|x| x.parse().ok()).unwrap_or(0);
    let sec: i64 = rest.get(8..10).and_then(|x| x.parse().ok()).unwrap_or(0);
    let iso = format!("{year:04}-{mon:02}-{day:02}T{hr:02}:{min:02}:{sec:02}Z");
    let epoch = days_from_civil(year, mon, day) * 86_400 + hr * 3600 + min * 60 + sec;
    (iso, epoch)
}

fn parse_san_extension(octets: &[u8]) -> Vec<String> {
    let Some((0x30, mut names, _)) = read_der_tlv(octets) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    while let Some((tag, val, rest)) = read_der_tlv(names) {
        names = rest;
        match tag {
            0x82 => out.push(String::from_utf8_lossy(val).into_owned()), // dNSName [2]
            0x87 => {
                // iPAddress [7]
                if val.len() == 4 {
                    out.push(Ipv4Addr::new(val[0], val[1], val[2], val[3]).to_string());
                } else if val.len() == 16 {
                    let mut arr = [0u8; 16];
                    arr.copy_from_slice(val);
                    out.push(Ipv6Addr::from(arr).to_string());
                }
            }
            0x86 => out.push(String::from_utf8_lossy(val).into_owned()), // URI [6]
            _ => {}
        }
    }
    out
}

fn der_to_pem(der: &[u8]) -> String {
    let b64 = base64::engine::general_purpose::STANDARD.encode(der);
    let mut pem = String::from("-----BEGIN CERTIFICATE-----\n");
    for chunk in b64.as_bytes().chunks(64) {
        pem.push_str(&String::from_utf8_lossy(chunk));
        pem.push('\n');
    }
    pem.push_str("-----END CERTIFICATE-----");
    pem
}

pub fn inspect_der_cert_chain(ders: &[Vec<u8>]) -> Vec<TlsCertificateHop> {
    let now_secs = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);
    let total = ders.len();
    ders.iter()
        .enumerate()
        .filter_map(|(depth, der)| parse_single_der_cert(der, depth, total, now_secs))
        .collect()
}

pub fn inspect_pem_cert_chain(pem_bundle: &str) -> Vec<TlsCertificateHop> {
    match parse_all_pem_cert_ders(pem_bundle) {
        Ok(ders) => inspect_der_cert_chain(&ders),
        Err(_) => Vec::new(),
    }
}

fn parse_single_der_cert(der: &[u8], depth: usize, total: usize, now_secs: i64) -> Option<TlsCertificateHop> {
    let fp_bytes = Sha256::digest(der);
    let sha256_fingerprint = fp_bytes
        .iter()
        .map(|b| format!("{b:02X}"))
        .collect::<Vec<_>>()
        .join(":");

    let (0x30, cert_seq, _) = read_der_tlv(der)? else { return None };
    let (0x30, mut tbs, _) = read_der_tlv(cert_seq)? else { return None };

    // Optional [0] EXPLICIT Version
    let (first_tag, first_val, after_first) = read_der_tlv(tbs)?;
    let serial_bytes = if first_tag == 0xa0 {
        let (_, sb, rem) = read_der_tlv(after_first)?;
        tbs = rem;
        sb
    } else {
        tbs = after_first;
        first_val
    };
    let serial_hex = hex::encode_upper(serial_bytes);

    // SignatureAlgorithm
    let (_, _, rem) = read_der_tlv(tbs)?;
    // Issuer
    let (0x30, issuer_seq, rem) = read_der_tlv(rem)? else { return None };
    let issuer = parse_x509_name(issuer_seq);
    // Validity
    let (0x30, val_seq, rem) = read_der_tlv(rem)? else { return None };
    let (t1_tag, t1_val, val_rem) = read_der_tlv(val_seq)?;
    let (t2_tag, t2_val, _) = read_der_tlv(val_rem)?;
    let (valid_from, _) = parse_asn1_time(t1_tag, t1_val);
    let (valid_to, to_epoch) = parse_asn1_time(t2_tag, t2_val);
    let days_remaining = (to_epoch - now_secs) / 86_400;

    // Subject
    let (0x30, subj_seq, rem) = read_der_tlv(rem)? else { return None };
    let subject = parse_x509_name(subj_seq);
    // SubjectPublicKeyInfo
    let (_, _, mut rem) = read_der_tlv(rem)?;

    let mut san_list = Vec::new();
    while let Some((etag, eval, next_r)) = read_der_tlv(rem) {
        rem = next_r;
        if etag == 0xa3 {
            if let Some((0x30, mut exts, _)) = read_der_tlv(eval) {
                while let Some((0x30, ext_seq, next_e)) = read_der_tlv(exts) {
                    exts = next_e;
                    if let Some((0x06, oid_b, mut erem)) = read_der_tlv(ext_seq) {
                        if decode_oid(oid_b) == "2.5.29.17" {
                            while let Some((otag, oval, nrem)) = read_der_tlv(erem) {
                                erem = nrem;
                                if otag == 0x04 {
                                    san_list = parse_san_extension(oval);
                                    break;
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    let is_self_signed = !subject.is_empty() && subject == issuer;
    let role = if depth == 0 {
        "leaf"
    } else if is_self_signed || depth + 1 == total {
        "root"
    } else {
        "intermediate"
    }
    .to_string();

    Some(TlsCertificateHop {
        depth,
        role,
        subject,
        issuer,
        valid_from,
        valid_to,
        days_remaining,
        serial_hex,
        sha256_fingerprint,
        san_list,
        pem: der_to_pem(der),
        is_self_signed,
    })
}
