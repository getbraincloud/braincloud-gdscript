# Stands in for the relay server in a direct-connected lobby, as the C# DirectMeshTransport: one UDP
# socket for all peers, one reliable channel per peer, and the relay's system messages raised locally.
# Datagrams are sealed with the attempt's Session; only one that opens can move a peer's address.
# Listener: on_system(msg), on_relay(net_id, packet). Pumped from update().
class_name BrainCloudDirectMesh
extends RefCounted

const RELAY := 2
const ACK := 3
const PING := 20
const PONG := 21
const DISCONNECT := 22
const END_MATCH := 23
const OWNER := 24
const CONTROL_ACK := 25

const PEER_TIMEOUT_MS := 10000
const CONNECT_TIMEOUT_MS := BrainCloudDirectConnector.CONNECTED_IDLE_MS
const RESUME_WINDOW_MS := 60000
const CONTROL_RESEND_MS := 200
const CONTROL_GIVE_UP_MS := 5000
const LEAVE_LINGER_MS := 1000
const END_MATCH_LINGER_MS := 1000
const DISCONNECT_COPIES := 3
const END_MATCH_TOO_BIG := "the END_MATCH payload is too big: "
const MAX_PACKET_LENGTH := BrainCloudDirectPacket.MAX_DATAGRAM_LENGTH - BrainCloudDirectPacket.OVERHEAD
# Silence before a peer shows as quiet; lost at PEER_TIMEOUT_MS
const QUIET_AFTER_MS := 2000
const RELAY_HEADER_LENGTH := 9

const _MAX_RECEIVES_PER_UPDATE := 256
const _MAX_CONTROLS_SEEN := 32
const _RELIABLE_BIT := 0x8000
const _ORDERED_BIT := 0x4000
const _MAX_PLAYERS := 40

class MeshPeer:
	var cx_id: String
	var net_id: int
	var address = null
	var address_from_datagram := false
	var address_epoch_count := 0
	var address_sequence := 0
	var connected := false
	var lost := false
	var left_gracefully := false
	var left_with_this_player := false
	var epoch_at_loss := 0
	var lost_at_ms := 0
	var round_trip_ms := -1
	var last_heard_ms := 0
	var channel := BrainCloudDirectReliableChannel.new()
	var controls_seen: Array = []
	var resumed := false

var on_system: Callable
var on_relay: Callable
var client: BrainCloudClient
var udp: PacketPeerUDP
var session
var lobby_id: String
var owner_cx_id: String
var lobby_owner: Dictionary   # {cx_id}, kept current by the connector
var keep_alive_ms: int
var my_cx_id: String
var my_net_id: int
var version := BrainCloudClient.BRAINCLOUD_VERSION
var peers: Array = []         # MeshPeer, by net id
var peers_by_net_id := {}
var ping_interval_ms := 1000
var last_note := ""
var started := false
var closing := false
var closed := false
var leaving := false
var resumed := false
var match_ended := false
var end_match_sent := false
var stopped_sent := false
var keep_alive_refused := false
var keep_for_resume := false
var owner_elected := false
var ownership_confirmed := true
var last_loss_graceful := false
var linger_for_leavers := false
var linger_until_ms := 0
var resume_ticket = null
## Tests: request replacement, drop filter(net_id, packet) and keep-mapping period
var send_for_tests: Callable
var drop_for_tests: Callable
var keep_mapping_ms_for_tests := -1

var _controls: Array = []
var _next_control_id := 0
var _start_ms := 0
var _last_ping_ms := 0
var _last_keep_alive_ms := 0
var _last_keep_mapping_ms := 0
var _pending_end_match_from := ""
var _pending_end_match = null

## The relay header's 6 mask bytes: player n at bit 47 - n, the low byte left for the sender.
static func encode_player_mask(player_mask: int) -> PackedByteArray:
	var bits := 0
	for n in _MAX_PLAYERS:
		if (player_mask >> n) & 1:
			bits |= 1 << (47 - n)
	return PackedByteArray([(bits >> 40) & 0xFF, (bits >> 32) & 0xFF, (bits >> 24) & 0xFF, (bits >> 16) & 0xFF, (bits >> 8) & 0xFF, bits & 0xFF])

