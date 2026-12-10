# The datagram players send each other when connected directly; byte for byte the C# DirectPacket.
#
# offset  size  field
#      0     1  FORMAT (0xB1)
#      1     1  sender's net id
#      2     1  receiver's net id
#      3     8  sender's epoch: 4 random bytes for the attempt, then a 4-byte big-endian count
#     11     8  sequence number, big-endian, from 0 within the epoch
#     19     n  packet: encrypted with chacha20-poly1305, unchanged with hmac-sha256
#   19+n    16  authentication tag
#
# Keys: HKDF-SHA256(pair key, salt "brainCloud direct connect", info = cipher, 0, sender, receiver, epoch).
class_name BrainCloudDirectPacket
extends RefCounted

const FORMAT := 0xB1
const EPOCH_LENGTH := 8
const HEADER_LENGTH := 19
const KEY_LENGTH := 32
const NONCE_LENGTH := 12
const TAG_LENGTH := 16
const OVERHEAD := HEADER_LENGTH + TAG_LENGTH
# Fits IPv6's 1,280-byte minimum MTU; a full game packet is 1,068 bytes
const MAX_DATAGRAM_LENGTH := 1232
const PAIR_KEY_LENGTH := 16
const CIPHER_CHACHA20_POLY1305 := "chacha20-poly1305"
const CIPHER_HMAC_SHA256 := "hmac-sha256"
# Opt-in: copy extras/direct-encryption/DirectChaCha20Poly1305.gd here (see the README)
const CHACHA_PATH := "res://addons/braincloud/internal/direct/DirectChaCha20Poly1305.gd"

const _KEY_SALT := "brainCloud direct connect"

static var _chacha = null
static var _chacha_loaded := false
static var _missing_note_taken := false

# ── Crypto ──────────────────────────────────────────────────────────────────

static func crypto_available() -> bool:
	return ClassDB.class_exists("HMACContext") and ClassDB.class_exists("Crypto")

static func sha256(data: PackedByteArray) -> PackedByteArray:
	var h := HashingContext.new()
	h.start(HashingContext.HASH_SHA256)
	if not data.is_empty():
		h.update(data)
	return h.finish()

static func hmac(key: PackedByteArray, data: PackedByteArray) -> PackedByteArray:
	var h := HMACContext.new()
	h.start(HashingContext.HASH_SHA256, key)
	if not data.is_empty():
		h.update(data)
	return h.finish()

## HKDF extract; an empty salt means zeros, per the RFC.
static func hkdf_extract(salt: PackedByteArray, ikm: PackedByteArray) -> PackedByteArray:
	if salt.is_empty():
		salt = _zeros(32)
	return hmac(salt, ikm)

static func hkdf_expand(prk: PackedByteArray, info: PackedByteArray, length: int) -> PackedByteArray:
	var okm := PackedByteArray()
	var t := PackedByteArray()
	var counter := 1
	while okm.size() < length:
		var block := t + info
		block.append(counter)
		t = hmac(prk, block)
		okm.append_array(t)
		counter += 1
	return okm.slice(0, length)

static func hkdf(salt: PackedByteArray, ikm: PackedByteArray, info: PackedByteArray, length: int) -> PackedByteArray:
	return hkdf_expand(hkdf_extract(salt, ikm), info, length)

## Constant-time compare.
static func bytes_equal(a: PackedByteArray, b: PackedByteArray) -> bool:
	if a.size() != b.size():
		return false
	var d := 0
	for i in a.size():
		d |= a[i] ^ b[i]
	return d == 0

static func random_bytes(n: int) -> PackedByteArray:
	return Crypto.new().generate_random_bytes(n)

static func _zeros(n: int) -> PackedByteArray:
	var z := PackedByteArray()
	z.resize(n)
	z.fill(0)
	return z

static func u32(n: int) -> PackedByteArray:
	return PackedByteArray([(n >> 24) & 0xFF, (n >> 16) & 0xFF, (n >> 8) & 0xFF, n & 0xFF])

static func read_u32(b: PackedByteArray, i: int) -> int:
	return (b[i] << 24) | (b[i + 1] << 16) | (b[i + 2] << 8) | b[i + 3]

static func u16(n: int) -> PackedByteArray:
	return PackedByteArray([(n >> 8) & 0xFF, n & 0xFF])

# ── Ciphers ─────────────────────────────────────────────────────────────────

