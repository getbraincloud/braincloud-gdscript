# Reliability for one direct peer link, as the C# RelayReliableChannel with PeerToPeer on: packet ids
# and resends going out; duplicate dropping and reordering coming in.
# Packets: RELAY byte, 2-byte flags/channel/packet id, 6-byte player mask (sender's net id in the low byte), data.
class_name BrainCloudDirectReliableChannel
extends RefCounted

const MAX_PACKET_ID := 0xFFF
const RELIABLE_GIVE_UP_MS := 10000

const _MAX_PACKET_ID_HISTORY := 60 * 10
const _MAX_PEER_STREAMS := 4096
const _MAX_PEER_HELD_PACKETS := 2 * _MAX_PACKET_ID_HISTORY
const _MAX_RELIABLE_RESEND_INTERVAL := 500
const _LOWER := MAX_PACKET_ID * 25 / 100
const _HIGHER := MAX_PACKET_ID * 75 / 100

var _send_packet_id := {}
var _recv_packet_id := {}
var _reliables := {}       # ack key hex -> {data, first_ms, last_ms, interval}
var _ordered := {}         # stream hex -> [{id, net_id, data}]
var _unordered_seen := {}
var _unordered_order: Array = []
var _held := 0
var _streams := 0

## a <= b with 12-bit wraparound
static func packet_le(a: int, b: int) -> bool:
	if a > _HIGHER and b <= _LOWER:
		return true
	if b > _HIGHER and a <= _LOWER:
		return false
	return a <= b

func reset() -> void:
	_send_packet_id = {}
	_recv_packet_id = {}
	_reliables = {}
	_ordered = {}
	_unordered_seen = {}
	_unordered_order = []
	_held = 0
	_streams = 0

func reliable_count() -> int:
	return _reliables.size()

## Next packet id for a stream: the header without its packet id.
func next_packet_id(stream: PackedByteArray) -> int:
	var key := stream.hex_encode()
	var id: int = _send_packet_id.get(key, 0)
	_send_packet_id[key] = (id + 1) % (MAX_PACKET_ID + 1)
	return id

## Keeps a reliable packet until acknowledged. ack_key: its 8 header bytes, which an ACK echoes.
func track_reliable(ack_key: PackedByteArray, packet: PackedByteArray, channel: int, now_ms: int) -> void:
	_reliables[ack_key.hex_encode()] = {
		"data": packet,
		"first_ms": now_ms,
		"last_ms": now_ms,
		"interval": 50 if channel <= 1 else (150 if channel == 2 else 250),
	}

func acknowledge(ack_key: PackedByteArray) -> void:
	_reliables.erase(ack_key.hex_encode())

## Resends what's due through send(packet); false when a packet has gone unacknowledged too long.
func process_resends(now_ms: int, send: Callable) -> bool:
	for p in _reliables.values():
		if now_ms - p.first_ms > RELIABLE_GIVE_UP_MS:
			return false
		if now_ms - p.last_ms > p.interval:
			p.last_ms = now_ms
			p.interval = mini(int(p.interval * 1.25), _MAX_RELIABLE_RESEND_INTERVAL)
			send.call(p.data)
	return true

## Delivers a RELAY packet and any it releases, in order, through deliver(net_id, packet).
## Returns false when too many packets are held: drop the link.
func receive(packet: PackedByteArray, deliver: Callable) -> bool:
	var rh := (packet[1] << 8) | packet[2]
	var reliable := (rh & 0x8000) != 0
	var ordered := (rh & 0x4000) != 0
	var packet_id := rh & MAX_PACKET_ID
	var net_id: int = packet[8]
	# The header without its packet id: flags, channel and mask
	var stream := (PackedByteArray([packet[1] & 0xF0]) + packet.slice(3, 9)).hex_encode()

	if ordered:
		if not _recv_packet_id.has(stream) and not _ordered.has(stream):
			if _streams >= _MAX_PEER_STREAMS:
				return false
			_streams += 1
			_ordered[stream] = []
		var prev: int = _recv_packet_id.get(stream, MAX_PACKET_ID)
		if reliable:
			if packet_le(packet_id, prev):
				return true # a duplicate
			var queue: Array = _ordered[stream]
			if packet_id != (prev + 1) % (MAX_PACKET_ID + 1):
				if queue.size() > _MAX_PACKET_ID_HISTORY or _held >= _MAX_PEER_HELD_PACKETS:
					return false
				var at := queue.size()
				for i in queue.size():
					if queue[i].id == packet_id:
						return true
					if packet_le(packet_id, queue[i].id):
						at = i
						break
				queue.insert(at, {"id": packet_id, "net_id": net_id, "data": packet})
				_held += 1
				return true
			_recv_packet_id[stream] = packet_id
			deliver.call(net_id, packet)
			while not queue.is_empty() and queue[0].id == (packet_id + 1) % (MAX_PACKET_ID + 1):
				var p: Dictionary = queue.pop_front()
				_held -= 1
				packet_id = p.id
				_recv_packet_id[stream] = packet_id
				deliver.call(p.net_id, p.data)
			return true
		if packet_le(packet_id, prev):
			return true # out of order unreliable: dropped
		_recv_packet_id[stream] = packet_id
	elif reliable:
		# A repeated header is a resend whose ACK was lost
		var ack_key := packet.slice(1, 9).hex_encode()
		if _unordered_seen.has(ack_key):
			return true
		_unordered_seen[ack_key] = true
		_unordered_order.append(ack_key)
		if _unordered_order.size() > _MAX_PACKET_ID_HISTORY:
			_unordered_seen.erase(_unordered_order.pop_front())
	deliver.call(net_id, packet)
	return true