## Whether net id n is in the 6 mask bytes.
static func mask_has(mask_bytes: PackedByteArray, n: int) -> bool:
	var b := 47 - n
	return (mask_bytes[5 - b / 8] >> (b % 8)) & 1 == 1

static func profile_id_of(cx_id: String) -> String:
	var parts := cx_id.split(":")
	return parts[1] if parts.size() == 3 else ""

static func _add_profile_id(msg: Dictionary, key: String, cx_id: String) -> void:
	var p := profile_id_of(cx_id)
	if not p.is_empty():
		msg[key] = p

## connection: from the connector's take_connection, or a resume ticket.
func _init(connection: Dictionary, p_my_cx_id: String, p_on_system: Callable, p_on_relay: Callable, p_client: BrainCloudClient) -> void:
	client = p_client
	on_system = p_on_system
	on_relay = p_on_relay
	lobby_owner = connection.get("lobby_owner", {"cx_id": connection.owner_cx_id})
	udp = connection.udp
	session = connection.session
	lobby_id = connection.lobby_id
	owner_cx_id = connection.owner_cx_id
	keep_alive_ms = maxi(0, int(connection.get("keep_alive_rate_secs", 0))) * 1000
	my_cx_id = p_my_cx_id
	my_net_id = session.net_id
	resumed = connection.get("resumed", false) == true
	var sources: Array = connection.peers.duplicate()
	sources.sort_custom(func(a, b): return a.net_id < b.net_id)
	for src in sources:
		var peer := MeshPeer.new()
		peer.cx_id = src.cx_id
		peer.net_id = src.net_id
		# Keep the address's provenance across the handover, so only a later datagram moves it
		peer.address = src.address
		peer.address_from_datagram = src.address_from_datagram
		peer.address_epoch_count = src.address_epoch_count
		peer.address_sequence = src.address_sequence
		peer.resumed = resumed
		peers.append(peer)
		peers_by_net_id[peer.net_id] = peer
		if resumed:
			# New epoch, so peers take this player back
			session.restart_sender(peer.net_id)
	if resumed:
		owner_elected = true

func _log(msg: String) -> void:
	last_note = msg
	if client:
		client.log("Direct mesh: " + msg)

func _is_owner() -> bool:
	return owner_cx_id == my_cx_id

func _is_lobby_owner() -> bool:
	return lobby_owner.get("cx_id", "") == my_cx_id

## The longest round trip to a connected peer, ms, or -1.
func round_trip_ms() -> int:
	var longest := -1
	for p in peers:
		if p.connected and not p.lost and p.round_trip_ms > longest:
			longest = p.round_trip_ms
	return longest

## Per-peer state for DIRECT_STATUS.
func peer_statuses(now_ms: int) -> Array:
	var out := []
	for p in peers:
		var s := ""
		if p.lost:
			s = "left" if p.left_gracefully else "lost"
		elif not p.connected:
			s = "waiting"
		elif now_ms - p.last_heard_ms > QUIET_AFTER_MS:
			s = "quiet"
		else:
			s = "connected"
		out.append({"cxId": p.cx_id, "netId": p.net_id, "state": s, "rttMs": p.round_trip_ms,
			"silentMs": (now_ms - p.last_heard_ms) if p.connected and not p.lost else -1})
	return out

## Raises this player's CONNECT and pings every peer.
func start(now_ms: int) -> void:
	if started:
		return
	started = true
	_start_ms = now_ms
	if resumed:
		_discard_buffered()
	_last_ping_ms = now_ms
	_log("lobby %s: net id %d, %d peer(s)" % [lobby_id, my_net_id, peers.size()])
	var connect := {"op": "CONNECT", "cxId": my_cx_id, "ownerCxId": owner_cx_id, "netId": my_net_id, "version": version}
	_add_profile_id(connect, "profileId", my_cx_id)
	_add_profile_id(connect, "ownerId", owner_cx_id)
	on_system.call(connect)
	_ping(now_ms)
	if keep_alive_ms > 0 and (_is_owner() or _is_lobby_owner()):
		_keep_alive(now_ms)