# hmac-sha256: the packet in the clear, then the first 16 bytes of HMAC-SHA256(header + packet)
static func _hmac_seal(key: PackedByteArray, aad: PackedByteArray, packet: PackedByteArray) -> PackedByteArray:
	return packet + hmac(key, aad + packet).slice(0, TAG_LENGTH)

static func _hmac_open(key: PackedByteArray, aad: PackedByteArray, sealed: PackedByteArray) -> Variant:
	if sealed.size() < TAG_LENGTH:
		return null
	var packet := sealed.slice(0, sealed.size() - TAG_LENGTH)
	if not bytes_equal(hmac(key, aad + packet).slice(0, TAG_LENGTH), sealed.slice(sealed.size() - TAG_LENGTH)):
		return null
	return packet

static func _load_chacha() -> void:
	if _chacha_loaded:
		return
	_chacha_loaded = true
	if ResourceLoader.exists(CHACHA_PATH):
		var script = load(CHACHA_PATH)
		if script != null:
			_chacha = script.new()

## The chacha20-poly1305 implementation, or null when not installed.
static func chacha20_poly1305() -> Variant:
	_load_chacha()
	return _chacha

## Replaces the chacha20-poly1305 implementation (null removes it); for tests.
static func set_chacha20_poly1305(impl) -> void:
	_chacha_loaded = true
	_chacha = impl

## Why there's no encryption, the first time it's asked while there is none.
static func take_missing_note() -> String:
	if chacha20_poly1305() != null or _missing_note_taken:
		return ""
	_missing_note_taken = true
	return "DirectChaCha20Poly1305.gd is not installed in addons/braincloud/internal/direct/"

static func is_supported(cipher: String) -> bool:
	if not crypto_available():
		return false
	if cipher == CIPHER_HMAC_SHA256:
		return true
	return cipher == CIPHER_CHACHA20_POLY1305 and chacha20_poly1305() != null

## Ciphers this player can use, most preferred first.
static func supported_ciphers() -> Array:
	var names := []
	for name in [CIPHER_CHACHA20_POLY1305, CIPHER_HMAC_SHA256]:
		if is_supported(name):
			names.append(name)
	return names

static func _cipher_seal(cipher: String, key: PackedByteArray, nonce: PackedByteArray, aad: PackedByteArray, packet: PackedByteArray) -> PackedByteArray:
	if cipher == CIPHER_HMAC_SHA256:
		return _hmac_seal(key, aad, packet)
	return chacha20_poly1305().seal(key, nonce, aad, packet)

static func _cipher_open(cipher: String, key: PackedByteArray, nonce: PackedByteArray, aad: PackedByteArray, sealed: PackedByteArray) -> Variant:
	if cipher == CIPHER_HMAC_SHA256:
		return _hmac_open(key, aad, sealed)
	return chacha20_poly1305().open(key, nonce, aad, sealed)

static func is_net_id(n) -> bool:
	return typeof(n) == TYPE_INT and n >= 0 and n <= 255

# ── Keys ────────────────────────────────────────────────────────────────────

## Empty for a pair key that isn't 16 bytes.
static func extract_key(pair_key: PackedByteArray) -> PackedByteArray:
	if pair_key.size() != PAIR_KEY_LENGTH:
		return PackedByteArray()
	return hkdf_extract(_KEY_SALT.to_utf8_buffer(), pair_key)

## Empty for bad input.
static func derive_key_from_extracted(extracted: PackedByteArray, cipher: String, sender: int, receiver: int, epoch: PackedByteArray) -> PackedByteArray:
	if extracted.is_empty() or not is_supported(cipher) or epoch.size() != EPOCH_LENGTH or not is_net_id(sender) or not is_net_id(receiver):
		return PackedByteArray()
	var info := cipher.to_utf8_buffer()
	info.append_array(PackedByteArray([0, sender, receiver]))
	info.append_array(epoch)
	return hkdf_expand(extracted, info, KEY_LENGTH)

static func derive_key(pair_key: PackedByteArray, cipher: String, sender: int, receiver: int, epoch: PackedByteArray) -> PackedByteArray:
	return derive_key_from_extracted(extract_key(pair_key), cipher, sender, receiver, epoch)

# ── Datagrams ───────────────────────────────────────────────────────────────

static func _nonce_for(header: PackedByteArray) -> PackedByteArray:
	return PackedByteArray([0, 0, 0, 0]) + header.slice(11, 19)

