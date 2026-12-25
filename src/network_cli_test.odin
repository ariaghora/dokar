package dokar

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import "core:time"

@(test)
test_cidr_overlap_and_subnet_ip_mac_allocation :: proc(t: ^testing.T) {
	n1, m1, p1, ok1 := parse_cidr("172.20.0.5/24")
	testing.expect(t, ok1, "parse_cidr normalizes host bits")
	testing.expect_value(t, p1, u8(24))
	testing.expect_value(t, u32_to_ipv4(n1), [4]u8{172, 20, 0, 0})
	testing.expect_value(t, u32_to_ipv4(m1), [4]u8{255, 255, 255, 0})

	n2, m2, _, ok2 := parse_cidr("172.20.0.0/16")
	n3, m3, _, ok3 := parse_cidr("172.21.0.0/24")
	testing.expect(t, ok2 && ok3, "valid CIDRs parse")
	testing.expect(t, cidr_overlaps(n1, m1, n2, m2), "172.20.0.0/24 overlaps 172.20.0.0/16")
	testing.expect(t, !cidr_overlaps(n1, m1, n3, m3), "172.20.0.0/24 does not overlap 172.21.0.0/24")

	// Invalid CIDRs rejected
	for bad in ([?]string{"", "172.20.0.0", "172.20.0.0/31", "172.20.0.0/32", "172.20.0.0/7", "999.0.0.0/24", "abc/24"}) {
		_, _, _, bok := parse_cidr(bad)
		testing.expectf(t, !bok, "bad CIDR '%s' must be rejected", bad)
	}

	// Deterministic non-colliding IP allocation & preferred IP preservation
	ip1, gw1, dns1, nm1, plen1, aok1 := allocate_ip_on_subnet("172.20.0.0/24", "172.20.0.1", "172.20.0.1", "aaaa00000001", "", nil)
	testing.expect(t, aok1, "first allocation succeeds")
	testing.expect_value(t, gw1, [4]u8{172, 20, 0, 1})
	testing.expect_value(t, dns1, [4]u8{172, 20, 0, 1})
	testing.expect_value(t, nm1, [4]u8{255, 255, 255, 0})
	testing.expect_value(t, plen1, u8(24))
	testing.expect(t, ip1 != gw1 && ip1[0] == 172 && ip1[1] == 20 && ip1[2] == 0 && ip1[3] >= 2 && ip1[3] <= 254, "allocated IP in usable host range")

	// Same container_id gives deterministic IP when free, and avoids collision when already taken.
	ip1_again, _, _, _, _, aok1b := allocate_ip_on_subnet("172.20.0.0/24", "172.20.0.1", "172.20.0.1", "aaaa00000001", "", nil)
	testing.expect(t, aok1b && ip1_again == ip1, "same container ID allocates deterministically")

	used := [?][4]u8{ip1}
	ip2, _, _, _, _, aok2 := allocate_ip_on_subnet("172.20.0.0/24", "172.20.0.1", "172.20.0.1", "aaaa00000001", "", used[:])
	testing.expect(t, aok2 && ip2 != ip1 && ip2 != gw1, "collision shifts cleanly to next free host IP")

	// Preferred IP honored when free, falls back when already occupied.
	ip_pref, _, _, _, _, aokp := allocate_ip_on_subnet("172.20.0.0/24", "172.20.0.1", "172.20.0.1", "bbbb00000002", "172.20.0.42", nil)
	testing.expect(t, aokp && ip_pref == [4]u8{172, 20, 0, 42}, "preferred IP preserved")

	// MAC derivation is locally-administered unicast and bijective with IPv4.
	mac := mac_for_container_ipv4({172, 20, 0, 42})
	testing.expect_value(t, mac, [6]u8{0x02, 0x42, 172, 20, 0, 42})
	testing.expect(t, (mac[0] & 1) == 0 && (mac[0] & 2) != 0, "MAC is locally administered unicast")
}

