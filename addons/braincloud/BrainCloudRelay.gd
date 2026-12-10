# Copyright 2026 bitHeads, Inc. All Rights Reserved.
class_name BrainCloudRelay
extends RefCounted

const TO_ALL_PLAYERS := 0xFF

const CHANNEL_HIGH_PRIORITY_1 := 0
const CHANNEL_HIGH_PRIORITY_2 := 1
const CHANNEL_NORMAL_PRIORITY  := 2
const CHANNEL_LOW_PRIORITY     := 3

## Connection types (the "protocol" connect option, and get_connection_type())
const CONNECTION_TYPE_INVALID   := "invalid"
const CONNECTION_TYPE_WEBSOCKET := "ws"
const CONNECTION_TYPE_TCP       := "tcp"
const CONNECTION_TYPE_UDP       := "udp"
## Peer to peer, without a relay server, once the lobby's direct connect attempt succeeds
const CONNECTION_TYPE_DIRECT    := "direct"

const _RS_CLIENT_ERROR := 90300
const _ROOM_READY_ERROR_PREFIX := "Relay: cannot connect from ROOM_READY: "
const _ROOM_READY_NOT_AN_OBJECT := "no ROOM_READY event was given, or it is not a JSON object"
const _ROOM_READY_WRONG_EVENT := "expected a ROOM_READY event, not "
const _ROOM_READY_NO_CONNECT_DATA := "the event has no connectData"
const _ROOM_READY_NO_ADDRESS := "connectData has no address or ports"
const _ROOM_READY_NO_SECURE_WEBSOCKET := "a secure WebSocket was asked for, but this server offers none (secure relay connections are not enabled for this app, or not available from this host)"
const _ROOM_READY_BAD_TYPE := "the preferred connection type must be WEBSOCKET, TCP or UDP, not "
const _ROOM_READY_NO_PASSCODE := "the event has no passcode"
const _ROOM_READY_NO_LOBBY_ID := "the event has no lobbyId"

var _client_ref: BrainCloudClient
var _relay_comms: BrainCloudRelayComms
var _success_cb: Callable
var _failure_cb: Callable

func _init(client_ref: BrainCloudClient, relay_comms: BrainCloudRelayComms) -> void:
	_client_ref = client_ref
	_relay_comms = relay_comms

## Connects to a relay server.
##
## @param connect_options Dictionary with keys: host, port, ssl, lobbyId, passcode,
##        protocol ("ws" | "wss" | "tcp" | "udp" | "direct", defaults to "ws"/"wss" based on ssl).
##        With "direct" (ROOM_READY connectData type "direct") only lobbyId is used: players connect
##        over the sockets the direct connect attempt established.
## @param success_cb Callable invoked on successful connection
## @param failure_cb Callable invoked if connection fails
func relay_connect(connect_options: Dictionary, success_cb: Callable, failure_cb: Callable) -> void:
	_success_cb = success_cb
	_failure_cb = failure_cb

	var host: String = connect_options.get("host", "")
	var port: int = connect_options.get("port", 9301)
	var use_ssl: bool = connect_options.get("ssl", false)
	var lobby_id: String = connect_options.get("lobbyId", "")
	var passcode: String = connect_options.get("passcode", "")
	var protocol: String = connect_options.get("protocol", "wss" if use_ssl else "ws")

	_relay_comms.connect_relay(host, port, use_ssl, lobby_id, passcode, protocol)
	var result: Dictionary = await _relay_comms.connect_result

	if result.get("status", 0) == 200:
		if _success_cb.is_valid():
			_success_cb.call(result)
	else:
		if _failure_cb.is_valid():
			_failure_cb.call(result)

## Disconnects from the relay server.
func relay_disconnect() -> void:
	_relay_comms.disconnect_relay()

## Returns true if currently connected to a relay server.
func relay_is_connected() -> bool:
	return _relay_comms.is_relay_connected()

## Sends data to a player via the relay server.
##
## @param data The data to send as a PackedByteArray
## @param to_net_id The net id of the target player. Use TO_ALL_PLAYERS (0xFF) to broadcast
## @param reliable Whether to send the data reliably
## @param ordered Whether to maintain message order
## @param channel The channel to send on (CHANNEL_HIGH_PRIORITY_1 through CHANNEL_LOW_PRIORITY)
func send(data: PackedByteArray, to_net_id: int, reliable: bool, ordered: bool, channel: int) -> void:
	_relay_comms.send_relay(data, to_net_id, reliable, ordered, channel)

## Sends data to an arbitrary subset of players via a 40-bit player mask (bit N = deliver to
## the player whose net id is N). Build the mask from get_net_id_for_cx_id() lookups.
##
## @param data The data to send as a PackedByteArray
## @param player_mask 40-bit mask; bit N set = deliver to the player with net id N
## @param reliable Whether to send the data reliably
## @param ordered Whether to maintain message order
## @param channel The channel to send on (CHANNEL_HIGH_PRIORITY_1 through CHANNEL_LOW_PRIORITY)
func send_to_players(data: PackedByteArray, player_mask: int, reliable: bool, ordered: bool, channel: int) -> void:
	_relay_comms.send_relay_to_mask(data, player_mask, reliable, ordered, channel)

