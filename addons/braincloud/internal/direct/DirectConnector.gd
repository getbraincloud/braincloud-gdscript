# This player's part in a lobby's direct connect attempt, as the C# DirectConnector: gather addresses,
# exchange them, punch every peer, report which were reached. Pumped from update(); no threads.
class_name BrainCloudDirectConnector
extends RefCounted

const NONE := "None"
const GATHERING := "Gathering"
const PUNCHING := "Punching"
const CONNECTED := "Connected"
const FAILED := "Failed"

const PUNCH := 16
const PUNCH_ACK := 17
const CANDIDATE_HOST := "host"
const CANDIDATE_SRFLX := "srflx"
const PUNCH_INTERVAL_MS := 100
const REPORT_MARGIN_MS := 1000
const MIN_PUNCH_BUDGET_MS := 1000
const MAX_CANDIDATES := 16
const CONNECTED_IDLE_MS := 60000
const PUNCH_RECORD_MS := 5000
const TRIGGERED_PUNCHES := 5
const KEEP_MAPPING_MS := 5000
const MAX_PLAYERS := 40

const _PUNCH_DATAGRAM_LENGTH := BrainCloudDirectPacket.OVERHEAD + 5
const _MAX_EARLY_PEERS := 64
const _MAX_RECEIVES_PER_UPDATE := 256

## One peer in the attempt; handed over to the mesh.
class Peer:
	var cx_id: String
	var net_id: int
	var candidates: Array = []  # addresses
	var triggered := {}         # address key -> {addr, owed}
	var reached := false
	var round_trip_ms := -1
	var address = null          # {ip, port, key} once a datagram opened
	var address_from_datagram := false
	var address_epoch_count := 0
	var address_sequence := 0

	func _init(p_cx_id: String, p_net_id: int) -> void:
		cx_id = p_cx_id
		net_id = p_net_id

	func has_candidate(a: Dictionary) -> bool:
		for c in candidates:
			if c.key == a.key:
				return true
		return false

var client: BrainCloudClient
var probe: BrainCloudDirectNatProbe
var state := NONE
var attempt := 0
var lobby_id := ""
var owner_cx_id := ""
var lobby_owner_cx_id := ""
var peers := {}            # cxId -> Peer
var peers_by_net_id := {}  # netId -> Peer
var peer_count := 0
var unusable_peers: Array = []
var session = null         # BrainCloudDirectPacket.Session
var udp: PacketPeerUDP = null
var deadline_ms := 0
var connected_at_ms := 0
var last_punch_ms := 0
var last_keep_mapping_ms := 0
var reported := false
var room_ready := false
var keep_alive_rate_secs := 0
var handed_over_lobby_id := ""
var handed_over_owner = null  # {cx_id} shared with the mesh
var last_note := ""
## May trigger iOS's local network permission prompt
var include_local_addresses := not OS.has_feature("ios")
## Tests: replacements for the clock, requests and timings
var send_for_tests: Callable
var now_for_tests: Callable
var local_addresses_for_tests: Callable
var punch_budget_ms_for_tests := -1
var keep_mapping_ms_for_tests := -1
var punch_record_ms_for_tests := -1

var _early := {}           # cxId -> {lobby_id, addresses}
var _punches := {}         # id -> {peer, sent_at_ms}
var _next_punch_id := 0
var _gathering = null      # {probe, servers} while gathering

func _init(p_client: BrainCloudClient, p_probe: BrainCloudDirectNatProbe) -> void:
	client = p_client
	probe = p_probe

func now_ms() -> int:
	return now_for_tests.call() if now_for_tests.is_valid() else Time.get_ticks_msec()

func _log(msg: String) -> void:
	last_note = msg
	if client:
		client.log("Direct connect: " + msg)

static func is_ipv4(ip) -> bool:
	return ip is String and ip.is_valid_ip_address() and not ip.contains(":")

static func addr(ip: String, port: int) -> Dictionary:
	return {"ip": ip, "port": port, "key": "%s:%d" % [ip, port]}