@(test)
test_network_store_crud_ls_inspect_rm_and_prune :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar-netcli-test-%d-%d", posix.getpid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	ndir := fmt.aprintf("%s/networks", base)
	cdir := fmt.aprintf("%s/run/containers", base)
	defer delete(ndir)
	defer delete(cdir)

	// 1. Fresh dir lists built-in bridge and none networks.
	init_nets := list_networks_in_dir(ndir)
	defer destroy_network_records(init_nets)
	testing.expect_value(t, len(init_nets), 2)
	if len(init_nets) == 2 {
		testing.expect_value(t, init_nets[0].name, "bridge")
		testing.expect_value(t, init_nets[0].subnet, BUILTIN_BRIDGE_SUBNET)
		testing.expect_value(t, init_nets[1].name, "none")
		testing.expect_value(t, init_nets[1].driver, "null")
	}

	// 2. Auto-allocated non-overlapping subnets across multiple networks.
	labels := [?]Network_Label{{key = "com.dokar.env", value = "test"}}
	n_app, err1, ok1 := create_network_in_dir(ndir, "appnet", "bridge", "", "", labels[:])
	defer destroy_network_record(&n_app)
	defer delete(err1)
	testing.expectf(t, ok1, "create appnet failed: %s", err1)
	testing.expect_value(t, n_app.subnet, "172.20.0.0/24")
	testing.expect_value(t, n_app.gateway, "172.20.0.1")

	n_db, err2, ok2 := create_network_in_dir(ndir, "dbnet", "bridge", "", "")
	defer destroy_network_record(&n_db)
	defer delete(err2)
	testing.expectf(t, ok2, "create dbnet failed: %s", err2)
	testing.expect_value(t, n_db.subnet, "172.20.1.0/24")
	testing.expect_value(t, n_db.gateway, "172.20.1.1")

	// 3. Explicit subnet & gateway; overlap and duplicate rejections.
	n_custom, err3, ok3 := create_network_in_dir(ndir, "custom", "bridge", "10.99.0.0/24", "10.99.0.254")
	defer destroy_network_record(&n_custom)
	defer delete(err3)
	testing.expectf(t, ok3, "create custom failed: %s", err3)
	testing.expect_value(t, n_custom.subnet, "10.99.0.0/24")
	testing.expect_value(t, n_custom.gateway, "10.99.0.254")

	// Duplicate name rejected
	n_dup, err_dup, ok_dup := create_network_in_dir(ndir, "appnet", "bridge", "", "")
	defer destroy_network_record(&n_dup)
	defer delete(err_dup)
	testing.expect(t, !ok_dup, "duplicate network name must fail")

	// Overlapping subnet rejected (overlaps appnet 172.20.0.0/24 and built-in bridge 10.0.2.0/24)
	n_ov1, err_ov1, ok_ov1 := create_network_in_dir(ndir, "ov1", "bridge", "172.20.0.0/16", "")
	defer destroy_network_record(&n_ov1)
	defer delete(err_ov1)
	testing.expect(t, !ok_ov1, "overlapping subnet with appnet must fail")

	n_ov2, err_ov2, ok_ov2 := create_network_in_dir(ndir, "ov2", "bridge", "10.0.2.0/24", "")
	defer destroy_network_record(&n_ov2)
	defer delete(err_ov2)
	testing.expect(t, !ok_ov2, "overlapping subnet with built-in bridge must fail")

	// Reserved name rejected
	n_res, err_res, ok_res := create_network_in_dir(ndir, "bridge", "bridge", "", "")
	defer destroy_network_record(&n_res)
	defer delete(err_res)
	testing.expect(t, !ok_res, "reserved network name must fail")

	// 4. Attach a running container to appnet -> inspect shows it, rm refuses, prune protects it!
	fake_alive :: proc(pid: i32) -> bool { return pid == 42424 }
	c_rec := Container_Record{
		id           = "112233445566",
		name         = "web",
		pid          = 42424,
		image        = "alpine",
		command      = "sleep 60",
		created_unix = time.to_unix_seconds(time.now()),
		mem_mib      = 128,
		vcpus        = 1,
		network_mode = "appnet",
		status       = "running",
	}
	cpath, csok := save_container_record(cdir, c_rec)
	defer delete(cpath)
	testing.expect(t, csok, "save running container attached to appnet")

	// Write matching peer file so inspect reports live IP/MAC.
	pdir := network_peers_dir(ndir, "appnet")
	defer delete(pdir)
	pfile := join_dir_file(pdir, "112233445566.peer")
	defer delete(pfile)
	_ = os.write_entire_file(pfile, transmute([]u8)string("id=112233445566\npid=42424\nip=172.20.0.9\nmac=02:42:ac:14:00:09\nname=web\n"))

	// Inspect JSON parses cleanly and contains IPAM + Containers + Labels.
	ins_json, ins_errs, ins_code := inspect_networks_in_dir(ndir, cdir, []string{"appnet", "bridge"}, fake_alive)
	defer delete(ins_json)
	defer {
		for e in ins_errs do delete(e)
		delete(ins_errs)
	}
	testing.expect_value(t, ins_code, 0)
	jval, jerr := json.parse(transmute([]u8)ins_json)
	testing.expect(t, jerr == .None, "network inspect output must be valid JSON")
	if jerr == .None {
		defer json.destroy_value(jval)
		arr, is_arr := jval.(json.Array)
		testing.expect(t, is_arr && len(arr) == 2, "inspect returns JSON array of 2 networks")
		if is_arr && len(arr) == 2 {
			obj0 := arr[0].(json.Object)
			testing.expect_value(t, obj0["Name"].(json.String), "appnet")
			containers_obj := obj0["Containers"].(json.Object)
			c_entry := containers_obj["112233445566"].(json.Object)
			testing.expect_value(t, c_entry["Name"].(json.String), "web")
			testing.expect_value(t, c_entry["IPv4Address"].(json.String), "172.20.0.9/24")
			testing.expect_value(t, c_entry["MacAddress"].(json.String), "02:42:ac:14:00:09")
		}
	}

	// rm refuses appnet (active running container) and refuses built-in bridge, but removes dbnet.
	rm_out, rm_code := remove_networks_in_dir(ndir, cdir, []string{"appnet", "bridge", "dbnet"}, fake_alive)
	defer destroy_network_rm_outcomes(rm_out)
	testing.expect_value(t, rm_code, 1)
	testing.expect_value(t, len(rm_out), 3)
	if len(rm_out) == 3 {
		testing.expect(t, !rm_out[0].removed && strings.contains(rm_out[0].err_msg, "active endpoints"), "appnet protected while container running")
		testing.expect(t, !rm_out[1].removed && strings.contains(rm_out[1].err_msg, "pre-defined"), "built-in bridge protected")
		testing.expect(t, rm_out[2].removed, "unused dbnet removed")
	}

	// prune removes unused custom network, protects active appnet & built-ins.
	pr_res, pr_code := prune_networks_in_dir(ndir, cdir, fake_alive)
	defer destroy_network_prune_result(&pr_res)
	testing.expect_value(t, pr_code, 0)
	testing.expect_value(t, len(pr_res.deleted), 1)
	if len(pr_res.deleted) == 1 {
		testing.expect_value(t, pr_res.deleted[0], "custom")
	}

	// Once container is no longer alive, rm appnet succeeds.
	none_alive :: proc(pid: i32) -> bool { _ = pid; return false }
	rm_out2, rm_code2 := remove_networks_in_dir(ndir, cdir, []string{"appnet"}, none_alive)
	defer destroy_network_rm_outcomes(rm_out2)
	testing.expect_value(t, rm_code2, 0)
	testing.expect(t, len(rm_out2) == 1 && rm_out2[0].removed, "appnet removed once containers exit")

	// ls formatting
	ls_nets := list_networks_in_dir(ndir)
	defer destroy_network_records(ls_nets)
	ls_table := format_network_ls_output(ls_nets, false)
	defer delete(ls_table)
	ls_quiet := format_network_ls_output(ls_nets, true)
	defer delete(ls_quiet)
	testing.expect(t, strings.contains(ls_table, "NETWORK ID") && strings.contains(ls_table, "bridge") && strings.contains(ls_table, "none"), "ls table has headers and built-ins")
	testing.expect(t, strings.contains(ls_quiet, BUILTIN_BRIDGE_NETWORK_ID), "ls -q prints IDs")
}

