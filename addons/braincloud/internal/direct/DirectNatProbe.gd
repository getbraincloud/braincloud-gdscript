# Tests the player's network for direct connect and reports it (rttRegistration SET_NAT_INFO), once per
# RTT connection. Never sends addresses. As the C# NatProbe, without threads: update() pumps it.
class_name BrainCloudDirectNatProbe
extends RefCounted

const VERSION := 1
const NONE := "None"
const TESTING := "Testing"
const SENT := "Sent"
const ACCEPTED := "Accepted"
const FAILED := "Failed"

var client: BrainCloudClient
var enabled := false
var rtt_connected := false
var tested_this_connection := false
var test_reported := false
var generation := 0
var withdrawals := 0
var state := NONE
var withdrawal_state := NONE
var last_report: Dictionary = {}
var stun_section_received := false
var stun_host := ""
var stun_port := 0
var stun_token := PackedByteArray()
var stun_ipv6_only := false
## send(service, operation, data, cb(response)) in place of the client's; for tests
var send_for_tests: Callable

var _stun_servers = null  # Array once resolved
var _resolve_id := -1
var _test = null          # {udp, probe, generation} while testing

func _init(p_client: BrainCloudClient) -> void:
	client = p_client

## Why this platform can't connect directly, or "" when it can.
static func unsupported_reason() -> String:
	if OS.has_feature("web"):
		return "browsers have no UDP sockets"
	if not BrainCloudDirectPacket.crypto_available():
		return "this Godot build has no Crypto/HMACContext"
	return ""

static func now_ms() -> int:
	return Time.get_ticks_msec()

func _log(msg: String) -> void:
	if client:
		client.log("Direct connect: " + msg)

## Up to two IPv4 STUN addresses ([[ip, port], ...]) from resolved addresses, and whether all were IPv6.
static func pick_ipv4(addresses: PackedStringArray, port: int) -> Dictionary:
	var servers := []
	var seen := {}
	var any_v6 := false
	for a in addresses:
		if a.contains(":"):
			any_v6 = true
		elif a.is_valid_ip_address() and servers.size() < 2 and not seen.has(a):
			seen[a] = true
			servers.append([a, port])
	return {"servers": servers, "ipv6_only": servers.is_empty() and any_v6}

## Off by default. On while RTT is connected tests now; off withdraws any report sent.
func set_enabled(on: bool) -> void:
	if on and not unsupported_reason().is_empty():
		on = false
	if on == enabled:
		return
	enabled = on
	generation += 1
	if on:
		_start()
		return
	_stop_test()
	tested_this_connection = false
	var reported := test_reported
	test_reported = false
	last_report = {}
	state = NONE
	# Not after logout: the server drops the report with the connection
	if rtt_connected and reported and (client == null or client.is_authenticated()):
		_withdraw()

func is_enabled() -> bool:
	return enabled

## The stun section of a REQUEST_CLIENT_CONNECTION response (null if absent).
func set_stun_section(stun) -> void:
	stun_host = ""
	stun_port = 0
	stun_token = PackedByteArray()
	_stun_servers = null
	_resolve_id = -1
	stun_section_received = stun != null
	if not stun is Dictionary:
		return
	if stun.get("host") is String and (stun.get("port") is float or stun.get("port") is int):
		stun_host = stun.host
		stun_port = int(stun.port)
	if stun.get("token") is String:
		stun_token = Marshalls.base64_to_raw(stun.token)

func has_stun() -> bool:
	return not stun_host.is_empty()

## STUN addresses for this connection, resolved once and shared with the connector. Blocks if the
## background lookup hasn't finished.
func stun_servers() -> Array:
	if _stun_servers == null and has_stun():
		_cancel_resolve()
		var picked := pick_ipv4(IP.resolve_hostname_addresses(stun_host, IP.TYPE_ANY), stun_port)
		_stun_servers = picked.servers
		stun_ipv6_only = picked.ipv6_only
	return _stun_servers if _stun_servers != null else []

func _cancel_resolve() -> void:
	if _resolve_id >= 0:
		IP.erase_resolve_item(_resolve_id)
		_resolve_id = -1

func on_rtt_connected() -> void:
	generation += 1
	rtt_connected = true
	tested_this_connection = false
	test_reported = false
	last_report = {}
	state = NONE
	withdrawals += 1
	withdrawal_state = NONE
	_start()

func on_rtt_disconnected() -> void:
	generation += 1
	rtt_connected = false
	tested_this_connection = false
	test_reported = false
	_stop_test()

func _stop_test() -> void:
	if _test != null:
		_test.udp.close()
		_test = null

func _start() -> void:
	if not enabled or not rtt_connected or tested_this_connection or not has_stun():
		return
	tested_this_connection = true
	state = TESTING
	if _stun_servers == null and _resolve_id < 0:
		# Looked up in the background; update() opens the socket once it's done
		_resolve_id = IP.resolve_hostname_queue_item(stun_host, IP.TYPE_ANY)
	_test = {"udp": null, "probe": null, "generation": generation}
	_open_when_resolved()

