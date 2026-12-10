# ChaCha20-Poly1305 AEAD (RFC 8439) for brainCloud direct connect.
# Opt-in: copy this file to addons/braincloud/internal/direct/ to let direct connect encrypt (see the README).
extends RefCounted

const _M32 := 0xFFFFFFFF
const _M26 := 0x3FFFFFF

static func _le32(b: PackedByteArray, i: int) -> int:
	return b[i] | (b[i + 1] << 8) | (b[i + 2] << 16) | (b[i + 3] << 24)

static func _put_le32(out: PackedByteArray, n: int) -> void:
	out.append(n & 0xFF)
	out.append((n >> 8) & 0xFF)
	out.append((n >> 16) & 0xFF)
	out.append((n >> 24) & 0xFF)

## 64 bytes of keystream for key (32 bytes), nonce (12 bytes), block counter.
func block(key: PackedByteArray, nonce: PackedByteArray, counter: int) -> PackedByteArray:
	var s := PackedInt64Array([0x61707865, 0x3320646e, 0x79622d32, 0x6b206574,
		_le32(key, 0), _le32(key, 4), _le32(key, 8), _le32(key, 12),
		_le32(key, 16), _le32(key, 20), _le32(key, 24), _le32(key, 28),
		counter & _M32, _le32(nonce, 0), _le32(nonce, 4), _le32(nonce, 8)])
	var x := s.duplicate()
	for _i in 10:
		_qr(x, 0, 4, 8, 12); _qr(x, 1, 5, 9, 13); _qr(x, 2, 6, 10, 14); _qr(x, 3, 7, 11, 15)
		_qr(x, 0, 5, 10, 15); _qr(x, 1, 6, 11, 12); _qr(x, 2, 7, 8, 13); _qr(x, 3, 4, 9, 14)
	var out := PackedByteArray()
	for i in 16:
		_put_le32(out, (x[i] + s[i]) & _M32)
	return out

static func _qr(x: PackedInt64Array, a: int, b: int, c: int, d: int) -> void:
	var v: int
	x[a] = (x[a] + x[b]) & _M32; v = x[d] ^ x[a]; x[d] = ((v << 16) | (v >> 16)) & _M32
	x[c] = (x[c] + x[d]) & _M32; v = x[b] ^ x[c]; x[b] = ((v << 12) | (v >> 20)) & _M32
	x[a] = (x[a] + x[b]) & _M32; v = x[d] ^ x[a]; x[d] = ((v << 8) | (v >> 24)) & _M32
	x[c] = (x[c] + x[d]) & _M32; v = x[b] ^ x[c]; x[b] = ((v << 7) | (v >> 25)) & _M32

## data XOR the keystream from block counter onward.
func xor_stream(key: PackedByteArray, nonce: PackedByteArray, counter: int, data: PackedByteArray) -> PackedByteArray:
	var out := data.duplicate()
	var b := 0
	while b * 64 < data.size():
		var ks := block(key, nonce, counter + b)
		var start := b * 64
		for i in mini(64, data.size() - start):
			out[start + i] ^= ks[i]
		b += 1
	return out