@(test)
test_network_cli_arg_parsers :: proc(t: ^testing.T) {
	c1, ok1 := parse_network_create_args([]string{"--driver", "bridge", "--subnet=172.25.0.0/24", "--gateway", "172.25.0.1", "--label", "proj=demo", "my-net"})
	defer destroy_network_create_cli_options(&c1)
	testing.expect(t, ok1, "valid network create parses")
	testing.expect_value(t, c1.name, "my-net")
	testing.expect_value(t, c1.driver, "bridge")
	testing.expect_value(t, c1.subnet, "172.25.0.0/24")
	testing.expect_value(t, c1.gateway, "172.25.0.1")
	testing.expect_value(t, len(c1.labels), 1)

	// --gateway without --subnet rejected
	c_bad1, ok_b1 := parse_network_create_args([]string{"--gateway", "172.25.0.1", "my-net"})
	defer destroy_network_create_cli_options(&c_bad1)
	testing.expect(t, !ok_b1, "gateway without subnet must fail")

	// unsupported driver rejected
	c_bad2, ok_b2 := parse_network_create_args([]string{"-d", "overlay", "my-net"})
	defer destroy_network_create_cli_options(&c_bad2)
	testing.expect(t, !ok_b2, "unsupported driver must fail")

	// ls, inspect, rm, prune parsers
	ls1, ls_ok := parse_network_ls_args([]string{"-q"})
	testing.expect(t, ls_ok && ls1.quiet, "network ls -q parses")

	ins1, ins_ok := parse_network_inspect_args([]string{"bridge", "appnet"})
	defer destroy_network_inspect_cli_options(&ins1)
	testing.expect(t, ins_ok && len(ins1.names) == 2, "network inspect parses multiple targets")

	rm1, rm_ok := parse_network_rm_args([]string{"appnet"})
	defer destroy_network_rm_cli_options(&rm1)
	testing.expect(t, rm_ok && len(rm1.names) == 1, "network rm parses")

	pr1, pr_ok := parse_network_prune_args([]string{"-f"})
	testing.expect(t, pr_ok && pr1.force, "network prune -f parses")
}