static func _int(d, k: String, default: int) -> int:
	if not d is Dictionary:
		return default
	var v = d.get(k)
	if (v is float and v == floorf(v)) or v is int:
		return int(v)
	return default

static func _str(d, k: String) -> String:
	if not d is Dictionary:
		return ""
	var v = d.get(k)
	return v if v is String else ""

## Moves a peer's address only for a datagram later than the one it came from.
static func move_address(peer, from: Dictionary, epoch: PackedByteArray, sequence: int) -> void:
	var count := BrainCloudDirectPacket.epoch_count(epoch)
	if peer.address_from_datagram and (count < peer.address_epoch_count or (count == peer.address_epoch_count and sequence <= peer.address_sequence)):
		return
	peer.address = from
	peer.address_from_datagram = true
	peer.address_epoch_count = count
	peer.address_sequence = sequence

func ms_left() -> int:
	if state != GATHERING and state != PUNCHING:
		return -1
	return maxi(0, deadline_ms - now_ms())

static func is_direct_connect_event(operation: String) -> bool:
	return operation.to_upper().begins_with("DIRECT_CONNECT")

## Takes an RTT message before the game's callbacks; true means the library keeps it.
## A DIRECT_CONNECT passed on loses its pair keys.
func filter_event(msg: Dictionary) -> bool:
	if msg.get("service") != "lobby" or not msg.get("operation") is String:
		return false
	var op: String = msg.operation.to_upper()
	var data = msg.get("data")
	if not data is Dictionary:
		data = null
	if op == "ROOM_READY":
		on_room_ready(data)
		return false
	var direct := is_direct_connect_event(op)
	if (handed_over_owner != null or state == CONNECTED) and not direct:
		_note_lobby_owner(data)
		return false
	if not direct:
		return false
	if on_lobby_event(op, data):
		return true
	if op == "DIRECT_CONNECT" and data != null and data.get("peers") is Array:
		for peer in data.peers:
			if peer is Dictionary:
				peer.erase("pairKey")
	return false

func on_lobby_event(op: String, data) -> bool:
	if data == null:
		return false
	match op:
		"DIRECT_CONNECT":
			_on_direct_connect(data)
		"DIRECT_CONNECT_CANDIDATES":
			_on_candidates(data)
			return true
		"DIRECT_CONNECT_FAILED":
			if _str(data, "lobbyId") == lobby_id and state != NONE:
				_log("brainCloud gave the attempt up (%s); the lobby will use its server" % _str(data, "reason"))
				reported = true
				_fail()
	return false

func on_rtt_disconnected() -> void:
	if state == GATHERING or state == PUNCHING or state == CONNECTED:
		_fail()
	_early = {}

## A direct ROOM_READY for the reached attempt allows takeover; one naming a server closes the socket.
func on_room_ready(data) -> void:
	if data == null or state != CONNECTED or _str(data, "lobbyId") != lobby_id:
		return
	var cd = data.get("connectData")
	if cd is Dictionary and cd.get("type") == "direct":
		room_ready = true
		keep_alive_rate_secs = maxi(0, _int(cd, "keepAliveRateSecs", 0))
		connected_at_ms = now_ms()
	else:
		_log("the lobby is using a server after all; closing the attempt's socket")
		_fail()

## Hands over a reached attempt for p_lobby_id once its direct ROOM_READY has arrived; null otherwise.
func take_connection(p_lobby_id: String) -> Variant:
	if state != CONNECTED or not room_ready or p_lobby_id != lobby_id:
		return null
	var owner := {"cx_id": lobby_owner_cx_id if not lobby_owner_cx_id.is_empty() else owner_cx_id}
	var connection := {
		"lobby_id": lobby_id,
		"udp": udp,
		"session": session,
		"owner_cx_id": owner_cx_id,
		"peers": peers.values(),
		"keep_alive_rate_secs": keep_alive_rate_secs,
		"lobby_owner": owner,
		"resumed": false,
	}
	handed_over_lobby_id = lobby_id
	handed_over_owner = owner
	udp = null
	session = null
	_punches = {}
	state = NONE
	attempt += 1
	return connection