## The datagram, or empty for bad input.
static func seal(cipher: String, key: PackedByteArray, sender: int, receiver: int, epoch: PackedByteArray, sequence: int, packet: PackedByteArray) -> PackedByteArray:
	if not is_net_id(sender) or not is_net_id(receiver) or epoch.size() != EPOCH_LENGTH or key.size() != KEY_LENGTH \
			or not is_supported(cipher) or packet.size() > MAX_DATAGRAM_LENGTH - OVERHEAD:
		return PackedByteArray()
	var header := PackedByteArray([FORMAT, sender, receiver]) + epoch + u32((sequence >> 32) & 0xFFFFFFFF) + u32(sequence & 0xFFFFFFFF)
	return header + _cipher_seal(cipher, key, _nonce_for(header), header, packet)

## {sender, receiver, epoch, sequence} of a datagram, or empty if it isn't this format.
static func read_header(datagram: PackedByteArray) -> Dictionary:
	var n := datagram.size()
	if n < OVERHEAD or n > MAX_DATAGRAM_LENGTH or datagram[0] != FORMAT:
		return {}
	return {
		"sender": datagram[1],
		"receiver": datagram[2],
		"epoch": datagram.slice(3, 11),
		"sequence": (read_u32(datagram, 11) << 32) | read_u32(datagram, 15),
	}

## The packet, or null if it isn't from expected_sender to expected_receiver or doesn't open.
static func open(cipher: String, key: PackedByteArray, expected_sender: int, expected_receiver: int, datagram: PackedByteArray) -> Variant:
	if not is_supported(cipher) or key.size() != KEY_LENGTH:
		return null
	var h := read_header(datagram)
	if h.is_empty() or h.sender != expected_sender or h.receiver != expected_receiver:
		return null
	var header := datagram.slice(0, HEADER_LENGTH)
	return _cipher_open(cipher, key, _nonce_for(header), header, datagram.slice(HEADER_LENGTH))

static func random_prefix() -> PackedByteArray:
	return random_bytes(4)

static func make_epoch(prefix: PackedByteArray, count: int) -> PackedByteArray:
	return prefix.slice(0, 4) + u32(count)

static func same_prefix(a: PackedByteArray, b: PackedByteArray) -> bool:
	return a.slice(0, 4) == b.slice(0, 4)

static func epoch_count(epoch: PackedByteArray) -> int:
	return read_u32(epoch, 4)

# ── Replay window: the highest sequence seen plus the 63 before it, as in DTLS ──

class ReplayWindow:
	const SIZE := 64
	var highest := -1
	var seen := {}

	func is_new(sequence: int) -> bool:
		if highest < 0 or sequence > highest:
			return true
		if highest - sequence >= SIZE:
			return false
		return not seen.has(sequence)

	func accept(sequence: int) -> void:
		if highest < 0 or sequence > highest:
			highest = sequence
			for s in seen.keys():
				if sequence - s >= SIZE:
					seen.erase(s)
		if highest - sequence < SIZE:
			seen[sequence] = true

# ── Sender: one peer, one epoch, a rising sequence ──────────────────────────

class Sender:
	var cipher: String
	var sender: int
	var receiver: int
	var epoch: PackedByteArray
	var key: PackedByteArray
	var next_sequence := 0
	var retired := false

	func _init(pair_key: PackedByteArray, p_cipher: String, p_sender: int, p_receiver: int, p_epoch: PackedByteArray) -> void:
		cipher = p_cipher
		sender = p_sender
		receiver = p_receiver
		epoch = p_epoch
		key = BrainCloudDirectPacket.derive_key(pair_key, cipher, sender, receiver, epoch)

	## Empty once retired or for a packet too long.
	func seal(packet: PackedByteArray) -> PackedByteArray:
		if retired:
			return PackedByteArray()
		var sequence := next_sequence
		next_sequence += 1
		return BrainCloudDirectPacket.seal(cipher, key, sender, receiver, epoch, sequence, packet)

	func retire() -> void:
		retired = true
		key = PackedByteArray()

# ── Receiver: one peer for the whole attempt; only moves forward through epochs ──