@(test)
test_run_args_custom_network_and_aliases :: proc(t: ^testing.T) {
	mock_env :: proc(key: string, allocator := context.allocator) -> (string, bool) {
		_ = key
		_ = allocator
		return "", false
	}

	o1, ok1 := parse_run_args_with_env([]string{
		"--network", "appnet",
		"--network-alias", "api",
		"--network-alias=backend.internal",
		"alpine", "sh",
	}, mock_env)
	defer destroy_run_cli_options(&o1)
	testing.expect(t, ok1, "custom --network and repeatable --network-alias must parse")
	testing.expect_value(t, o1.enable_net, true)
	testing.expect_value(t, o1.network, "appnet")
	testing.expect_value(t, len(o1.network_aliases), 2)
	if len(o1.network_aliases) == 2 {
		testing.expect_value(t, o1.network_aliases[0], "api")
		testing.expect_value(t, o1.network_aliases[1], "backend.internal")
	}

	// Default bridge with --network-alias parses (used by compose capability probe).
	o2, ok2 := parse_run_args_with_env([]string{"--network-alias", "web", "alpine"}, mock_env)
	defer destroy_run_cli_options(&o2)
	testing.expect(t, ok2 && o2.enable_net && len(o2.network_aliases) == 1, "--network-alias on default network parses")

	// Invalid combinations must fail cleanly with zero leaks.
	bad_cases := [?][]string{
		{"--network=none", "--network-alias", "web", "alpine"},
		{"--network-alias", "web", "--net=none", "alpine"},
		{"--network-alias", "bad/alias", "alpine"},
		{"--network-alias", "trailing.", "alpine"},
		{"--network-alias"},
		{"--network", "host", "alpine"},
		{"--network", "bad/net", "alpine"},
		{
			"--network", "appnet",
			"--network-alias", "a1", "--network-alias", "a2", "--network-alias", "a3",
			"--network-alias", "a4", "--network-alias", "a5", "--network-alias", "a6",
			"--network-alias", "a7", "--network-alias", "a8", "--network-alias", "a9",
			"alpine",
		},
	}
	for bad in bad_cases {
		bo, bok := parse_run_args_with_env(bad, mock_env)
		defer destroy_run_cli_options(&bo)
		testing.expect(t, !bok, "invalid network / alias option must fail")
	}

	// parse_inspect_args supports --type network.
	io1, iok1 := parse_inspect_args([]string{"--type", "network", "appnet"})
	defer destroy_inspect_cli_options(&io1)
	testing.expect(t, iok1 && io1.mode == .Network_Only && len(io1.targets) == 1, "inspect --type network parses")
}