func _note_lobby_owner(data) -> void:
	var id := _str(data, "lobbyId")
	var owner := _str(data.get("lobby") if data != null else null, "ownerCxId")
	if id.is_empty() or owner.is_empty():
		return
	if handed_over_owner != null and id == handed_over_lobby_id:
		handed_over_owner.cx_id = owner
	if state == CONNECTED and id == lobby_id:
		lobby_owner_cx_id = owner

# ── DIRECT_CONNECT ──────────────────────────────────────────────────────────

func _on_direct_connect(data: Dictionary) -> void:
	_close()
	attempt += 1
	peers = {}
	peers_by_net_id = {}
	peer_count = 0
	_punches = {}
	reported = false
	room_ready = false
	keep_alive_rate_secs = 0
	lobby_id = _str(data, "lobbyId")
	owner_cx_id = _str(data, "ownerCxId")
	lobby_owner_cx_id = ""
	var cipher := _str(data, "cipher")
	var timeout_secs := _int(data, "timeoutSecs", 0)
	var my_net_id := _int(data, "netId", -1)

	var pair_keys := {}
	var every_peer_has_a_key := true
	unusable_peers = []
	var entries = data.get("peers")
	for entry in (entries if entries is Array else []):
		var cx_id := _str(entry, "cxId")
		var net_id := _int(entry, "netId", -1)
		if cx_id.is_empty() or net_id < 0 or net_id >= MAX_PLAYERS or peers.has(cx_id) or peers_by_net_id.has(net_id):
			if not cx_id.is_empty() and not peers.has(cx_id) and not unusable_peers.has(cx_id):
				unusable_peers.append(cx_id)
		else:
			var peer := Peer.new(cx_id, net_id)
			peers[cx_id] = peer
			peers_by_net_id[net_id] = peer
			peer_count += 1
			var key := Marshalls.base64_to_raw(_str(entry, "pairKey"))
			if key.size() == BrainCloudDirectPacket.PAIR_KEY_LENGTH:
				pair_keys[net_id] = key
			else:
				every_peer_has_a_key = false
	state = GATHERING

	var refusal := BrainCloudDirectNatProbe.unsupported_reason()
	if refusal.is_empty() and (probe == null or not probe.enabled):
		refusal = "direct connect is turned off"
	if refusal.is_empty() and lobby_id.is_empty():
		refusal = "DIRECT_CONNECT named no lobby"
	if refusal.is_empty() and peer_count == 0:
		refusal = "DIRECT_CONNECT named no peers"
	if refusal.is_empty() and not BrainCloudDirectPacket.is_supported(cipher):
		refusal = "this library does not support the cipher " + (cipher if not cipher.is_empty() else "(none)")
	if refusal.is_empty() and not every_peer_has_a_key:
		refusal = "a peer came without a usable pairKey"
	if refusal.is_empty() and (my_net_id < 0 or my_net_id >= MAX_PLAYERS):
		refusal = "this player's net id is not usable: %d" % my_net_id
	if refusal.is_empty() and not unusable_peers.is_empty():
		refusal = "a peer's net id is not usable"
	if refusal.is_empty():
		var s = BrainCloudDirectPacket.new_session(cipher, my_net_id, pair_keys)
		if s is String:
			refusal = "the attempt's details are not usable: " + s
		else:
			session = s
	if not refusal.is_empty():
		_log(refusal + ", so every peer is reported as not reached")
		_report()
		_fail()
		return

	var budget_ms := punch_budget_ms_for_tests if punch_budget_ms_for_tests >= 0 else maxi(MIN_PUNCH_BUDGET_MS, timeout_secs * 1000 - REPORT_MARGIN_MS)
	deadline_ms = now_ms() + budget_ms
	_log("lobby %s: net id %d, %d peer(s), cipher %s, %d ms to connect" % [lobby_id, my_net_id, peer_count, cipher, budget_ms])

	var socket := PacketPeerUDP.new()
	var err := socket.bind(0, "0.0.0.0")
	if err != OK:
		_log("could not open a UDP socket (%s), so every peer is reported as not reached" % error_string(err))
		_report()
		_fail()
		return
	udp = socket
	_gather()