# ── Sending ─────────────────────────────────────────────────────────────────

func _relay_packet(flags_and_id: int, mask: PackedByteArray, data: PackedByteArray) -> PackedByteArray:
	return PackedByteArray([RELAY, (flags_and_id >> 8) & 0xFF, flags_and_id & 0xFF]) + mask.slice(0, 5) + PackedByteArray([my_net_id]) + data

## One copy, with its own packet id, to each connected peer in player_mask; echoes to this player if its bit is set.
func send_relay(data: PackedByteArray, player_mask: int, reliable: bool, ordered: bool, channel: int, now_ms: int) -> void:
	if closing:
		return
	var flags := (_RELIABLE_BIT if reliable else 0) | (_ORDERED_BIT if ordered else 0) | ((channel & 3) << 12)
	var mask := encode_player_mask(player_mask)
	var stream := BrainCloudDirectPacket.u16(flags) + mask
	for peer in peers:
		if (player_mask >> peer.net_id) & 1 and peer.connected and not peer.lost:
			var packet := _relay_packet(flags | peer.channel.next_packet_id(stream), mask, data)
			_send_to(peer, packet)
			if reliable:
				# Keyed by the header as sent, which the peer's ACK echoes
				peer.channel.track_reliable(packet.slice(1, 9), packet, channel, now_ms)
	if (player_mask >> my_net_id) & 1:
		on_relay.call(my_net_id, _relay_packet(flags, mask, data))

## Owner only: END_MATCH to every peer until acknowledged, ROOM_STOPPED, and END_MATCH locally.
## Returns an error message, or "".
func end_match(payload: Dictionary, now_ms: int) -> String:
	if closing or leaving:
		return "the connection is closing"
	if end_match_sent or match_ended:
		return ""
	if not _is_owner():
		return "only the owner may end the match"
	var body := JSON.stringify(payload).to_utf8_buffer()
	if 3 + body.size() > MAX_PACKET_LENGTH:
		return END_MATCH_TOO_BIG + "%d bytes, at most %d" % [body.size(), MAX_PACKET_LENGTH - 3]
	# Unconnected peers too, as the relay ends it for everyone
	_send_control(END_MATCH, body, now_ms, true)
	end_match_sent = true
	# Not if this player may be the one cut off
	if ownership_confirmed and (not _every_peer_lost() or last_loss_graceful):
		_room_stopped()
	_raise_end_match(payload, now_ms, false)
	return ""

func _room_stopped() -> void:
	if keep_alive_ms <= 0 or stopped_sent:
		return
	stopped_sent = true
	_post_lobby("ROOM_STOPPED", "telling brainCloud the match stopped failed: ", Callable())

## Tells every peer this player is leaving (several copies); close follows.
func send_disconnect() -> void:
	if closing or end_match_sent or match_ended:
		return
	leaving = true
	for peer in peers:
		if not peer.lost:
			_send_disconnect(peer)
	if started and _every_peer_lost():
		_stop_if_last_to_leave()

func _send_disconnect(peer: MeshPeer) -> void:
	for _i in DISCONNECT_COPIES:
		_send_to(peer, PackedByteArray([DISCONNECT]))

func _ping(now_ms: int) -> void:
	var packet := PackedByteArray([PING]) + BrainCloudDirectPacket.u32(now_ms & 0xFFFFFFFF)
	for peer in peers:
		# Unconnected peers too: tells them this player has connected, and keeps the path open
		if not peer.lost:
			_send_to(peer, packet)

func _send_control(type: int, body: PackedByteArray, now_ms: int, to_unconnected: bool = false) -> void:
	_next_control_id = (_next_control_id + 1) % 65536
	var control := {"packet": PackedByteArray([type]) + BrainCloudDirectPacket.u16(_next_control_id) + body,
		"awaiting": [], "first_ms": now_ms, "last_ms": now_ms}
	for peer in peers:
		if not peer.lost and (peer.connected or to_unconnected):
			control.awaiting.append(peer)
			_send_to(peer, control.packet)
	if not control.awaiting.is_empty():
		_controls.append(control)