@(test)
test_container_network_state_endpoint_collision_and_inspect_type_network :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar-netint-test-%d-%d", posix.getpid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	env := Env_Paths{dokar_home = base}
	ndir := resolve_networks_dir(env)
	cdir := resolve_containers_dir(env)
	defer delete(ndir)
	defer delete(cdir)

	nrec, nerr, nok := create_network_in_dir(ndir, "mesh", "bridge", "172.28.0.0/24", "172.28.0.1")
	defer destroy_network_record(&nrec)
	defer delete(nerr)
	testing.expectf(t, nok, "create mesh failed: %s", nerr)

	// Prepare endpoint for container A, register state, then verify container B avoids A's IP
	// even before A writes a .peer file.
	my_pid := i32(posix.getpid())
	ep_a, err_a, ok_a := prepare_container_network_endpoint(ndir, "mesh", "aaaa11112222", "", nil, is_pid_alive, context.allocator, cdir)
	defer destroy_network_endpoint(&ep_a)
	defer delete(err_a)
	testing.expectf(t, ok_a && ep_a.is_named, "prepare endpoint A failed: %s", err_a)

	ip_a := format_ipv4(ep_a.guest_ip)
	gw_a := format_ipv4(ep_a.gateway_ip)
	mac_a := format_mac(ep_a.guest_mac)
	defer delete(ip_a)
	defer delete(gw_a)
	defer delete(mac_a)

	aliases_a := [?]string{"api", "svc"}
	rec_a := Container_Record{
		id              = "aaaa11112222",
		name            = "web",
		pid             = my_pid,
		image           = "alpine",
		command         = "sleep 60",
		created_unix    = time.to_unix_seconds(time.now()),
		mem_mib         = 128,
		vcpus           = 1,
		network_mode    = "mesh",
		status          = "running",
		network_id      = ep_a.network_id,
		network_ip      = ip_a,
		network_gateway = gw_a,
		network_mac     = mac_a,
		network_aliases = aliases_a[:],
	}
	path_a, sok_a := save_container_record(cdir, rec_a)
	defer delete(path_a)
	testing.expect(t, sok_a, "save container A record")

	// Reload container A and verify full network state roundtrip.
	loaded_a, lok_a := load_container_record(path_a)
	defer destroy_container_record(&loaded_a)
	testing.expect(t, lok_a, "reload container A")
	testing.expect_value(t, loaded_a.network_mode, "mesh")
	testing.expect_value(t, loaded_a.network_id, ep_a.network_id)
	testing.expect_value(t, loaded_a.network_ip, ip_a)
	testing.expect_value(t, loaded_a.network_gateway, gw_a)
	testing.expect_value(t, loaded_a.network_mac, mac_a)
	testing.expect_value(t, len(loaded_a.network_aliases), 2)

	// Container B requesting A's IP as preferred must be shifted to a distinct IP because A is live in cdir.
	ep_b, err_b, ok_b := prepare_container_network_endpoint(ndir, "mesh", "bbbb33334444", ip_a, nil, is_pid_alive, context.allocator, cdir)
	defer destroy_network_endpoint(&ep_b)
	defer delete(err_b)
	testing.expect(t, ok_b && ep_b.guest_ip != ep_a.guest_ip && ep_b.guest_mac != ep_a.guest_mac, "container B avoids live container A IP/MAC")

	// build_vmm_net_config sets up switch_cfg for named networks and disables switch for default bridge / none.
	vcfg_a := build_vmm_net_config(ep_a, rec_a.id, rec_a.name, aliases_a[:], my_pid)
	testing.expect(t, vcfg_a.switch_cfg.enabled && vcfg_a.guest_ip == ep_a.guest_ip && vcfg_a.gateway_ip == ep_a.gateway_ip, "VMM net_config enables switch for named network")

	// dokar inspect --type network mesh returns valid JSON with container A's IP/MAC from state.
	net_json, net_errs, net_code := build_inspect_json(env, []string{"mesh"}, .Network_Only)
	defer delete(net_json)
	defer {
		for e in net_errs do delete(e)
		delete(net_errs)
	}
	testing.expect_value(t, net_code, 0)
	testing.expect(t, strings.contains(net_json, `"Name": "mesh"`), "inspect --type network includes network name")
	testing.expect(t, strings.contains(net_json, ip_a), "inspect --type network includes attached container IP")
	testing.expect(t, strings.contains(net_json, mac_a), "inspect --type network includes attached container MAC")

	// dokar inspect --type network -f '{{.Name}}:{{.Driver}}' works with Go-style templates.
	fmt_out, fmt_errs, fmt_code := build_inspect_output(env, []string{"mesh"}, .Network_Only, "{{.Name}}:{{.Driver}}")
	defer delete(fmt_out)
	defer {
		for e in fmt_errs do delete(e)
		delete(fmt_errs)
	}
	testing.expect_value(t, fmt_code, 0)
	testing.expect_value(t, strings.trim_space(fmt_out), "mesh:bridge")

	// dokar inspect web shows NetworkSettings with custom IP, Gateway, MacAddress, NetworkID, and Aliases.
	c_json, c_errs, c_code := build_inspect_json(env, []string{"web"}, .Container_Only)
	defer delete(c_json)
	defer {
		for e in c_errs do delete(e)
		delete(c_errs)
	}
	testing.expect_value(t, c_code, 0)
	testing.expect(t, strings.contains(c_json, ip_a), "container inspect reports assigned IP")
	testing.expect(t, strings.contains(c_json, gw_a), "container inspect reports assigned gateway")
	testing.expect(t, strings.contains(c_json, mac_a), "container inspect reports assigned MAC")
	testing.expect(t, strings.contains(c_json, `"api"`), "container inspect reports network aliases")

	// update_container_running_state updates live IP/MAC cleanly on restart.
	upd_ok := update_container_running_state(cdir, "aaaa11112222", my_pid, nil, "", "", false, context.allocator, ep_a.network_id, "172.28.0.77", "172.28.0.1", "02:42:ac:1c:00:4d")
	testing.expect(t, upd_ok, "update_container_running_state updates network fields")
	loaded_a2, lok_a2 := load_container_record(path_a)
	defer destroy_container_record(&loaded_a2)
	testing.expect(t, lok_a2 && loaded_a2.network_ip == "172.28.0.77" && loaded_a2.network_mac == "02:42:ac:1c:00:4d", "updated IP/MAC persisted")
}

