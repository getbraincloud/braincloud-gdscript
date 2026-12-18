@tool
class_name BrainCloudOAuthServer
extends RefCounted

# Loopback HTTP listener used to catch the OAuth2 redirect during the plugin's
# "Log in with brainCloud" flow. Godot has no HttpListener equivalent, so this
# speaks just enough raw HTTP over a TCPServer to read one GET request and reply.

signal code_received(code: String, state: String)
signal login_error(message: String)

# Same page as every brainCloud plugin's login callback (modelled on Portal-X's device approval).
const _LANDING_CSS := "html,body{height:100%;margin:0}body{display:flex;align-items:center;justify-content:center;background:#121212;color:#fff;font:16px/1.5 system-ui,-apple-system,\"Segoe UI\",Roboto,sans-serif;text-align:center}main{display:flex;flex-direction:column;align-items:center;gap:12px;padding:24px}img{height:32px;margin-bottom:8px}h1{margin:0;font-size:1.25em;font-weight:600;color:#009FFF}p{margin:0}a{margin-top:4px;padding:6px 16px;border-radius:4px;background:#1565c0;color:#fff;font-size:14px;font-weight:500;letter-spacing:.03em;text-transform:uppercase;text-decoration:none}a:hover{background:#1976d2}"
const _LOGO_PATH := "res://addons/braincloud/braincloud_logo.png"

## Shown by the "Continue to the Portal" button.
var portal_url: String = ""

var _server: TCPServer = null
var _conn: StreamPeerTCP = null
var _buffer: String = ""
var _active: bool = false


func start(port: int) -> bool:
	stop()
	_server = TCPServer.new()
	if _server.listen(port, "127.0.0.1") != OK:
		_server = null
		return false
	_active = true
	return true


func is_active() -> bool:
	return _active


func poll() -> void:
	if not _active:
		return

	if _conn == null:
		if _server != null and _server.is_connection_available():
			_conn = _server.take_connection()
			_buffer = ""
		return

	_conn.poll()
	var status := _conn.get_status()
	if status != StreamPeerTCP.STATUS_CONNECTED:
		_conn = null
		return

	var available := _conn.get_available_bytes()
	if available > 0:
		var chunk := _conn.get_partial_data(available)
		if chunk[0] == OK:
			_buffer += (chunk[1] as PackedByteArray).get_string_from_utf8()

	if "\r\n\r\n" in _buffer or "\n\n" in _buffer:
		_handle_request(_buffer)


func stop() -> void:
	_active = false
	if _conn != null:
		_conn.disconnect_from_host()
		_conn = null
	if _server != null:
		_server.stop()
		_server = null
	_buffer = ""


func _handle_request(raw: String) -> void:
	var conn := _conn
	_conn = null
	_active = false
	if _server != null:
		_server.stop()
		_server = null

	var first_line := raw.split("\n")[0].strip_edges()
	var parts := first_line.split(" ")
	var path_and_query := parts[1] if parts.size() > 1 else ""

	var query := ""
	var q_index := path_and_query.find("?")
	if q_index != -1:
		query = path_and_query.substr(q_index + 1)

	var params: Dictionary = {}
	for pair in query.split("&"):
		if pair.is_empty():
			continue
		var kv := pair.split("=", true, 1)
		var key: String = kv[0].uri_decode()
		var value: String = kv[1].uri_decode() if kv.size() > 1 else ""
		params[key] = value

	var ok: bool = params.has("code") and params.has("state")
	_send_response(conn, ok)

	if ok:
		code_received.emit(params["code"], params["state"])
	else:
		login_error.emit("Redirect did not include a code and/or state parameter.")


func _landing_html(ok: bool) -> String:
	var logo := ""
	var logo_bytes := FileAccess.get_file_as_bytes(_LOGO_PATH)
	if not logo_bytes.is_empty():
		logo = '<img src="data:image/png;base64,%s" alt="brainCloud">' % Marshalls.raw_to_base64(logo_bytes)
	var body := ""
	if ok:
		body = '<h1>Login approved</h1><p>You can close this window and return to Godot.</p>'
		if not portal_url.is_empty():
			body += '<a href="%s">Continue to the Portal</a>' % portal_url.xml_escape()
	else:
		body = "<h1>Login didn't complete</h1><p>Return to Godot for details.</p>"
	return ('<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">'
		+ '<title>brainCloud</title><style>%s</style></head><body><main>%s%s</main></body></html>') % [_LANDING_CSS, logo, body]


func _send_response(conn: StreamPeerTCP, ok: bool) -> void:
	var body := _landing_html(ok).to_utf8_buffer()
	var header := "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % body.size()
	conn.put_data(header.to_utf8_buffer())
	conn.put_data(body)
	conn.disconnect_from_host()
