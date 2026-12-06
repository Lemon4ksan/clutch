// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Deterministic 64-bit FNV-1a and streaming FIPS 180-4 SHA-256 hashing.
namespace clutch;

import std;
import .bytes;

const FNV1A_64_OFFSET: u64 = 14695981039346656037;
const FNV1A_64_PRIME:  u64 = 1099511628211;

let SHA256_K: u32[64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

fn fnv1a_64(data: const u8[:]) -> u64 {
    var h: u64 = FNV1A_64_OFFSET;
    for b in data {
        h ^= b;
        h *= FNV1A_64_PRIME;
    }
    return h;
}

fn sha256_compress(state: u32[8]&, blk: const u8[:]) {
    guard blk.len >= 64 else { return; }

    var w: u32[64] = [0; 64];
    for i in 16 {
        let base = i * 4;
        w[i] = ((blk[base] as u32) << 24) |
               ((blk[base + 1] as u32) << 16) |
               ((blk[base + 2] as u32) << 8) |
               blk[base + 3];
    }
    for i in 16..64 {
        let w15 = w[i - 15];
        let w2 = w[i - 2];
        let s0 = rotr(w15, 7) ^ rotr(w15, 18) ^ (w15 >> 3);
        let s1 = rotr(w2, 17) ^ rotr(w2, 19) ^ (w2 >> 10);
        w[i] = w[i - 16] + s0 + w[i - 7] + s1;
    }

    var a = state[0];
    var b = state[1];
    var c = state[2];
    var d = state[3];
    var e = state[4];
    var f = state[5];
    var g = state[6];
    var h = state[7];

    for i in 64 {
        let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
        let ch = (e & f) ^ ((~e) & g);
        let temp1 = h + s1 + ch + SHA256_K[i] + w[i];
        let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
        let maj = (a & b) ^ (a & c) ^ (b & c);
        let temp2 = s0 + maj;

        h = g;
        g = f;
        f = e;
        e = d + temp1;
        d = c;
        c = b;
        b = a;
        a = temp1 + temp2;
    }

    state[0] += a;
    state[1] += b;
    state[2] += c;
    state[3] += d;
    state[4] += e;
    state[5] += f;
    state[6] += g;
    state[7] += h;
}

struct Sha256 {
    state: u32[8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
        0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
    ],
    buf:         u8[64] = [0; 64],
    buf_len:     i64    = 0,
    total_bytes: u64    = 0,
}

fn sha256_init(s: Sha256&) {
    s.state[0] = 0x6a09e667;
    s.state[1] = 0xbb67ae85;
    s.state[2] = 0x3c6ef372;
    s.state[3] = 0xa54ff53a;
    s.state[4] = 0x510e527f;
    s.state[5] = 0x9b05688c;
    s.state[6] = 0x1f83d9ab;
    s.state[7] = 0x5be0cd19;
    s.buf_len = 0;
    s.total_bytes = 0;
}

fn sha256_update(s: Sha256&, data: const u8[:]) {
    guard data.len > 0 else { return; }
    s.total_bytes += data.len as u64;
    var off: i64 = 0;

    if s.buf_len > 0 && s.buf_len < 64 {
        let take = min(64 - s.buf_len, data.len);
        for i in take {
            s.buf[s.buf_len + i] = data[i];
        }
        s.buf_len += take;
        off += take;
        if s.buf_len == 64 {
            sha256_compress(s.state, s.buf[..]);
            s.buf_len = 0;
        }
    }

    while off + 64 <= data.len {
        sha256_compress(s.state, data[off..off + 64]);
        off += 64;
    }

    let rem = data.len - off;
    if rem > 0 && rem < 64 {
        for i in rem {
            s.buf[i] = data[off + i];
        }
        s.buf_len = rem;
    }
}

fn sha256_final(s: Sha256&) -> u8[32] {
    var tail: u8[64] = [0; 64];
    var rem = s.buf_len;
    if rem < 0 || rem >= 64 { rem = 0; }
    for i in rem {
        tail[i] = s.buf[i];
    }
    tail[rem] = 0x80;

    if rem >= 56 {
        sha256_compress(s.state, tail[..]);
        for i in 64 {
            tail[i] = 0;
        }
    }

    let bit_len = s.total_bytes * 8;
    for i in 8 {
        tail[63 - i] = ((bit_len >> (i * 8)) & 0xff) as u8;
    }
    sha256_compress(s.state, tail[..]);

    var digest: u8[32] = [0; 32];
    for i in 8 {
        let word = s.state[i];
        let base = i * 4;
        digest[base] = ((word >> 24) & 0xff) as u8;
        digest[base + 1] = ((word >> 16) & 0xff) as u8;
        digest[base + 2] = ((word >> 8) & 0xff) as u8;
        digest[base + 3] = (word & 0xff) as u8;
    }
    return digest;
}

fn sha256(data: const u8[:]) -> u8[32] {
    var s = Sha256 { .. };
    sha256_update(s, data);
    return sha256_final(s);
}

fn append_digest_hex<B>(digest: const u8[:], byte_count: i64, out: B&) {
    let n = min(digest.len, byte_count);
    for i in n {
        let b = digest[i];
        out.push(hex_nibble(b >> 4));
        out.push(hex_nibble(b));
    }
}

fn sha256_final_hex<B>(s: Sha256&, out: B&) {
    let digest = sha256_final(s);
    append_digest_hex(digest[..], 32, out);
}

fn sha256_final_hex16<B>(s: Sha256&, out: B&) {
    let digest = sha256_final(s);
    append_digest_hex(digest[..], 8, out);
}

fn sha256_hex<B>(data: const u8[:], out: B&) {
    let digest = sha256(data);
    append_digest_hex(digest[..], 32, out);
}

fn sha256_hex16<B>(data: const u8[:], out: B&) {
    let digest = sha256(data);
    append_digest_hex(digest[..], 8, out);
}