func _process_controls(now_ms: int) -> void:
	for i in range(_controls.size() - 1, -1, -1):
		var c: Dictionary = _controls[i]
		c.awaiting = c.awaiting.filter(func(p): return not p.lost)
		if c.awaiting.is_empty() or now_ms - c.first_ms > CONTROL_GIVE_UP_MS:
			if not c.awaiting.is_empty():
				_log("gave up waiting for %d peer(s) to acknowledge packet type %d" % [c.awaiting.size(), c.packet[0]])
			_controls.remove_at(i)
		elif now_ms - c.last_ms >= CONTROL_RESEND_MS:
			c.last_ms = now_ms
			for peer in c.awaiting:
				_send_to(peer, c.packet)

func _send_to(peer: MeshPeer, packet: PackedByteArray) -> bool:
	if closed or peer.address == null or packet.size() > MAX_PACKET_LENGTH:
		return false
	var sender = session.sender_for(peer.net_id)
	if sender == null:
		return false
	var datagram: PackedByteArray = sender.seal(packet)
	if datagram.is_empty():
		return false
	if drop_for_tests.is_valid() and drop_for_tests.call(peer.net_id, packet):
		return true
	udp.set_dest_address(peer.address.ip, peer.address.port)
	var err := udp.put_packet(datagram)
	if err != OK:
		# Lost by UDP anyway; a peer that stays unreachable times out
		_log("send to net id %d failed: %s" % [peer.net_id, error_string(err)])
		return false
	return true

func _keep_alive(now_ms: int) -> void:
	_last_keep_alive_ms = now_ms
	_post_lobby("ROOM_KEEP_ALIVE", "keeping the lobby alive failed: ", func(reason_code) -> void:
		# The match stopped, the lobby is gone, or this player left: further keep-alives would be refused, and billed
		if reason_code == 40001 or reason_code == 40613 or reason_code == 40607:
			keep_alive_refused = true)

func _post_lobby(operation: String, failure_log: String, on_failure: Callable) -> void:
	if lobby_id.is_empty() or (client == null and not send_for_tests.is_valid()):
		return
	BrainCloudDirectNatProbe.request(client, send_for_tests, ServiceName.LOBBY, operation, {"lobbyId": lobby_id}, func(r: Dictionary) -> void:
		if r.get("status", 0) != 200:
			_log(failure_log + "%s %s" % [r.get("status"), r.get("reason_code")])
			if on_failure.is_valid():
				on_failure.call(int(r.get("reason_code", 0))))

# ── Update ──────────────────────────────────────────────────────────────────

func update(now_ms: int) -> void:
	if not started or closing:
		return
	_receive(now_ms)
	if closing:
		return
	for peer in peers:
		if peer.lost:
			continue
		if peer.connected and now_ms - peer.last_heard_ms > PEER_TIMEOUT_MS:
			_lose(peer, "nothing heard for %d seconds" % (PEER_TIMEOUT_MS / 1000), false, now_ms)
		elif not peer.connected and now_ms - _start_ms > CONNECT_TIMEOUT_MS:
			_lose(peer, "it never connected", false, now_ms)
		elif peer.connected and not peer.channel.process_resends(now_ms, func(p: PackedByteArray) -> void: _send_to(peer, p)):
			_lose(peer, "a reliable packet went unacknowledged for %d seconds" % (BrainCloudDirectReliableChannel.RELIABLE_GIVE_UP_MS / 1000), false, now_ms)
	if now_ms - _last_ping_ms >= ping_interval_ms:
		_last_ping_ms = now_ms
		_ping(now_ms)
	_process_controls(now_ms)
	_keep_lost_mappings(now_ms)
	# brainCloud takes keep-alives from any member; none after leaving or stopping (refused, and billed)
	if keep_alive_ms > 0 and (_is_owner() or _is_lobby_owner()) and not match_ended and not keep_alive_refused \
			and not leaving and not stopped_sent and now_ms - _last_keep_alive_ms >= keep_alive_ms:
		_keep_alive(now_ms)