func _open_when_resolved() -> void:
	if _stun_servers == null:
		if _resolve_id < 0:
			stun_servers()
		else:
			var status := IP.get_resolve_item_status(_resolve_id)
			if status == IP.RESOLVER_STATUS_WAITING:
				return
			var addresses := IP.get_resolve_item_addresses(_resolve_id) if status == IP.RESOLVER_STATUS_DONE else []
			_cancel_resolve()
			var picked := pick_ipv4(PackedStringArray(addresses), stun_port)
			_stun_servers = picked.servers
			stun_ipv6_only = picked.ipv6_only
	var servers: Array = _stun_servers
	if servers.is_empty():
		_test = null
		var detail := "the STUN host resolves to IPv6 addresses only, so this network looks IPv6-only; direct connect needs IPv4, so this player's lobbies will use the relay" \
			if stun_ipv6_only else "the STUN host has no IPv4 address"
		_finish({"mapping": "unknown", "udp": false, "detail": detail})
		return
	var udp := PacketPeerUDP.new()
	var err := udp.bind(0, "0.0.0.0")
	if err != OK:
		_test = null
		_finish({"mapping": "unknown", "udp": false, "detail": "could not open a UDP socket: " + error_string(err)})
		return
	_test.udp = udp
	_test.probe = BrainCloudDirectStun.new_probe(udp, servers, stun_token, 3, 400)

## The report for a probe's results.
static func summarize(results: Array) -> Dictionary:
	var answered := 0
	var no_route := 0
	var first_error := ""
	var public := {}
	for r in results:
		if r.has("ip"):
			answered += 1
			if public.is_empty():
				public = r
		elif first_error.is_empty():
			first_error = r.get("error", "")
		if r.get("no_route", false):
			no_route += 1
	var detail := "%d of %d STUN addresses answered" % [answered, results.size()]
	if answered < results.size() and not first_error.is_empty():
		detail += "; " + first_error
	if results.size() > 0 and no_route == results.size():
		detail += ". This network has no IPv4 route, so it looks IPv6-only; direct connect needs IPv4, so this player's lobbies will use the relay"
	return {"mapping": BrainCloudDirectStun.classify_mapping(results), "udp": answered > 0, "public": public, "detail": detail}

func _finish(report: Dictionary) -> void:
	_stop_test()
	if not rtt_connected or not enabled:
		return
	test_reported = true
	_send(report)

func update() -> void:
	if _test == null:
		return
	if _test.generation != generation:
		_stop_test()
		return
	if _test.probe == null:
		_open_when_resolved()
		return
	_test.probe.receive()
	if _test.probe.update(now_ms()):
		_finish(summarize(_test.probe.get_results()))

## natInfo for SET_NAT_INFO; never holds an address.
static func nat_info(report: Dictionary) -> Dictionary:
	return {"v": VERSION, "mapping": report.get("mapping", "unknown"), "udp": report.get("udp", false) == true,
		"crypto": BrainCloudDirectPacket.supported_ciphers()}

func _send(report: Dictionary) -> void:
	var missing := BrainCloudDirectPacket.take_missing_note()
	if not missing.is_empty():
		print("[brainCloud] Direct connect: no encryption, so direct traffic is authenticated only (hmac-sha256): " + missing)
	_log("network report: mapping %s, UDP %s (%s)" % [report.mapping, "works" if report.udp else "got no answer", report.get("detail", "")])
	last_report = report
	state = SENT
	var gen := generation
	_post(report, "Direct connect network report failed: ", func(accepted: bool) -> void:
		if gen == generation:
			state = ACCEPTED if accepted else FAILED)

func _withdraw() -> void:
	_log("turned off: withdrawing the network report")
	withdrawal_state = SENT
	withdrawals += 1
	var withdrawal := withdrawals
	_post({"mapping": "unknown", "udp": false}, "Direct connect network report withdrawal failed: ", func(accepted: bool) -> void:
		if withdrawal == withdrawals:
			withdrawal_state = ACCEPTED if accepted else FAILED)

func _post(report: Dictionary, failure_log: String, answered: Callable) -> void:
	BrainCloudDirectNatProbe.request(client, send_for_tests, ServiceName.RTT_REGISTRATION, "SET_NAT_INFO", {"natInfo": nat_info(report)},
		func(r: Dictionary) -> void:
			var ok: bool = r.get("status", 0) == 200
			answered.call(ok)
			if not ok:
				_log(failure_log + "%s %s %s" % [r.get("status"), r.get("reason_code"), r.get("status_message")]))

## A brainCloud call whose response goes to cb(response).
static func request(p_client: BrainCloudClient, override: Callable, service: String, operation: String, data: Dictionary, cb: Callable) -> void:
	if override.is_valid():
		override.call(service, operation, data, cb)
		return
	if p_client == null:
		return
	var sc := ServerCall.new(service, operation, data)
	sc.response_received.connect(func(r: Dictionary) -> void: cb.call(r), CONNECT_ONE_SHOT)
	p_client.send_request(sc)
