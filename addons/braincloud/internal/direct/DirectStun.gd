# Minimal STUN (RFC 8489) Binding client, as the C# StunClient. The brainCloud STUN service takes its
# token as the first and only attribute. Probes are non-blocking: feed datagrams in, call update.
class_name BrainCloudDirectStun
extends RefCounted

const HEADER_LENGTH := 20
const MAGIC_COOKIE := 0x2112A442
const BINDING_REQUEST := 0x0001
const BINDING_SUCCESS := 0x0101
const ATTR_XOR_MAPPED_ADDRESS := 0x0020
const ATTR_FINGERPRINT := 0x8028
const ATTR_TOKEN := 0xBC01
const MAPPING_EIM := "eim"
const MAPPING_APDM := "apdm"
const MAPPING_UNKNOWN := "unknown"

static var _crc: PackedInt64Array = PackedInt64Array()

static func _read_u16(b: PackedByteArray, i: int) -> int:
	return (b[i] << 8) | b[i + 1]

## A Binding request; the token attribute is padded to 4 bytes, its length field unpadded.
static func build_request(transaction_id: PackedByteArray, token: PackedByteArray) -> PackedByteArray:
	var body := PackedByteArray()
	if not token.is_empty():
		body = BrainCloudDirectPacket.u16(ATTR_TOKEN) + BrainCloudDirectPacket.u16(token.size()) + token
		while body.size() % 4 != 0:
			body.append(0)
	return BrainCloudDirectPacket.u16(BINDING_REQUEST) + BrainCloudDirectPacket.u16(body.size()) \
		+ BrainCloudDirectPacket.u32(MAGIC_COOKIE) + transaction_id + body

## The FINGERPRINT value for the first length bytes of a message.
static func fingerprint(msg: PackedByteArray, length: int) -> int:
	if _crc.is_empty():
		_crc.resize(256)
		for i in 256:
			var c := i
			for _k in 8:
				c = ((c >> 1) ^ 0xEDB88320) if (c & 1) != 0 else (c >> 1)
			_crc[i] = c
	var c := 0xFFFFFFFF
	for i in length:
		c = _crc[(c ^ msg[i]) & 0xFF] ^ (c >> 8)
	return (c ^ 0xFFFFFFFF ^ 0x5354554E) & 0xFFFFFFFF

## {ip, port} of the mapped address in a Binding success response, or {error}.
static func parse_response(msg: PackedByteArray, transaction_id: PackedByteArray) -> Dictionary:
	var n := msg.size()
	if n < HEADER_LENGTH:
		return {"error": "shorter than a STUN header"}
	if _read_u16(msg, 0) != BINDING_SUCCESS:
		return {"error": "not a Binding success response"}
	if BrainCloudDirectPacket.read_u32(msg, 4) != MAGIC_COOKIE:
		return {"error": "magic cookie missing"}
	if _read_u16(msg, 2) != n - HEADER_LENGTH:
		return {"error": "length field does not match the datagram"}
	if msg.slice(8, 20) != transaction_id:
		return {"error": "transaction id does not match the request"}
	var ip := ""
	var port := 0
	var p := HEADER_LENGTH
	while p + 4 <= n:
		var t := _read_u16(msg, p)
		var len := _read_u16(msg, p + 2)
		var v := p + 4
		if v + len > n:
			return {"error": "attribute runs past the end of the message"}
		if t == ATTR_XOR_MAPPED_ADDRESS and len >= 8:
			# IPv4 only (family 1): the socket is IPv4
			if msg[v + 1] == 1:
				port = _read_u16(msg, v + 2) ^ 0x2112
				ip = "%d.%d.%d.%d" % [msg[v + 4] ^ 0x21, msg[v + 5] ^ 0x12, msg[v + 6] ^ 0xA4, msg[v + 7] ^ 0x42]
		elif t == ATTR_FINGERPRINT and len == 4:
			if BrainCloudDirectPacket.read_u32(msg, v) != fingerprint(msg, v - 4):
				return {"error": "FINGERPRINT does not match"}
		p = v + len + (4 - len % 4) % 4
	if ip.is_empty():
		return {"error": "no XOR-MAPPED-ADDRESS in the response"}
	return {"ip": ip, "port": port}