# Routers can drop an idle UDP mapping in ~30s: keep the path to lost peers open while they can resume
func _keep_lost_mappings(now_ms: int) -> void:
	var period := keep_mapping_ms_for_tests if keep_mapping_ms_for_tests >= 0 else BrainCloudDirectConnector.KEEP_MAPPING_MS
	if match_ended or now_ms - _last_keep_mapping_ms < period:
		return
	_last_keep_mapping_ms = now_ms
	for peer in peers:
		if peer.lost and peer.connected and now_ms - peer.lost_at_ms < RESUME_WINDOW_MS:
			send_keep_mapping(udp, peer.address)

## Too short to be a packet, so peers drop it unread.
static func send_keep_mapping(socket: PacketPeerUDP, address) -> void:
	if socket != null and address != null:
		socket.set_dest_address(address.ip, address.port)
		socket.put_packet(PackedByteArray([0]))

func _every_peer_lost() -> bool:
	for peer in peers:
		if not peer.lost:
			return false
	return true

## Retries peers lost to silence (not ones that left) in a new epoch. False if none, or the match ended.
func resume(now_ms: int) -> bool:
	if not started or closing or end_match_sent or match_ended:
		return false
	var any := false
	for peer in peers:
		# A quiet peer may already have dropped this player: drop it too, then retry
		if not peer.lost and peer.connected and now_ms - peer.last_heard_ms > QUIET_AFTER_MS:
			_lose(peer, "resuming after %d ms of silence" % (now_ms - peer.last_heard_ms), false, now_ms)
		if peer.lost and not peer.left_gracefully and peer.address != null:
			session.restart_sender(peer.net_id)
			_resume_peer(peer)
			any = true
	if not any:
		return false
	_start_ms = now_ms
	owner_elected = true
	_ping(now_ms)
	return true

## True if update_closing must still run to finish delivering END_MATCH; otherwise the socket is closed.
func close(now_ms: int, p_keep_for_resume: bool) -> bool:
	keep_for_resume = p_keep_for_resume
	if closed:
		return false
	# The last player leaving reports the room stopped, but only if the last peer said it was leaving
	if not closing and started:
		if _every_peer_lost():
			_stop_if_last_to_leave()
		elif leaving and keep_alive_ms > 0 and not stopped_sent:
			# Others may be leaving now: listen briefly so the last reports
			linger_for_leavers = true
			linger_until_ms = maxi(linger_until_ms, now_ms + LEAVE_LINGER_MS)
	closing = true
	if _controls.is_empty() and now_ms >= linger_until_ms:
		_close_socket()
		return false
	return true

func update_closing(now_ms: int) -> bool:
	if closed:
		return false
	_receive(now_ms)
	_process_controls(now_ms)
	if _controls.is_empty() and now_ms >= linger_until_ms:
		_close_socket()
		return false
	return true

func close_now() -> void:
	closing = true
	keep_for_resume = false
	_close_socket()

func _close_socket() -> void:
	if closed:
		return
	closed = true
	_controls = []
	# Not once ROOM_STOPPED is sent: the server has ended the match
	if keep_for_resume and started and not match_ended and not end_match_sent and not stopped_sent:
		var ticket_peers := []
		for p in peers:
			ticket_peers.append({"cx_id": p.cx_id, "net_id": p.net_id, "address": p.address,
				"address_from_datagram": p.address_from_datagram, "address_epoch_count": p.address_epoch_count,
				"address_sequence": p.address_sequence})
		# An owner that leaves hands over to whoever the others elect, so returns as a player
		var owner := owner_cx_id
		if _is_owner():
			var successor := _successor_cx_id()
			if not successor.is_empty():
				owner = successor
		resume_ticket = {"lobby_id": lobby_id, "udp": udp, "session": session, "owner_cx_id": owner,
			"peers": ticket_peers, "keep_alive_rate_secs": keep_alive_ms / 1000, "lobby_owner": lobby_owner, "resumed": true}
		_log("kept for resuming the match")
		return
	session.clear()
	udp.close()

# ── Receiving ───────────────────────────────────────────────────────────────