## Returns the net id of the player with the given connection id, or -1 if not known yet
## (e.g. no CONNECT/NET_ID system message has been received for them).
func get_net_id_for_cx_id(cx_id: String) -> int:
	return _relay_comms.get_net_id_for_cx_id(cx_id)

## Returns the connection id of the player with the given net id, or "" if not known.
func get_cx_id_for_net_id(net_id: int) -> String:
	return _relay_comms.get_cx_id_for_net_id(net_id)

## Registers a callback for incoming relay data messages.
##
## @param cb Callable invoked when relay data is received
func register_relay_callback(cb: Callable) -> void:
	_relay_comms.register_relay_callback(cb)

## Deregisters the relay data callback.
func deregister_relay_callback() -> void:
	_relay_comms.deregister_relay_callback()

## Registers a callback for relay system messages.
##
## @param cb Callable invoked when a system message is received
func register_system_callback(cb: Callable) -> void:
	_relay_comms.register_system_callback(cb)

## Deregisters the relay system callback.
func deregister_system_callback() -> void:
	_relay_comms.deregister_system_callback()

## Returns the net id assigned to this client by the relay server.
func get_net_id() -> int:
	return _relay_comms.get_net_id()

## Returns the current ping to the relay server in milliseconds.
func get_ping() -> int:
	return _relay_comms.get_ping()

## Sends the end-match packet (CL2RS_ENDMATCH opcode) to the relay server.
## The relay server broadcasts an END_MATCH system message to all players.
##
## @param json_payload Dictionary with match-end metadata (cxId, lobbyId, op)
func end_match(json_payload: Dictionary) -> void:
	_relay_comms.end_match(json_payload)

## True while connecting or connected peer to peer, without a relay server.
func is_direct() -> bool:
	return _relay_comms.is_direct()

## "ws", "tcp" or "udp" via a relay server, "direct" peer to peer, or "invalid" when not connecting or connected.
func get_connection_type() -> String:
	return _relay_comms.get_connection_type()

static func _non_empty(v) -> String:
	return v if v is String else ""

static func _port(ports: Dictionary, key: String) -> int:
	var v = ports.get(key)
	if v is String and v.is_valid_int():
		v = v.to_int()
	if (v is float and v == floorf(v)) or v is int:
		if int(v) > 0 and int(v) <= 65535:
			return int(v)
	return 0

## How to connect from a ROOM_READY event (the whole message, its data, or JSON).
## Returns {connection_type, options} or {error}.
static func resolve_room_ready(preferred_type: String, use_ssl: bool, room_ready) -> Dictionary:
	if room_ready is String:
		room_ready = JSON.parse_string(room_ready)
	if not room_ready is Dictionary:
		return {"error": _ROOM_READY_NOT_AN_OBJECT}
	var operation = room_ready.get("operation")
	if operation is String and operation != "ROOM_READY":
		return {"error": _ROOM_READY_WRONG_EVENT + operation}
	var data: Dictionary = room_ready.data if room_ready.get("data") is Dictionary else room_ready
	var cd = data.get("connectData")
	if not cd is Dictionary:
		return {"error": _ROOM_READY_NO_CONNECT_DATA}
	var lobby_id := _non_empty(data.get("lobbyId"))
	if cd.get("type") == "direct":
		# Peer to peer: no server, address or passcode, only the lobby id
		if lobby_id.is_empty():
			return {"error": _ROOM_READY_NO_LOBBY_ID}
		return {"connection_type": CONNECTION_TYPE_DIRECT, "options": {"lobbyId": lobby_id, "protocol": CONNECTION_TYPE_DIRECT}}

	preferred_type = preferred_type.to_lower()
	var connection_type := preferred_type
	var options := {}
	var address := _non_empty(cd.get("address"))
	var ports: Dictionary = cd.ports if cd.get("ports") is Dictionary else {}
	var secure_url := _non_empty(cd.get("secureUrl"))
	if address.is_empty() or not cd.get("ports") is Dictionary:
		# WSS only needs secureUrl; the server may omit address/ports
		if not (use_ssl and preferred_type == CONNECTION_TYPE_WEBSOCKET and not secure_url.is_empty()):
			return {"error": _ROOM_READY_NO_ADDRESS}
	var p := _port(ports, "gamelift")
	if p == 0:
		p = _port(ports, "i3d")
	if p > 0:
		# These hosts offer the relay on one port, over WebSocket without SSL
		if use_ssl:
			return {"error": _ROOM_READY_NO_SECURE_WEBSOCKET}
		connection_type = CONNECTION_TYPE_WEBSOCKET
		options = {"host": address, "port": p, "ssl": false}
	elif use_ssl and preferred_type == CONNECTION_TYPE_WEBSOCKET:
		# A complete wss:// URL, used as given; only brainCloud relays send one
		if secure_url.is_empty():
			return {"error": _ROOM_READY_NO_SECURE_WEBSOCKET}
		options = {"host": secure_url, "port": 0, "ssl": true}
	else:
		if not preferred_type in [CONNECTION_TYPE_WEBSOCKET, CONNECTION_TYPE_TCP, CONNECTION_TYPE_UDP]:
			return {"error": _ROOM_READY_BAD_TYPE + preferred_type}
		p = _port(ports, preferred_type)
		if p == 0:
			var offered: Array = ports.keys()
			offered.sort()
			return {"error": "the server offers no %s port (it offers %s)" % [preferred_type, ", ".join(PackedStringArray(offered))]}
		options = {"host": address, "port": p, "ssl": false}
	var passcode := _non_empty(data.get("passcode"))
	# The relay checks both when it accepts the connection
	if passcode.is_empty():
		return {"error": _ROOM_READY_NO_PASSCODE}
	if lobby_id.is_empty():
		return {"error": _ROOM_READY_NO_LOBBY_ID}
	options.passcode = passcode
	options.lobbyId = lobby_id
	options.protocol = connection_type
	return {"connection_type": connection_type, "options": options}