func port() -> int:
	return udp.get_local_port() if udp != null else 0

## STUN for this socket's public address (the network test's was another socket's).
func _gather() -> void:
	_gathering = {"probe": null, "servers": []}
	var servers: Array = probe.stun_servers() if probe != null else []
	if not servers.is_empty():
		# One address is enough here: the mapping was classified by the network test
		_gathering.servers = servers
		_gathering.probe = BrainCloudDirectStun.new_probe(udp, [servers[0]], probe.stun_token, 2, 300)

## This machine's LAN-usable IPv4 addresses.
static func local_addresses() -> Array:
	var found := []
	for ip in IP.get_local_addresses():
		if is_ipv4(ip) and not found.has(ip) and not ip.begins_with("127.") and not ip.begins_with("169.254.") and not ip.begins_with("0."):
			found.append(ip)
	return found

func _finish_gathering() -> void:
	var g: Dictionary = _gathering
	if g.probe != null and not g.probe.update(now_ms()):
		return
	var public := {}
	var detail := ""
	if g.probe != null:
		var r: Dictionary = g.probe.get_results()[0]
		if r.has("ip"):
			public = r
		else:
			detail = r.get("error", "")
	var locals := []
	if include_local_addresses:
		locals = local_addresses_for_tests.call() if local_addresses_for_tests.is_valid() else local_addresses()
	_gathering = null

	var my_port := port()
	var mine := []
	if not public.is_empty():
		mine.append({"type": CANDIDATE_SRFLX, "ip": public.ip, "port": public.port})
	for ip in locals:
		if mine.size() >= MAX_CANDIDATES:
			break
		if not (not public.is_empty() and ip == public.ip and my_port == public.port):
			mine.append({"type": CANDIDATE_HOST, "ip": ip, "port": my_port})
	if public.is_empty():
		_log("STUN gave no public address for the socket%s; offering local addresses only" % ((" (" + detail + ")") if not detail.is_empty() else ""))
	if mine.is_empty():
		_log("no address to offer, so every peer is reported as not reached")
		_report()
		_fail()
		return
	_post("SEND_DIRECT_CONNECT_CANDIDATES", {"lobbyId": lobby_id, "candidates": mine}, "sending this player's addresses failed: ")
	_log("sent %d address(es); punching" % mine.size())

	for from in _early:
		var e: Dictionary = _early[from]
		if e.lobby_id == lobby_id and peers.has(from):
			_add_candidates(peers[from], e.addresses)
	_early = {}
	state = PUNCHING
	last_punch_ms = now_ms() - PUNCH_INTERVAL_MS

# ── DIRECT_CONNECT_CANDIDATES ───────────────────────────────────────────────

func _on_candidates(data: Dictionary) -> void:
	var from := _str(data, "cxId")
	if from.is_empty():
		return
	var addresses := []
	var entries = data.get("candidates")
	for e in (entries if entries is Array else []):
		var ip := _str(e, "ip")
		var p := _int(e, "port", 0)
		# IPv4 only, for now; the socket is IPv4
		if is_ipv4(ip) and p > 0 and p <= 65535:
			addresses.append(addr(ip, p))
		if addresses.size() >= MAX_CANDIDATES:
			break
	var id := _str(data, "lobbyId")
	var this_attempt := not id.is_empty() and id == lobby_id
	if this_attempt and state == PUNCHING:
		if peers.has(from):
			_add_candidates(peers[from], addresses)
	elif this_attempt and state == CONNECTED:
		pass # Every peer is reached already
	elif not id.is_empty() and (_early.size() < _MAX_EARLY_PEERS or _early.has(from)):
		# Can overtake DIRECT_CONNECT or arrive while gathering: kept until ours are sent
		_early[from] = {"lobby_id": id, "addresses": addresses}