func _discard_buffered() -> void:
	var n := 0
	while udp.get_available_packet_count() > 0:
		udp.get_packet()
		n += 1
	if n > 0:
		_log("discarded %d datagram(s) buffered while away" % n)

func _receive(now_ms: int) -> void:
	var n := 0
	while n < _MAX_RECEIVES_PER_UPDATE and not closed and udp.get_available_packet_count() > 0:
		n += 1
		var data := udp.get_packet()
		_handle(data, BrainCloudDirectConnector.addr(udp.get_packet_ip(), udp.get_packet_port()), now_ms)

static func _well_formed(t: int, n: int) -> bool:
	match t:
		BrainCloudDirectConnector.PUNCH, BrainCloudDirectConnector.PUNCH_ACK, PING, PONG:
			return n == 5
		RELAY:
			return n >= RELAY_HEADER_LENGTH
		ACK:
			return n == RELAY_HEADER_LENGTH
		DISCONNECT:
			return n == 1
		END_MATCH:
			return n >= 3
		OWNER:
			return n == 4
		CONTROL_ACK:
			return n == 3
	return false

func _handle(datagram: PackedByteArray, from: Dictionary, now_ms: int) -> void:
	var n := datagram.size()
	if n > BrainCloudDirectPacket.MAX_DATAGRAM_LENGTH or n <= BrainCloudDirectPacket.OVERHEAD:
		return
	var h := BrainCloudDirectPacket.read_header(datagram)
	if h.is_empty() or h.receiver != my_net_id or not peers_by_net_id.has(h.sender):
		return
	var peer: MeshPeer = peers_by_net_id[h.sender]
	var epoch_count := BrainCloudDirectPacket.epoch_count(h.epoch)
	# Lost peers come back only from a later epoch, not a delayed datagram
	if peer.lost and (closing or match_ended or epoch_count <= peer.epoch_at_loss):
		return
	var receiver = session.receiver_for(h.sender)
	if receiver == null:
		return
	var packet = receiver.open(datagram)
	if packet == null or packet.is_empty():
		return
	var t: int = packet[0]
	if not _well_formed(t, packet.size()):
		return

	# A later epoch from a connected peer: it resumed before it was lost here
	var restarted: bool = not peer.lost and peer.connected and not closing and not match_ended \
		and peer.address_from_datagram and epoch_count > peer.address_epoch_count
	if peer.lost or restarted:
		if t == DISCONNECT:
			return
		_resume_peer(peer)

	BrainCloudDirectConnector.move_address(peer, from, h.epoch, h.sequence)
	peer.last_heard_ms = now_ms

	if closing or match_ended:
		# Only finishing END_MATCH
		if t == CONTROL_ACK:
			_on_control_ack(peer, packet)
		elif t == END_MATCH:
			_acknowledge(peer, packet)
		elif t == DISCONNECT and linger_for_leavers and not stopped_sent:
			_on_left_together(peer, now_ms)
		return

	match t:
		BrainCloudDirectConnector.PUNCH:
			# The peer's punches may still be arriving: answer as the attempt did
			_send_to(peer, PackedByteArray([BrainCloudDirectConnector.PUNCH_ACK]) + packet.slice(1))
			return
		BrainCloudDirectConnector.PUNCH_ACK:
			return
		DISCONNECT:
			_lose(peer, "it left" if peer.connected else "it left before connecting", true, now_ms)
			return

	# Anything else means it has taken the connection over too
	if not peer.connected:
		_connect_peer(peer, now_ms)

	match t:
		RELAY:
			_on_relay(peer, packet, now_ms)
		ACK:
			peer.channel.acknowledge(packet.slice(1, 9))
		PING:
			_send_to(peer, PackedByteArray([PONG]) + packet.slice(1))
		PONG:
			var rt := ((now_ms & 0xFFFFFFFF) - BrainCloudDirectPacket.read_u32(packet, 1)) & 0xFFFFFFFF
			if rt <= PEER_TIMEOUT_MS:
				peer.round_trip_ms = rt
		END_MATCH:
			_on_end_match(peer, packet)
		OWNER:
			_on_owner(peer, packet)
		CONTROL_ACK:
			_on_control_ack(peer, packet)