## eim when every answer saw the same public address, apdm when not, unknown with fewer than two.
static func classify_mapping(results: Array) -> String:
	var first := ""
	var answered := 0
	var same := true
	for r in results:
		if r.has("ip"):
			answered += 1
			var key := "%s:%d" % [r.ip, r.port]
			if first.is_empty():
				first = key
			elif first != key:
				same = false
	if answered < 2:
		return MAPPING_UNKNOWN
	return MAPPING_EIM if same else MAPPING_APDM

# ── Probe: every server from one socket, resent with doubling timeouts ──────

class Probe:
	var udp: PacketPeerUDP
	var servers: Array      # [[ip, port], ...]
	var token: PackedByteArray
	var attempts: int
	var timeout: int
	var attempt := 0
	var deadline := 0
	var pending := {}       # transaction id hex -> server index
	var results := {}       # server index -> {ip, port} | {error}
	var send_errors := {}
	var answered := 0
	var done := false

	func _init(p_udp: PacketPeerUDP, p_servers: Array, p_token: PackedByteArray, p_attempts: int, first_timeout_ms: int) -> void:
		udp = p_udp
		servers = p_servers
		token = p_token
		attempts = p_attempts
		timeout = first_timeout_ms
		done = servers.is_empty()

	func _send(now_ms: int) -> int:
		attempt += 1
		var sent := 0
		for i in servers.size():
			if not results.has(i):
				var tx := BrainCloudDirectPacket.random_bytes(12)
				pending[tx.hex_encode()] = i
				udp.set_dest_address(servers[i][0], servers[i][1])
				var err := udp.put_packet(BrainCloudDirectStun.build_request(tx, token))
				if err == OK:
					send_errors.erase(i)
					sent += 1
				else:
					send_errors[i] = error_string(err)
		deadline = now_ms + timeout
		timeout *= 2
		return sent

	## Takes a datagram if it answers one of this probe's requests.
	func on_datagram(data: PackedByteArray) -> bool:
		if data.size() < BrainCloudDirectStun.HEADER_LENGTH:
			return false
		var tx := data.slice(8, 20)
		var i: int = pending.get(tx.hex_encode(), -1)
		if i < 0 or results.has(i):
			return false
		results[i] = BrainCloudDirectStun.parse_response(data, tx)
		answered += 1
		if answered >= servers.size():
			done = true
		return true

	## Reads the probe's own socket; for a socket nothing else reads.
	func receive() -> void:
		var n := 0
		while n < 64 and udp.get_available_packet_count() > 0:
			on_datagram(udp.get_packet())
			n += 1

	## True once finished.
	func update(now_ms: int) -> bool:
		if done:
			return true
		if attempt == 0 or now_ms >= deadline:
			if attempt >= attempts:
				done = true
				return true
			while attempt < attempts and _send(now_ms) == 0:
				deadline = now_ms
			if attempt >= attempts and deadline <= now_ms:
				done = true
		return done

	## One entry per server, in order: {ip, port} or {error, no_route}.
	func get_results() -> Array:
		var out := []
		for i in servers.size():
			if results.has(i):
				out.append(results[i])
			elif send_errors.has(i):
				var e: String = send_errors[i]
				var lower := e.to_lower()
				out.append({"error": "could not send to it: " + e,
					"no_route": lower.contains("unreachable") or lower.contains("unavailable") or lower.contains("not supported")})
			else:
				out.append({"error": "no reply after %d attempts" % attempts})
		return out

static func new_probe(udp: PacketPeerUDP, servers: Array, token: PackedByteArray, attempts: int = 3, first_timeout_ms: int = 400) -> Probe:
	return Probe.new(udp, servers, token, attempts, first_timeout_ms)
