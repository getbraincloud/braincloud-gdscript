# Direct connect against the server: the network report after RTT connects, withdrawn when turned off.
# Mirrors C# TestDirectConnectReport. Skipped where the server sends no stun section.
# The handshake and mesh are covered offline in direct_test.gd.
extends RefCounted

func run(bc: BCTest) -> void:
	await test_report_and_withdraw(bc)

func _settled(bc: BCTest, get_state: Callable, seconds: float) -> bool:
	var until := Time.get_ticks_msec() + int(seconds * 1000)
	while Time.get_ticks_msec() < until:
		var s: String = get_state.call()
		if s == "Accepted" or s == "Failed":
			return true
		await bc.get_tree().process_frame
	return false

func test_report_and_withdraw(bc: BCTest) -> void:
	bc.begin_test("direct_connect_report_after_rtt_connects_and_withdraw_when_turned_off")
	var client: BrainCloudClient = bc.bc_wrapper.braincloud_client
	# Direct connect is only deployed on internal for now
	if not client._comms.get_server_url().contains("//api.internal.braincloudservers.com"):
		bc.expect_true(true, "skipping — direct connect is only on internal for now")
		return
	var relay := bc.bc_wrapper.relay_service
	var probe := client._direct_probe
	relay.enable_direct_connect(true)
	bc.expect_true(relay.is_direct_connect_enabled(), "enabled")
	var result := [{}]
	await bc.bc_wrapper.rtt_service.enable_rtt("WEBSOCKET", func(r): result[0] = r, func(r): result[0] = r)
	if result[0].get("status", 0) != 200:
		bc.expect_true(false, "enable_rtt failed: " + str(result[0]))
		relay.enable_direct_connect(false)
		return
	if not probe.stun_section_received:
		bc.expect_true(true, "skipping — the server sent no stun section: no STUN service here, or the app's plan has no direct connect")
		relay.enable_direct_connect(false)
		bc.bc_wrapper.rtt_service.disable_rtt()
		return
	bc.expect_true(probe.state != "None", "the server sent a stun section but no test started")
	var settled: bool = await _settled(bc, func(): return probe.state, 10.0)
	bc.expect_true(settled, "the report was not settled; state " + probe.state)
	bc.expect_eq(probe.state, "Accepted")
	print("    Network test: %s, UDP %s (%s)" % [probe.last_report.get("mapping"), probe.last_report.get("udp"), probe.last_report.get("detail")])

	relay.enable_direct_connect(false)
	bc.expect_false(relay.is_direct_connect_enabled())
	bc.expect_true(probe.state == "None" and probe.last_report.is_empty())
	bc.expect_eq(probe.withdrawal_state, "Sent", "turning it off sends a withdrawal")
	settled = await _settled(bc, func(): return probe.withdrawal_state, 5.0)
	bc.expect_eq(probe.withdrawal_state, "Accepted", "withdrawal")
	bc.bc_wrapper.rtt_service.disable_rtt()