func _resume_peer(peer: MeshPeer) -> void:
	_log("net id %d resumed" % peer.net_id)
	peer.lost = false
	peer.connected = false
	peer.left_gracefully = false
	peer.left_with_this_player = false
	peer.round_trip_ms = -1
	peer.controls_seen = []
	peer.channel.reset()
	peer.resumed = true

func _connect_peer(peer: MeshPeer, now_ms: int) -> void:
	peer.connected = true
	peer.last_heard_ms = now_ms
	_log("net id %d connected" % peer.net_id)
	var connect := {"op": "CONNECT", "cxId": peer.cx_id, "ownerCxId": owner_cx_id, "netId": peer.net_id}
	_add_profile_id(connect, "profileId", peer.cx_id)
	_add_profile_id(connect, "ownerId", owner_cx_id)
	on_system.call(connect)
	# The elected owner is the lowest connected net id; a returning player doesn't take ownership back
	if peer.resumed:
		if _is_owner():
			_send_control(OWNER, PackedByteArray([my_net_id]), now_ms)
	elif owner_elected and _elected_cx_id() != owner_cx_id:
		_elect_owner(now_ms)

func _on_relay(peer: MeshPeer, packet: PackedByteArray, now_ms: int) -> void:
	# The mask's low byte names the sender, and must be the peer whose key opened it
	if packet[8] != peer.net_id:
		return
	# Only what's addressed to this player, as the relay delivers
	if not mask_has(packet.slice(3, 9), my_net_id):
		return
	if packet[1] >= 128:
		# Always, even for a repeat: an earlier ACK may have been lost
		_send_to(peer, PackedByteArray([ACK]) + packet.slice(1, 9))
	if not peer.channel.receive(packet, on_relay):
		_send_disconnect(peer)
		_lose(peer, "too many packets arrived out of order", false, now_ms)

func _on_end_match(peer: MeshPeer, packet: PackedByteArray) -> void:
	if not _acknowledge(peer, packet):
		return
	var payload = JSON.parse_string(packet.slice(3).get_string_from_utf8())
	if not payload is Dictionary:
		# As the relay: a bad payload still ends the match, with empty data
		payload = {}
	if peer.cx_id != owner_cx_id:
		# Only the owner may end the match; but the successor may have lost the owner first
		if peer.cx_id == _successor_cx_id():
			_log("holding END_MATCH from net id %d until it is the owner here too" % peer.net_id)
			_pending_end_match_from = peer.cx_id
			_pending_end_match = payload
		else:
			_log("ignored END_MATCH from net id %d, which is not the owner" % peer.net_id)
		return
	_raise_end_match(payload, peer.last_heard_ms, true)

func _raise_end_match(payload: Dictionary, now_ms: int, from_peer: bool) -> void:
	match_ended = true
	# brainCloud's lobby owner reports it too, in case the ending owner's RTT dropped
	if from_peer and _is_lobby_owner():
		_room_stopped()
	# Keep acknowledging repeats for a while
	linger_until_ms = now_ms + END_MATCH_LINGER_MS
	on_system.call({"op": "END_MATCH", "data": payload})

func _on_owner(peer: MeshPeer, packet: PackedByteArray) -> void:
	if not _acknowledge(peer, packet):
		return
	# A peer may only name itself, and only as this player's own election would
	if packet[3] != peer.net_id:
		return
	var owner = _peer_for(owner_cx_id)
	if peer.resumed and _resumed_owner_claim(owner, peer):
		peer.resumed = false
		_set_owner(peer.cx_id)
		return
	if owner == null or not owner.lost or _elected_cx_id() != peer.cx_id:
		_log("ignored OWNER from net id %d" % peer.net_id)
		return
	_set_owner(peer.cx_id)

func _resumed_owner_claim(owner, claimant: MeshPeer) -> bool:
	if owner == claimant:
		return true
	if _is_owner():
		return claimant.net_id < my_net_id
	if owner == null or owner.lost or not owner.connected:
		return true
	return claimant.net_id < owner.net_id