@(test)
test_security_collect_live_peer_ips_rejects_arbitrary_sock_unlink_and_symlinks :: proc(t: ^testing.T) {
	base := fmt.aprintf("/tmp/dokar-netcli-sec-%d-%d", posix.getpid(), time.tick_now()._nsec)
	defer {
		_ = os.remove_all(base)
		delete(base)
	}
	ndir := join_dir_file(base, "networks")
	defer delete(ndir)
	rec, cerr, cok := create_network_in_dir(ndir, "secnet", "", "", "")
	defer destroy_network_record(&rec)
	defer delete(cerr)
	testing.expect(t, cok, "create network secnet")

	pdir := network_peers_dir(ndir, "secnet")
	defer delete(pdir)

	// Victim file outside peers_dir must NOT be deleted when pruning a forged dead-PID .peer file.
	victim := join_dir_file(base, "victim.sock")
	defer delete(victim)
	_ = os.write_entire_file(victim, transmute([]u8)string("precious"))

	evil_peer := join_dir_file(pdir, "dead99990001.peer")
	defer delete(evil_peer)
	evil_body := fmt.aprintf("id=dead99990001\npid=999999\nip=172.25.0.50\nmac=02:42:ac:19:00:32\nsock=%s\n", victim)
	defer delete(evil_body)
	_ = os.write_entire_file(evil_peer, transmute([]u8)evil_body)

	// Symlink .peer file must be ignored via O_NOFOLLOW.
	real_peer := join_dir_file(base, "external.peer")
	sym_peer := join_dir_file(pdir, "sym00000001.peer")
	defer delete(real_peer)
	defer delete(sym_peer)
	_ = os.write_entire_file(real_peer, transmute([]u8)fmt.tprintf("id=sym00000001\npid=%d\nip=172.25.0.60\nmac=02:42:ac:19:00:3c\n", posix.getpid()))
	rc, _ := strings.clone_to_cstring(real_peer)
	sc, _ := strings.clone_to_cstring(sym_peer)
	defer delete(rc)
	defer delete(sc)
	_ = posix.symlink(rc, sc)

	dead_fn :: proc(pid: i32) -> bool {
		return pid == i32(posix.getpid())
	}
	ips := collect_live_peer_ips(pdir, "", dead_fn)
	defer delete(ips)

	testing.expect(t, os.is_file(victim), "collect_live_peer_ips must not delete arbitrary sock= outside peers_dir")
	testing.expect_value(t, len(ips), 0)
}