## Poly1305 with 26-bit limbs; every product fits a 64-bit int.
func poly1305(key: PackedByteArray, msg: PackedByteArray) -> PackedByteArray:
	var r0 := _le32(key, 0) & 0x3ffffff
	var r1 := (_le32(key, 3) >> 2) & 0x3ffff03
	var r2 := (_le32(key, 6) >> 4) & 0x3ffc0ff
	var r3 := (_le32(key, 9) >> 6) & 0x3f03fff
	var r4 := (_le32(key, 12) >> 8) & 0x00fffff
	var s1 := r1 * 5
	var s2 := r2 * 5
	var s3 := r3 * 5
	var s4 := r4 * 5
	var h0 := 0
	var h1 := 0
	var h2 := 0
	var h3 := 0
	var h4 := 0
	var i := 0
	var n := msg.size()
	while i < n:
		var m := msg.slice(i, i + 16)
		var hibit := 1 << 24
		if m.size() < 16:
			m.append(1)
			while m.size() < 16:
				m.append(0)
			hibit = 0
		h0 += _le32(m, 0) & _M26
		h1 += (_le32(m, 3) >> 2) & _M26
		h2 += (_le32(m, 6) >> 4) & _M26
		h3 += (_le32(m, 9) >> 6) & _M26
		h4 += (_le32(m, 12) >> 8) | hibit
		var d0 := h0 * r0 + h1 * s4 + h2 * s3 + h3 * s2 + h4 * s1
		var d1 := h0 * r1 + h1 * r0 + h2 * s4 + h3 * s3 + h4 * s2
		var d2 := h0 * r2 + h1 * r1 + h2 * r0 + h3 * s4 + h4 * s3
		var d3 := h0 * r3 + h1 * r2 + h2 * r1 + h3 * r0 + h4 * s4
		var d4 := h0 * r4 + h1 * r3 + h2 * r2 + h3 * r1 + h4 * r0
		var c := d0 >> 26; h0 = d0 & _M26
		d1 += c; c = d1 >> 26; h1 = d1 & _M26
		d2 += c; c = d2 >> 26; h2 = d2 & _M26
		d3 += c; c = d3 >> 26; h3 = d3 & _M26
		d4 += c; c = d4 >> 26; h4 = d4 & _M26
		h0 += c * 5; c = h0 >> 26; h0 &= _M26
		h1 += c
		i += 16

	var c := h1 >> 26; h1 &= _M26
	h2 += c; c = h2 >> 26; h2 &= _M26
	h3 += c; c = h3 >> 26; h3 &= _M26
	h4 += c; c = h4 >> 26; h4 &= _M26
	h0 += c * 5; c = h0 >> 26; h0 &= _M26
	h1 += c

	# h - p: use it when it doesn't go negative
	var g0 := h0 + 5; c = g0 >> 26; g0 &= _M26
	var g1 := h1 + c; c = g1 >> 26; g1 &= _M26
	var g2 := h2 + c; c = g2 >> 26; g2 &= _M26
	var g3 := h3 + c; c = g3 >> 26; g3 &= _M26
	var g4 := h4 + c - (1 << 26)
	if g4 >= 0:
		h0 = g0; h1 = g1; h2 = g2; h3 = g3; h4 = g4

	var w0 := (h0 | (h1 << 26)) & _M32
	var w1 := ((h1 >> 6) | (h2 << 20)) & _M32
	var w2 := ((h2 >> 12) | (h3 << 14)) & _M32
	var w3 := ((h3 >> 18) | (h4 << 8)) & _M32
	var out := PackedByteArray()
	var f := w0 + _le32(key, 16)
	_put_le32(out, f & _M32)
	f = w1 + _le32(key, 20) + (f >> 32)
	_put_le32(out, f & _M32)
	f = w2 + _le32(key, 24) + (f >> 32)
	_put_le32(out, f & _M32)
	f = w3 + _le32(key, 28) + (f >> 32)
	_put_le32(out, f & _M32)
	return out

static func _pad16(b: PackedByteArray) -> void:
	while b.size() % 16 != 0:
		b.append(0)

func _tag(otk: PackedByteArray, aad: PackedByteArray, ct: PackedByteArray) -> PackedByteArray:
	var m := aad.duplicate()
	_pad16(m)
	m.append_array(ct)
	_pad16(m)
	_put_le32(m, aad.size())
	_put_le32(m, 0)
	_put_le32(m, ct.size())
	_put_le32(m, 0)
	return poly1305(otk, m)

func seal(key: PackedByteArray, nonce: PackedByteArray, aad: PackedByteArray, plaintext: PackedByteArray) -> PackedByteArray:
	var otk := block(key, nonce, 0).slice(0, 32)
	var ct := xor_stream(key, nonce, 1, plaintext)
	return ct + _tag(otk, aad, ct)

## The plaintext, or null if the tag doesn't match.
func open(key: PackedByteArray, nonce: PackedByteArray, aad: PackedByteArray, sealed: PackedByteArray) -> Variant:
	if sealed.size() < 16:
		return null
	var ct := sealed.slice(0, sealed.size() - 16)
	var expected := _tag(block(key, nonce, 0).slice(0, 32), aad, ct)
	var given := sealed.slice(sealed.size() - 16)
	var d := 0
	for i in 16:
		d |= expected[i] ^ given[i]
	if d != 0:
		return null
	return xor_stream(key, nonce, 1, ct)