func _add_candidates(peer: Peer, addresses: Array) -> void:
	for a in addresses:
		if peer.candidates.size() >= MAX_CANDIDATES:
			break
		if not peer.has_candidate(a):
			peer.candidates.append(a)

# ── Update ──────────────────────────────────────────────────────────────────

func update() -> void:
	match state:
		GATHERING:
			if udp != null and _gathering != null:
				_receive()
				if state == GATHERING:
					_finish_gathering()
			if state == GATHERING and _past_deadline():
				_log("still gathering addresses at the deadline")
				_report()
				_fail()
		PUNCHING:
			if probe != null and not probe.enabled:
				_log("direct connect was turned off during the attempt")
				_report()
				_fail()
				return
			_receive()
			if state != PUNCHING:
				return
			var all := _all_reached()
			if all or _past_deadline():
				_report()
				if all:
					state = CONNECTED
					connected_at_ms = now_ms()
					last_keep_mapping_ms = connected_at_ms
				else:
					_fail()
				return
			_punch()
		CONNECTED:
			# Peers may still be punching: keep answering until the connection takes over
			_receive()
			if state == CONNECTED and now_ms() - connected_at_ms > CONNECTED_IDLE_MS:
				_log("nothing took the connection over; closing it")
				_fail()
				return
			if state == CONNECTED:
				_keep_mappings()

func _keep_mappings() -> void:
	var now := now_ms()
	if now - last_keep_mapping_ms < (keep_mapping_ms_for_tests if keep_mapping_ms_for_tests >= 0 else KEEP_MAPPING_MS):
		return
	last_keep_mapping_ms = now
	_prune_punches(now)
	for peer in peers.values():
		if peer.address != null:
			_punch_at(peer, peer.address, now)

func _past_deadline() -> bool:
	return now_ms() >= deadline_ms

func _all_reached() -> bool:
	for peer in peers.values():
		if not peer.reached:
			return false
	return true

func _punch() -> void:
	var now := now_ms()
	if now - last_punch_ms < PUNCH_INTERVAL_MS:
		return
	last_punch_ms = now
	_prune_punches(now)
	for peer in peers.values():
		if peer.reached:
			continue
		for a in peer.candidates:
			_punch_at(peer, a, now)
		# Addresses still owed punches; paid-up ones, and ones now candidates, are dropped
		for key in peer.triggered.keys():
			var t: Dictionary = peer.triggered[key]
			var is_candidate: bool = peer.has_candidate(t.addr)
			var owed: int = t.owed
			if owed <= 1 or is_candidate:
				peer.triggered.erase(key)
			else:
				t.owed = owed - 1
			if owed >= 1 and not is_candidate:
				_punch_at(peer, t.addr, now)

func _punch_at(peer: Peer, a: Dictionary, now: int) -> void:
	_next_punch_id = (_next_punch_id + 1) & 0xFFFFFFFF
	var id := _next_punch_id
	_punches[id] = {"peer": peer, "sent_at_ms": now}
	_send_to(peer, PUNCH, id, a)

func _prune_punches(now: int) -> void:
	var limit := punch_record_ms_for_tests if punch_record_ms_for_tests >= 0 else PUNCH_RECORD_MS
	for id in _punches.keys():
		if now - _punches[id].sent_at_ms > limit:
			_punches.erase(id)

func _send_to(peer: Peer, type: int, id: int, a: Dictionary) -> void:
	var sender = session.sender_for(peer.net_id) if session != null else null
	if sender == null:
		return
	var datagram: PackedByteArray = sender.seal(PackedByteArray([type]) + BrainCloudDirectPacket.u32(id))
	if datagram.is_empty():
		return
	# An address this network can't route to fails here, harmlessly
	udp.set_dest_address(a.ip, a.port)
	udp.put_packet(datagram)