func _on_control_ack(peer: MeshPeer, packet: PackedByteArray) -> void:
	var id := packet.slice(1, 3)
	for c in _controls:
		if c.packet.slice(1, 3) == id:
			c.awaiting.erase(peer)

## Acknowledges a control packet; true the first time it's seen.
func _acknowledge(peer: MeshPeer, packet: PackedByteArray) -> bool:
	_send_to(peer, PackedByteArray([CONTROL_ACK]) + packet.slice(1, 3))
	var id := (packet[1] << 8) | packet[2]
	if peer.controls_seen.has(id):
		return false
	peer.controls_seen.append(id)
	if peer.controls_seen.size() > _MAX_CONTROLS_SEEN:
		peer.controls_seen.pop_front()
	return true

# ── Peers and owner ─────────────────────────────────────────────────────────

func _stop_if_last_to_leave() -> void:
	if not _every_peer_lost() or not last_loss_graceful:
		return
	# Of players leaving together, only the lowest net id reports it
	for peer in peers:
		if peer.left_with_this_player and peer.net_id < my_net_id:
			return
	_room_stopped()

func _on_left_together(peer: MeshPeer, now_ms: int) -> void:
	peer.lost = true
	peer.left_gracefully = true
	peer.epoch_at_loss = peer.address_epoch_count
	peer.left_with_this_player = true
	last_loss_graceful = true
	if not _every_peer_lost():
		return
	_stop_if_last_to_leave()
	linger_until_ms = now_ms

func _lose(peer: MeshPeer, reason: String, graceful: bool, now_ms: int) -> void:
	if peer.lost:
		return
	peer.lost = true
	peer.left_gracefully = graceful
	peer.epoch_at_loss = peer.address_epoch_count
	peer.lost_at_ms = now_ms
	if graceful and leaving:
		peer.left_with_this_player = true
	last_loss_graceful = graceful
	_log("lost net id %d: %s" % [peer.net_id, reason])
	peer.channel.reset()
	if peer.connected:
		var msg := {"op": "DISCONNECT", "cxId": peer.cx_id}
		_add_profile_id(msg, "profileId", peer.cx_id)
		on_system.call(msg)
	if peer.cx_id == owner_cx_id:
		# Certain if the owner left; if it went quiet, this player's own path may have failed
		ownership_confirmed = graceful
		_elect_owner(now_ms)

## The connected member with the lowest net id; every player computes the same, and the new owner announces itself.
func _elect_owner(now_ms: int) -> void:
	owner_elected = true
	_set_owner(_elected_cx_id())
	if not _pending_end_match_from.is_empty():
		var from := _pending_end_match_from
		var payload = _pending_end_match
		_pending_end_match_from = ""
		_pending_end_match = null
		if from == owner_cx_id:
			_raise_end_match(payload, now_ms, true)
			return
	if _is_owner():
		_send_control(OWNER, PackedByteArray([my_net_id]), now_ms)
		if keep_alive_ms > 0:
			_last_keep_alive_ms = now_ms - keep_alive_ms

func _lowest_cx_id(except: String) -> String:
	var lowest := 1 << 30
	var owner := ""
	if my_cx_id != except:
		lowest = my_net_id
		owner = my_cx_id
	for peer in peers:
		if peer.connected and not peer.lost and peer.net_id < lowest and peer.cx_id != except:
			lowest = peer.net_id
			owner = peer.cx_id
	return owner

func _elected_cx_id() -> String:
	return _lowest_cx_id("")

func _successor_cx_id() -> String:
	return _lowest_cx_id(owner_cx_id)

func _peer_for(cx_id: String) -> Variant:
	for peer in peers:
		if peer.cx_id == cx_id:
			return peer
	return null

func _set_owner(cx_id: String) -> void:
	if cx_id == owner_cx_id:
		return
	owner_cx_id = cx_id
	_log("the owner is now " + cx_id)
	var msg := {"op": "MIGRATE_OWNER", "cxId": cx_id}
	_add_profile_id(msg, "profileId", cx_id)
	on_system.call(msg)
