# Direct connect, offline: the C# TestDirectCrypto vectors, STUN, ROOM_READY, and two players
# through the attempt and the mesh over loopback. The live network report is in direct_connect_test.gd.
extends RefCounted

const HMAC := "hmac-sha256"
const CHACHA := "chacha20-poly1305"
const EPOCH_HEX := "1011121314151617"
const KEY_0_TO_1 := "2204a6dd79af04b43d319cab844520fd9406438526448b81e075b7198e9e45c1"
const KEY_1_TO_0 := "4ffdc8cbd25c2fd112b06daae019d3871bab182bbd2d35562ed4304483feb29f"
const KEY_3_TO_7 := "2ccba3754420ea1da0c41b9b6bf6525dc83c3852878cfc6f0f8e9ff8ff791773"
const KEY_0_TO_1_OTHER_EPOCH := "c13baac947ab539a2a24c90ab1522c86f9112d6e40e35310d193df201d7fff75"
const KEY_HMAC_0_TO_1 := "0c3cf0a6686f46f4848d36128969a1bc1ca024809751e8ba972b2d4f42552732"
const PUNCH_DATAGRAM := "b100011011121314151617000000000000000519918d80a24f673f459f5f353173c9685a6e6e2e40"
const PUNCH_DATAGRAM_HMAC := "b100011011121314151617000000000000000510000000018b81b3f2d111c7a9e48463375ac28c13"

var _bc: BCTest

static func H(hex: String) -> PackedByteArray:
	return hex.hex_decode()

static func seq(start: int, n: int) -> PackedByteArray:
	var b := PackedByteArray()
	for i in n:
		b.append((start + i) & 0xFF)
	return b

func run(bc: BCTest) -> void:
	_bc = bc
	var chacha = load("res://extras/direct-encryption/DirectChaCha20Poly1305.gd")
	BrainCloudDirectPacket.set_chacha20_poly1305(chacha.new() if chacha != null else null)
	test_crypto()
	test_chacha()
	test_packet_vectors()
	test_packet_refusals()
	test_sender_receiver()
	test_replay_window()
	test_stun()
	test_room_ready()
	test_mask()
	test_reliable_channel()
	for cipher in [HMAC, CHACHA]:
		await test_two_players(cipher)
	# Back to whatever is installed in the SDK
	BrainCloudDirectPacket._chacha_loaded = false
	BrainCloudDirectPacket._chacha = null