func _receive() -> void:
	var n := 0
	while n < _MAX_RECEIVES_PER_UPDATE and udp != null and udp.get_available_packet_count() > 0:
		n += 1
		var data := udp.get_packet()
		var from := addr(udp.get_packet_ip(), udp.get_packet_port())
		if _gathering != null:
			# Nothing but STUN is read while gathering
			if _gathering.probe != null:
				_gathering.probe.on_datagram(data)
		else:
			_handle(data, from)

func _handle(datagram: PackedByteArray, from: Dictionary) -> void:
	# Only punches are exchanged here: anything else is dropped before any key is used
	if datagram.size() != _PUNCH_DATAGRAM_LENGTH:
		return
	var h := BrainCloudDirectPacket.read_header(datagram)
	if h.is_empty() or not peers_by_net_id.has(h.sender):
		return
	var peer: Peer = peers_by_net_id[h.sender]
	var receiver = session.receiver_for(h.sender)
	if receiver == null:
		return
	var packet = receiver.open(datagram)
	if packet == null or packet.size() != 5:
		return
	var t: int = packet[0]
	if t != PUNCH and t != PUNCH_ACK:
		return
	# Authenticated, so from the peer: send there from now on, unless a newer datagram moved it
	move_address(peer, from, h.epoch, h.sequence)
	var id := BrainCloudDirectPacket.read_u32(packet, 1)
	if t == PUNCH:
		_send_to(peer, PUNCH_ACK, id, from)
		# A punch from a non-candidate address earns it a few punches (like ICE triggered checks)
		if not peer.reached and not peer.has_candidate(from):
			if peer.triggered.has(from.key):
				peer.triggered[from.key].owed = TRIGGERED_PUNCHES - 1
			elif peer.triggered.size() < MAX_CANDIDATES:
				peer.triggered[from.key] = {"addr": from, "owed": TRIGGERED_PUNCHES - 1}
				_punch_at(peer, from, now_ms())
	elif not peer.reached:
		var sent = _punches.get(id)
		if sent == null or sent.peer != peer:
			return
		peer.reached = true
		peer.round_trip_ms = now_ms() - sent.sent_at_ms
		_log("reached net id %d, round trip %d ms" % [peer.net_id, peer.round_trip_ms])

# ── Reporting ───────────────────────────────────────────────────────────────

func _report() -> void:
	if reported or lobby_id.is_empty() or (peer_count == 0 and unusable_peers.is_empty()):
		return
	reported = true
	var result := {}
	for peer in peers.values():
		result[peer.cx_id] = peer.reached
	for cx_id in unusable_peers:
		result[cx_id] = false
	_post("DIRECT_CONNECT_RESULT", {"lobbyId": lobby_id, "peers": result}, "reporting the result failed: ")

func _post(operation: String, data: Dictionary, failure_log: String) -> void:
	BrainCloudDirectNatProbe.request(client, send_for_tests, ServiceName.LOBBY, operation, data, func(r: Dictionary) -> void:
		if r.get("status", 0) != 200:
			_log(failure_log + "%s %s %s" % [r.get("status"), r.get("reason_code"), r.get("status_message")]))

func _fail() -> void:
	_close()
	_punches = {}
	state = FAILED

func _close() -> void:
	if session != null:
		session.clear()
		session = null
	if udp != null:
		udp.close()
		udp = null
	_gathering = null

# ── Logging ─────────────────────────────────────────────────────────────────

static var _pair_key_re: RegEx = null
static var _candidates_re: RegEx = null

## An RTT message safe to log: pair keys and other players' addresses redacted.
static func redact_for_log(text: String) -> String:
	if _pair_key_re == null:
		_pair_key_re = RegEx.create_from_string("\"pairKey\"\\s*:\\s*\"[^\"]*\"")
		_candidates_re = RegEx.create_from_string("\"candidates\"\\s*:\\s*\\[[^\\]]*\\]")
	text = _pair_key_re.sub(text, "\"pairKey\":\"(redacted)\"", true)
	return _candidates_re.sub(text, "\"candidates\":\"(redacted)\"", true)