## Connects using a lobby's ROOM_READY event (the message the lobby callback received, its data, or JSON),
## for whichever kind of server the lobby launched:
##   Direct (connectData type "direct", see enable_direct_connect): peer to peer; preferred_type and use_ssl
##   don't apply. brainCloud relay and Edgegap: the port for preferred_type ("ws", "tcp", "udp"), no
##   fallback; with use_ssl and "ws", the server's secureUrl. GameLift and i3D: their one port, over WebSocket.
## use_ssl applies only to WebSocket and never falls back to insecure. An unusable event goes to
## failure_cb({status 403, reason_code 90300}).
func connect_from_room_ready(preferred_type: String, use_ssl: bool, room_ready, success_cb: Callable, failure_cb: Callable) -> void:
	var r := resolve_room_ready(preferred_type, use_ssl, room_ready)
	if r.has("error"):
		_client_ref.log(_ROOM_READY_ERROR_PREFIX + r.error)
		if failure_cb.is_valid():
			failure_cb.call({"status": 403, "reason_code": _RS_CLIENT_ERROR, "status_message": _ROOM_READY_ERROR_PREFIX + r.error})
		return
	await relay_connect(r.options, success_cb, failure_cb)

## What connect_from_room_ready would connect with, without connecting: {connection_type, options} or {error}.
func try_get_connect_options_from_room_ready(preferred_type: String, use_ssl: bool, room_ready) -> Dictionary:
	return resolve_room_ready(preferred_type, use_ssl, room_ready)

## Opts this player in to direct connect: players in a small relay lobby connect peer to peer instead
## of through a relay server. Off by default; always off on the web (no UDP).
## Call once after initializing; lasts through RTT reconnects and logins. While on, each RTT connect
## tests the network and reports it; a lobby tries direct connect only if every member can.
## Direct connect shares IP addresses within the lobby. Turning it off withdraws the report.
func enable_direct_connect(enable: bool) -> void:
	_client_ref._direct_probe.set_enabled(enable)

func is_direct_connect_enabled() -> bool:
	return _client_ref._direct_probe.is_enabled()

## Whether direct connect offers local-network addresses, so players behind one router can connect.
## On by default except on iOS, where it may prompt for local network access (NSLocalNetworkUsageDescription).
func set_direct_connect_local_addresses(include: bool) -> void:
	_client_ref._direct_connector.include_local_addresses = include

func get_direct_connect_local_addresses() -> bool:
	return _client_ref._direct_connector.include_local_addresses

## Sends DIRECT_STATUS to the system callback: direct connect progress for a loading screen or HUD.
## Off by default. Sent on register, on change, and each second while timers move. No addresses.
##   stage: None, Gathering, Punching, Reached (waiting for ROOM_READY), Failed (relay used), Connected.
##   peers[].state: punching, reached; then waiting, connected, quiet (2s+ silent), left, lost.
##   { op: "DIRECT_STATUS", enabled, networkTest: "Accepted", natMapping: "eim", udp, stage, lobbyId,
##     msLeft, lastEvent, peers: [ { profileId, cxId, netId, state, rttMs, silentMs } ] }
func enable_direct_status(enable: bool) -> void:
	_relay_comms.set_direct_status_enabled(enable)

func is_direct_status_enabled() -> bool:
	return _relay_comms.is_direct_status_enabled()

## Retries peers lost to silence with this match's keys and addresses; no new attempt. Peers that left
## aren't retried. False outside a running direct match. A player that left mid-match can instead
## connect "direct" to the same lobby within 60 seconds, unless the match ended.
func resume_direct() -> bool:
	return _relay_comms.resume_direct()

## Lobby of a match this player left that it can still rejoin with a "direct" connect, or "".
func get_resumable_direct_lobby_id() -> String:
	return _relay_comms.get_resumable_direct_lobby_id()