class Receiver:
	var extracted: PackedByteArray
	var cipher: String
	var sender: int
	var receiver: int
	var epoch := PackedByteArray()
	var key := PackedByteArray()
	var window: ReplayWindow = null
	var wiped := false

	func _init(pair_key: PackedByteArray, p_cipher: String, p_sender: int, p_receiver: int) -> void:
		extracted = BrainCloudDirectPacket.extract_key(pair_key)
		cipher = p_cipher
		sender = p_sender
		receiver = p_receiver

	func open(datagram: PackedByteArray) -> Variant:
		if wiped:
			return null
		var h := BrainCloudDirectPacket.read_header(datagram)
		if h.is_empty() or h.sender != sender or h.receiver != receiver:
			return null
		if not epoch.is_empty():
			if not BrainCloudDirectPacket.same_prefix(h.epoch, epoch):
				return null
			var count := BrainCloudDirectPacket.epoch_count(h.epoch)
			var current := BrainCloudDirectPacket.epoch_count(epoch)
			if count < current:
				return null
			if count == current:
				if not window.is_new(h.sequence):
					return null
				var packet = BrainCloudDirectPacket.open(cipher, key, sender, receiver, datagram)
				if packet != null:
					window.accept(h.sequence)
				return packet
		# First or later epoch: move to it only if a datagram opens with its key
		var k := BrainCloudDirectPacket.derive_key_from_extracted(extracted, cipher, sender, receiver, h.epoch)
		var opened = BrainCloudDirectPacket.open(cipher, k, sender, receiver, datagram)
		if opened == null:
			return null
		epoch = h.epoch
		key = k
		window = ReplayWindow.new()
		window.accept(h.sequence)
		return opened

	func wipe() -> void:
		wiped = true
		extracted = PackedByteArray()
		key = PackedByteArray()

# ── Session: this player's side of one attempt ──────────────────────────────

class Session:
	var cipher: String
	var net_id: int
	var prefix: PackedByteArray
	var count := 0
	var pair_keys := {}
	var senders := {}
	var receivers := {}

	func is_peer(peer_net_id: int) -> bool:
		return pair_keys.has(peer_net_id)

	func receiver_for(peer_net_id: int) -> Receiver:
		if not receivers.has(peer_net_id):
			if not pair_keys.has(peer_net_id):
				return null
			receivers[peer_net_id] = Receiver.new(pair_keys[peer_net_id], cipher, peer_net_id, net_id)
		return receivers[peer_net_id]

	func _new_sender(peer_net_id: int) -> Sender:
		if not pair_keys.has(peer_net_id) or count >= 0xFFFFFFFF:
			return null
		count += 1
		return Sender.new(pair_keys[peer_net_id], cipher, net_id, peer_net_id, BrainCloudDirectPacket.make_epoch(prefix, count))

	func sender_for(peer_net_id: int) -> Sender:
		if not senders.has(peer_net_id):
			var s := _new_sender(peer_net_id)
			if s == null:
				return null
			senders[peer_net_id] = s
		return senders[peer_net_id]

	## A new sender in a new epoch, e.g. on a resume; retires the old one.
	func restart_sender(peer_net_id: int) -> Sender:
		var replacement := _new_sender(peer_net_id)
		if replacement == null:
			return null
		if senders.has(peer_net_id):
			senders[peer_net_id].retire()
		senders[peer_net_id] = replacement
		return replacement

	func clear() -> void:
		for s in senders.values():
			s.retire()
		for r in receivers.values():
			r.wipe()
		pair_keys = {}
		senders = {}
		receivers = {}

## A Session, or a String saying why not. pair_keys maps each peer's net id to its 16-byte pair key.
static func new_session(cipher: String, net_id: int, pair_keys: Dictionary, prefix: PackedByteArray = PackedByteArray()) -> Variant:
	if not is_supported(cipher):
		return "unsupported cipher: " + cipher
	if not is_net_id(net_id):
		return "net id " + str(net_id)
	var seen := {}
	for peer in pair_keys:
		if not is_net_id(peer):
			return "net id " + str(peer)
		if peer == net_id:
			return "this player is not its own peer: net id " + str(net_id)
		var key: PackedByteArray = pair_keys[peer]
		if key.size() != PAIR_KEY_LENGTH:
			return "a pair key must be 16 bytes"
		if seen.has(key.hex_encode()):
			return "two peers were given the same pair key"
		seen[key.hex_encode()] = true
	if pair_keys.is_empty():
		return "an attempt needs at least one peer"
	var s := Session.new()
	s.cipher = cipher
	s.net_id = net_id
	s.prefix = prefix if prefix.size() == 4 else random_prefix()
	s.pair_keys = pair_keys.duplicate()
	return s