func test_crypto() -> void:
	_bc.begin_test("direct_crypto_known_answers")
	_bc.expect_eq(BrainCloudDirectPacket.sha256("abc".to_utf8_buffer()).hex_encode(), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
	_bc.expect_eq(BrainCloudDirectPacket.hmac(seq(0x0b, 0).duplicate() + _rep(0x0b, 20), "Hi There".to_utf8_buffer()).hex_encode(),
		"b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7")
	_bc.expect_eq(BrainCloudDirectPacket.hmac("Jefe".to_utf8_buffer(), "what do ya want for nothing?".to_utf8_buffer()).hex_encode(),
		"5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
	_bc.expect_eq(BrainCloudDirectPacket.hkdf(H("000102030405060708090a0b0c"), _rep(0x0b, 22), H("f0f1f2f3f4f5f6f7f8f9"), 42).hex_encode(),
		"3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865")
	_bc.expect_eq(BrainCloudDirectPacket.hkdf(PackedByteArray(), _rep(0x0b, 22), PackedByteArray(), 42).hex_encode(),
		"8da4e775a563c18f715f802a063c5a31b8a11f5c5ee1879ec3454e5f3c738d2d9d201395faa4b61a96c8")

func _rep(b: int, n: int) -> PackedByteArray:
	var out := PackedByteArray()
	out.resize(n)
	out.fill(b)
	return out

func test_chacha() -> void:
	_bc.begin_test("direct_chacha20_poly1305")
	var c = BrainCloudDirectPacket.chacha20_poly1305()
	_bc.expect_true(c != null, "the extras cipher loads")
	if c == null:
		return
	_bc.expect_eq(c.poly1305(H("85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b"), "Cryptographic Forum Research Group".to_utf8_buffer()).hex_encode(),
		"a8061dc1305136c6c22b8baf0c0127a9")
	var pt := "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.".to_utf8_buffer()
	var sealed: PackedByteArray = c.seal(H("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f"), H("070000004041424344454647"), H("50515253c0c1c2c3c4c5c6c7"), pt)
	_bc.expect_eq(sealed.hex_encode(), "d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d63dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b3692ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc3ff4def08e4b7a9de576d26586cec64b6116" + "1ae10b594f09e26a7e902ecbd0600691")
	var key := seq(1, 32)
	var nonce := seq(100, 12)
	var aad := seq(200, 7)
	var s2: PackedByteArray = c.seal(key, nonce, aad, seq(50, 40))
	_bc.expect_eq(c.open(key, nonce, aad, s2), seq(50, 40))
	var refused := true
	for i in s2.size():
		var changed := s2.duplicate()
		changed[i] = (changed[i] + 1) & 0xFF
		if c.open(key, nonce, aad, changed) != null:
			refused = false
	_bc.expect_true(refused, "any changed byte is refused")

func test_packet_vectors() -> void:
	_bc.begin_test("direct_packet_fixed_values")
	var pair_key := seq(0, 16)
	var epoch := H(EPOCH_HEX)
	var punch := PackedByteArray([16, 0, 0, 0, 1])
	_bc.expect_eq(BrainCloudDirectPacket.derive_key(pair_key, CHACHA, 0, 1, epoch).hex_encode(), KEY_0_TO_1)
	_bc.expect_eq(BrainCloudDirectPacket.derive_key(pair_key, CHACHA, 1, 0, epoch).hex_encode(), KEY_1_TO_0)
	_bc.expect_eq(BrainCloudDirectPacket.derive_key(pair_key, CHACHA, 3, 7, epoch).hex_encode(), KEY_3_TO_7)
	_bc.expect_eq(BrainCloudDirectPacket.derive_key(pair_key, CHACHA, 0, 1, seq(0x20, 8)).hex_encode(), KEY_0_TO_1_OTHER_EPOCH)
	_bc.expect_eq(BrainCloudDirectPacket.derive_key(pair_key, HMAC, 0, 1, epoch).hex_encode(), KEY_HMAC_0_TO_1)
	_bc.expect_eq(BrainCloudDirectPacket.seal(CHACHA, H(KEY_0_TO_1), 0, 1, epoch, 5, punch).hex_encode(), PUNCH_DATAGRAM)
	_bc.expect_eq(BrainCloudDirectPacket.seal(HMAC, H(KEY_HMAC_0_TO_1), 0, 1, epoch, 5, punch).hex_encode(), PUNCH_DATAGRAM_HMAC)
	_bc.expect_eq(BrainCloudDirectPacket.open(HMAC, H(KEY_HMAC_0_TO_1), 0, 1, H(PUNCH_DATAGRAM_HMAC)), punch)
	_bc.expect_eq(BrainCloudDirectPacket.open(CHACHA, H(KEY_0_TO_1), 0, 1, H(PUNCH_DATAGRAM)), punch)
	var d := BrainCloudDirectPacket.seal(HMAC, H(KEY_HMAC_0_TO_1), 0, 1, epoch, 0x0102030405060708, PackedByteArray())
	_bc.expect_eq(d.slice(0, 19).hex_encode(), "b10001" + EPOCH_HEX + "0102030405060708")

	_bc.begin_test("direct_packet_full_size_fixed_values")
	var packet := PackedByteArray([2, 0xd1, 0x23, 0x40, 0, 0, 0, 0, 0])
	for i in 1024:
		packet.append(i % 256)
	var cases := [
		[HMAC, "92f1d6b388acb8089b2bc4875aae5d1e805a59a85311f88d4c2fc11acefccae9", "e6be093c0d74a1aa68484a5b009c2279"],
		[CHACHA, "6e7704334254948a33fc33d70fce8ff6e9f6da23bbe812ee28b0d05012b5e1dc", "af8efa21e96fc8e5d60c9bf5d1974461"],
	]
	for c in cases:
		var key := BrainCloudDirectPacket.derive_key(pair_key, c[0], 0, 1, epoch)
		var full := BrainCloudDirectPacket.seal(c[0], key, 0, 1, epoch, 0x0102030405060708, packet)
		_bc.expect_eq(full.size(), 1068)
		_bc.expect_eq(BrainCloudDirectPacket.sha256(full).hex_encode(), c[1], c[0])
		_bc.expect_eq(full.slice(full.size() - 16).hex_encode(), c[2], c[0])
		_bc.expect_eq(BrainCloudDirectPacket.open(c[0], key, 0, 1, full), packet)

func test_packet_refusals() -> void:
	_bc.begin_test("direct_packet_refuses_other_ids_keys_and_changes")
	var pair_key := seq(0, 16)
	var epoch := H(EPOCH_HEX)
	var punch := PackedByteArray([16, 0, 0, 0, 1])
	for cipher in [HMAC, CHACHA]:
		var k01 := BrainCloudDirectPacket.derive_key(pair_key, cipher, 0, 1, epoch)
		var d := BrainCloudDirectPacket.seal(cipher, k01, 0, 1, epoch, 5, punch)
		_bc.expect_eq(BrainCloudDirectPacket.open(cipher, k01, 0, 2, d), null)
		_bc.expect_eq(BrainCloudDirectPacket.open(cipher, k01, 3, 1, d), null)
		_bc.expect_eq(BrainCloudDirectPacket.open(cipher, BrainCloudDirectPacket.derive_key(pair_key, cipher, 1, 0, epoch), 0, 1, d), null)
		var refused := true
		for i in d.size():
			var changed := d.duplicate()
			changed[i] ^= 1
			if BrainCloudDirectPacket.open(cipher, k01, 0, 1, changed) != null:
				refused = false
		_bc.expect_true(refused, cipher + ": any changed byte is refused")
	_bc.expect_true(BrainCloudDirectPacket.derive_key(pair_key, "aes-128-gcm", 0, 1, epoch).is_empty())
	_bc.expect_true(BrainCloudDirectPacket.derive_key(seq(0, 4), HMAC, 0, 1, epoch).is_empty())
	_bc.expect_true(BrainCloudDirectPacket.derive_key(pair_key, HMAC, 0, 256, epoch).is_empty())
	var most := BrainCloudDirectPacket.MAX_DATAGRAM_LENGTH - BrainCloudDirectPacket.OVERHEAD
	_bc.expect_eq(BrainCloudDirectPacket.seal(HMAC, H(KEY_HMAC_0_TO_1), 0, 1, epoch, 0, _rep(0, most)).size(), BrainCloudDirectPacket.MAX_DATAGRAM_LENGTH)
	_bc.expect_true(BrainCloudDirectPacket.seal(HMAC, H(KEY_HMAC_0_TO_1), 0, 1, epoch, 0, _rep(0, most + 1)).is_empty())
	_bc.expect_true(BrainCloudDirectPacket.new_session(HMAC, 0, {1: pair_key, 2: pair_key}) is String, "a shared pair key")
	_bc.expect_true(BrainCloudDirectPacket.new_session(HMAC, 0, {0: pair_key}) is String, "itself")
	_bc.expect_true(BrainCloudDirectPacket.new_session(HMAC, 0, {}) is String, "no peers")

func test_sender_receiver() -> void:
	_bc.begin_test("direct_sender_receiver_each_once_and_only_forward")
	var pair_key := seq(0, 16)
	var punch := PackedByteArray([16, 0, 0, 0, 1])
	for cipher in [HMAC, CHACHA]:
		var prefix := seq(0xA0, 4)
		var r := BrainCloudDirectPacket.Receiver.new(pair_key, cipher, 0, 1)
		var s1 := BrainCloudDirectPacket.Sender.new(pair_key, cipher, 0, 1, BrainCloudDirectPacket.make_epoch(prefix, 1))
		var a := s1.seal(punch)
		var b := s1.seal(punch)
		_bc.expect_eq(r.open(b), punch, "out of order is fine")
		_bc.expect_eq(r.open(a), punch)
		_bc.expect_eq(r.open(a), null, "a repeat")
		var s2 := BrainCloudDirectPacket.Sender.new(pair_key, cipher, 0, 1, BrainCloudDirectPacket.make_epoch(prefix, 2))
		_bc.expect_eq(r.open(s2.seal(punch)), punch, "a later epoch")
		_bc.expect_eq(r.open(s1.seal(punch)), null, "an earlier epoch")
		var other := BrainCloudDirectPacket.Sender.new(pair_key, cipher, 0, 1, BrainCloudDirectPacket.make_epoch(seq(0xB0, 4), 9))
		_bc.expect_eq(r.open(other.seal(punch)), null, "another prefix")
	var s = BrainCloudDirectPacket.new_session(HMAC, 0, {1: pair_key, 2: seq(1, 16)})
	var first = s.sender_for(1)
	var restarted = s.restart_sender(1)
	_bc.expect_true(first.seal(punch).is_empty(), "a retired sender seals nothing")
	_bc.expect_true(BrainCloudDirectPacket.epoch_count(restarted.epoch) > BrainCloudDirectPacket.epoch_count(first.epoch))

func test_replay_window() -> void:
	_bc.begin_test("direct_replay_window")
	var w := BrainCloudDirectPacket.ReplayWindow.new()
	_bc.expect_true(w.is_new(0))
	w.accept(0)
	_bc.expect_false(w.is_new(0))
	w.accept(10)
	_bc.expect_true(w.is_new(5))
	w.accept(5)
	_bc.expect_false(w.is_new(5))
	w.accept(100)
	_bc.expect_false(w.is_new(100 - 64), "too old")
	_bc.expect_true(w.is_new(100 - 63), "oldest in the window")

func test_stun() -> void:
	_bc.begin_test("direct_stun_request_and_response")
	var tx := seq(1, 12)
	var req := BrainCloudDirectStun.build_request(tx, "abcde".to_utf8_buffer())
	_bc.expect_eq(req.size(), 20 + 4 + 8)
	_bc.expect_eq(req.slice(0, 4).hex_encode(), "00010000".substr(0, 4) + "000c")
	# Binding success with XOR-MAPPED-ADDRESS 203.0.113.5:40000 and a FINGERPRINT
	var port := 40000 ^ 0x2112
	var ip := [203 ^ 0x21, 0 ^ 0x12, 113 ^ 0xA4, 5 ^ 0x42]
	var attrs := PackedByteArray([0x00, 0x20, 0x00, 0x08, 0, 1, (port >> 8) & 0xFF, port & 0xFF]) + PackedByteArray(ip)
	var msg := BrainCloudDirectPacket.u16(0x0101) + BrainCloudDirectPacket.u16(attrs.size() + 8) + BrainCloudDirectPacket.u32(0x2112A442) + tx + attrs
	var fp_at := msg.size()
	msg += PackedByteArray([0x80, 0x28, 0, 4, 0, 0, 0, 0])
	var fp := BrainCloudDirectStun.fingerprint(msg, fp_at)
	msg[fp_at + 4] = (fp >> 24) & 0xFF
	msg[fp_at + 5] = (fp >> 16) & 0xFF
	msg[fp_at + 6] = (fp >> 8) & 0xFF
	msg[fp_at + 7] = fp & 0xFF
	var r := BrainCloudDirectStun.parse_response(msg, tx)
	_bc.expect_eq(r.get("ip"), "203.0.113.5")
	_bc.expect_eq(r.get("port"), 40000)
	msg[fp_at + 7] ^= 1
	_bc.expect_true(BrainCloudDirectStun.parse_response(msg, tx).has("error"), "a bad FINGERPRINT is refused")
	_bc.expect_true(BrainCloudDirectStun.parse_response(msg, seq(2, 12)).has("error"), "another transaction is refused")
	_bc.expect_eq(BrainCloudDirectStun.classify_mapping([{"ip": "1.2.3.4", "port": 5}, {"ip": "1.2.3.4", "port": 5}]), "eim")
	_bc.expect_eq(BrainCloudDirectStun.classify_mapping([{"ip": "1.2.3.4", "port": 5}, {"ip": "1.2.3.4", "port": 6}]), "apdm")
	_bc.expect_eq(BrainCloudDirectStun.classify_mapping([{"ip": "1.2.3.4", "port": 5}, {"error": "x"}]), "unknown")
	var info := BrainCloudDirectNatProbe.nat_info({"mapping": "eim", "udp": true, "public": {"ip": "1.2.3.4"}})
	_bc.expect_false(JSON.stringify(info).contains("1.2.3.4"), "natInfo never holds an address")

func test_room_ready() -> void:
	_bc.begin_test("direct_room_ready_resolve")
	var direct := {"operation": "ROOM_READY", "data": {"lobbyId": "L1", "connectData": {"type": "direct"}}}
	var r := BrainCloudRelay.resolve_room_ready("udp", false, direct)
	_bc.expect_eq(r.get("connection_type"), "direct")
	_bc.expect_eq(r.options.lobbyId, "L1")
	var relay := {"lobbyId": "L2", "passcode": "pc", "connectData": {"address": "1.2.3.4", "ports": {"ws": 9100.0, "tcp": 9101.0, "udp": 9102.0}, "secureUrl": "wss://relay.example/x"}}
	r = BrainCloudRelay.resolve_room_ready("udp", false, relay)
	_bc.expect_eq(r.get("connection_type"), "udp")
	_bc.expect_eq(r.options.port, 9102)
	r = BrainCloudRelay.resolve_room_ready("ws", true, relay)
	_bc.expect_eq(r.options.host, "wss://relay.example/x")
	_bc.expect_eq(r.options.port, 0)
	r = BrainCloudRelay.resolve_room_ready("ws", false, {"lobbyId": "L", "passcode": "p", "connectData": {"address": "h", "ports": {"gamelift": 7777.0}}})
	_bc.expect_eq(r.get("connection_type"), "ws")
	_bc.expect_eq(r.options.port, 7777)
	_bc.expect_true(BrainCloudRelay.resolve_room_ready("udp", false, {"operation": "MEMBER_JOIN", "data": {}}).has("error"))
	_bc.expect_true(BrainCloudRelay.resolve_room_ready("udp", false, {"lobbyId": "L"}).has("error"))
	_bc.expect_true(BrainCloudRelay.resolve_room_ready("udp", false, {"lobbyId": "L", "connectData": {"address": "h", "ports": {"udp": 1.0}}}).has("error"), "no passcode")
	_bc.expect_true(BrainCloudRelay.resolve_room_ready("tcp", false, {"lobbyId": "L", "passcode": "p", "connectData": {"address": "h", "ports": {"udp": 1.0}}}).get("error", "").contains("offers no tcp"))
	_bc.expect_eq(BrainCloudRelay.resolve_room_ready("udp", false, JSON.stringify(direct)).get("connection_type"), "direct", "JSON text")

func test_mask() -> void:
	_bc.begin_test("direct_player_mask_matches_the_relay")
	_bc.expect_eq(BrainCloudDirectMesh.encode_player_mask(1).hex_encode(), "800000000000")
	_bc.expect_eq(BrainCloudDirectMesh.encode_player_mask(1 << 39).hex_encode(), "000000000100")
	var all := BrainCloudDirectMesh.encode_player_mask((1 << 40) - 1)
	_bc.expect_eq(all.hex_encode(), "ffffffffff00")
	_bc.expect_true(BrainCloudDirectMesh.mask_has(all, 0) and BrainCloudDirectMesh.mask_has(all, 39))
	_bc.expect_false(BrainCloudDirectMesh.mask_has(BrainCloudDirectMesh.encode_player_mask(1 << 3), 4))
	_bc.expect_eq(BrainCloudDirectMesh.profile_id_of("app:profile-1:conn"), "profile-1")

func test_reliable_channel() -> void:
	_bc.begin_test("direct_reliable_channel_orders_and_drops_repeats")
	var ch := BrainCloudDirectReliableChannel.new()
	var got := []
	var deliver := func(_n: int, p: PackedByteArray) -> void: got.append(p[9])
	var mask := BrainCloudDirectMesh.encode_player_mask(1)
	mask[5] = 2
	var mk := func(id: int, v: int) -> PackedByteArray:
		var rh := 0xC000 | id
		return PackedByteArray([2, rh >> 8, rh & 0xFF]) + mask + PackedByteArray([v])
	ch.receive(mk.call(1, 11), deliver)
	ch.receive(mk.call(0, 10), deliver)
	ch.receive(mk.call(0, 10), deliver)
	ch.receive(mk.call(2, 12), deliver)
	_bc.expect_eq(got, [10, 11, 12])
	_bc.expect_true(BrainCloudDirectReliableChannel.packet_le(0xFFF, 0), "wraps")

# ── Two players, attempt then mesh, over loopback ───────────────────────────

class FakePlayer:
	var name: String
	var cx_id: String
	var probe: BrainCloudDirectNatProbe
	var connector: BrainCloudDirectConnector
	var mesh: BrainCloudDirectMesh
	var system: Array = []
	var relay: Array = []
	var requests: Array = []

func _player(name: String, cx_id: String) -> FakePlayer:
	var p := FakePlayer.new()
	p.name = name
	p.cx_id = cx_id
	p.probe = BrainCloudDirectNatProbe.new(null)
	p.probe.enabled = true
	p.connector = BrainCloudDirectConnector.new(null, p.probe)
	p.connector.local_addresses_for_tests = func() -> Array: return ["127.0.0.1"]
	p.connector.send_for_tests = func(service: String, op: String, data: Dictionary, cb: Callable) -> void:
		p.requests.append({"service": service, "op": op, "data": data})
		cb.call({"status": 200, "data": {}})
	return p

func _pump(players: Array, done: Callable, ms: int) -> bool:
	var until := Time.get_ticks_msec() + ms
	while Time.get_ticks_msec() < until:
		for p in players:
			p.connector.update()
			if p.mesh != null:
				p.mesh.update(Time.get_ticks_msec())
		if done.call():
			return true
		OS.delay_msec(2)
	return false

func test_two_players(cipher: String) -> void:
	_bc.begin_test("direct_two_players_over_loopback_" + cipher)
	var a := _player("A", "app:pa:ca")
	var b := _player("B", "app:pb:cb")
	var keys := {"ab": Marshalls.raw_to_base64(seq(7, 16))}
	for p in [a, b]:
		var me := 0 if p == a else 1
		var other: FakePlayer = b if p == a else a
		var msg := {"service": "lobby", "operation": "DIRECT_CONNECT", "data": {
			"lobbyId": "L1", "ownerCxId": a.cx_id, "cipher": cipher, "timeoutSecs": 10.0, "netId": float(me),
			"peers": [{"cxId": other.cx_id, "netId": float(1 - me), "pairKey": keys.ab}]}}
		_bc.expect_false(p.connector.filter_event(msg), "DIRECT_CONNECT goes on to the game")
		_bc.expect_false(msg.data.peers[0].has("pairKey"), "without its pair key")
	# Each player's addresses reach the other, as the server relays them
	var exchanged := func() -> bool:
		for p in [a, b]:
			var other: FakePlayer = b if p == a else a
			for r in p.requests:
				if r.op == "SEND_DIRECT_CONNECT_CANDIDATES" and not r.has("sent"):
					r.sent = true
					var kept := other.connector.filter_event({"service": "lobby", "operation": "DIRECT_CONNECT_CANDIDATES",
						"data": {"lobbyId": "L1", "cxId": p.cx_id, "candidates": r.data.candidates}})
					_bc.expect_true(kept, "candidates stay in the library")
		return a.connector.state == "Connected" and b.connector.state == "Connected"
	_bc.expect_true(_pump([a, b], exchanged, 5000), "both reach each other (A %s, B %s)" % [a.connector.state, b.connector.state])
	var result: Dictionary = a.requests.filter(func(r): return r.op == "DIRECT_CONNECT_RESULT")[0].data
	_bc.expect_eq(result.peers, {b.cx_id: true})

	for p in [a, b]:
		p.connector.filter_event({"service": "lobby", "operation": "ROOM_READY", "data": {"lobbyId": "L1", "connectData": {"type": "direct"}}})
		var connection = p.connector.take_connection("L1")
		_bc.expect_true(connection != null, p.name + " takes the connection")
		p.mesh = BrainCloudDirectMesh.new(connection, p.cx_id,
			func(m: Dictionary) -> void: p.system.append(m),
			func(n: int, packet: PackedByteArray) -> void: p.relay.append(packet.slice(9).get_string_from_utf8()),
			null)
		p.mesh.send_for_tests = func(_s, _o, _d, cb: Callable) -> void: cb.call({"status": 200})
		p.mesh.start(Time.get_ticks_msec())
	var both_connected := func() -> bool:
		return a.system.filter(func(m): return m.op == "CONNECT").size() == 2 and b.system.filter(func(m): return m.op == "CONNECT").size() == 2
	_bc.expect_true(_pump([a, b], both_connected, 3000), "each sees both CONNECTs")
	for i in 20:
		a.mesh.send_relay(("from A %d" % i).to_utf8_buffer(), 1 << 1, true, true, 0, Time.get_ticks_msec())
		b.mesh.send_relay(("from B %d" % i).to_utf8_buffer(), (1 << 40) - 1, i % 2 == 0, false, 2, Time.get_ticks_msec())
	_bc.expect_true(_pump([a, b], func() -> bool: return a.relay.size() >= 10 and b.relay.size() >= 30, 3000), "relay traffic both ways")
	_bc.expect_eq(b.relay.filter(func(s): return s.begins_with("from A")).size(), 20, "B got all of A's, in order")
	_bc.expect_eq(b.relay.filter(func(s): return s.begins_with("from A"))[19], "from A 19")
	_bc.expect_eq(b.relay.filter(func(s): return s.begins_with("from B")).size(), 20, "B's own echo")
	_pump([a, b], func() -> bool: return a.mesh.round_trip_ms() >= 0 and b.mesh.round_trip_ms() >= 0, 2000)
	_bc.expect_true(a.mesh.round_trip_ms() >= 0, "A measured a round trip")
	_bc.expect_eq(b.mesh.end_match({"op": "END_MATCH"}, Time.get_ticks_msec()), "only the owner may end the match")
	_bc.expect_eq(a.mesh.end_match({"op": "END_MATCH", "reason": "done"}, Time.get_ticks_msec()), "")
	_bc.expect_true(_pump([a, b], func() -> bool: return b.system.any(func(m): return m.op == "END_MATCH"), 2000), "END_MATCH reaches B")
	for p in [a, b]:
		p.mesh.close_now()
