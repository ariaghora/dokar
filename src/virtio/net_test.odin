package virtio

import "core:c"
import "core:encoding/endian"
import "core:sys/posix"
import "core:testing"
import "../net"

@(private)
setup_net_transport :: proc(
	t: ^testing.T,
	d: ^Net_Device,
	gpa_base: u64,
	rx_desc, rx_avail, rx_used: u64,
	tx_desc, tx_avail, tx_used: u64,
	qsize: u16,
	features: u64,
) {
	tr := &d.transport
	testing.expect_value(t, mmio_read(tr, MMIO_MAGIC_VALUE, 4), u64(VIRTIO_MMIO_MAGIC))
	testing.expect_value(t, mmio_read(tr, MMIO_VERSION, 4), u64(2))
	testing.expect_value(t, mmio_read(tr, MMIO_DEVICE_ID, 4), u64(VIRTIO_ID_NET))

	_, _ = mmio_write(tr, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER), 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES_SEL, 0, 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES, features & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES_SEL, 1, 4)
	_, _ = mmio_write(tr, MMIO_DRIVER_FEATURES, (features >> 32) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK), 4)
	testing.expect(t, (mmio_read(tr, MMIO_STATUS, 4) & u64(STATUS_FEATURES_OK)) != 0, "FEATURES_OK must stick")

	_, _ = mmio_write(tr, MMIO_QUEUE_SEL, NET_QUEUE_RX, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_NUM, u64(qsize), 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DESC_LOW, (gpa_base + rx_desc) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DESC_HIGH, (gpa_base + rx_desc) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DRIVER_LOW, (gpa_base + rx_avail) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DRIVER_HIGH, (gpa_base + rx_avail) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DEVICE_LOW, (gpa_base + rx_used) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DEVICE_HIGH, (gpa_base + rx_used) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_READY, 1, 4)

	_, _ = mmio_write(tr, MMIO_QUEUE_SEL, NET_QUEUE_TX, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_NUM, u64(qsize), 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DESC_LOW, (gpa_base + tx_desc) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DESC_HIGH, (gpa_base + tx_desc) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DRIVER_LOW, (gpa_base + tx_avail) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DRIVER_HIGH, (gpa_base + tx_avail) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DEVICE_LOW, (gpa_base + tx_used) & 0xFFFF_FFFF, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_DEVICE_HIGH, (gpa_base + tx_used) >> 32, 4)
	_, _ = mmio_write(tr, MMIO_QUEUE_READY, 1, 4)

	_, _ = mmio_write(tr, MMIO_STATUS, u64(STATUS_ACKNOWLEDGE | STATUS_DRIVER | STATUS_FEATURES_OK | STATUS_DRIVER_OK), 4)
}

@(test)
test_virtio_net_features_and_config_space :: proc(t: ^testing.T) {
	s := new(net.Stack)
	defer free(s)
	net.stack_init(s)
	defer net.stack_destroy(s)

	mac := [6]u8{0x52, 0x54, 0x00, 0x11, 0x22, 0x33}
	d: Net_Device
	net_init(&d, s, mac, 1500)

	testing.expect_value(t, mmio_read(&d.transport, MMIO_DEVICE_ID, 4), u64(VIRTIO_ID_NET))

	_, _ = mmio_write(&d.transport, MMIO_DEVICE_FEATURES_SEL, 0, 4)
	feat_lo := mmio_read(&d.transport, MMIO_DEVICE_FEATURES, 4)
	_, _ = mmio_write(&d.transport, MMIO_DEVICE_FEATURES_SEL, 1, 4)
	feat_hi := mmio_read(&d.transport, MMIO_DEVICE_FEATURES, 4)
	feats := (feat_hi << 32) | feat_lo

	testing.expect(t, (feats & VIRTIO_F_VERSION_1) != 0, "VERSION_1 advertised")
	testing.expect(t, (feats & VIRTIO_RING_F_EVENT_IDX) != 0, "EVENT_IDX advertised")
	testing.expect(t, (feats & VIRTIO_NET_F_MAC) != 0, "NET_F_MAC advertised")
	testing.expect(t, (feats & VIRTIO_NET_F_STATUS) != 0, "NET_F_STATUS advertised")
	testing.expect(t, (feats & VIRTIO_NET_F_MTU) != 0, "NET_F_MTU advertised")

	for i in u64(0) ..< 6 {
		testing.expect_value(t, u8(mmio_read(&d.transport, MMIO_CONFIG_SPACE + i, 1)), mac[i])
	}
	testing.expect_value(t, mmio_read(&d.transport, MMIO_CONFIG_SPACE + 6, 2), u64(VIRTIO_NET_S_LINK_UP))
	testing.expect_value(t, mmio_read(&d.transport, MMIO_CONFIG_SPACE + 8, 2), u64(1))
	testing.expect_value(t, mmio_read(&d.transport, MMIO_CONFIG_SPACE + 10, 2), u64(1500))
}

@(test)
test_virtio_net_tx_strip_hdr_and_rx_prepend_hdr :: proc(t: ^testing.T) {
	ram := make([]u8, 128 * 1024)
	defer delete(ram)
	GPA_BASE :: u64(0x4000_0000)
	gmem := Guest_Mem{ptr = raw_data(ram), gpa_base = GPA_BASE, size = u64(len(ram))}

	irq_log: Test_IRQ_Log
	defer delete(irq_log.levels)

	s := new(net.Stack)
	defer free(s)
	net.stack_init(s)
	defer net.stack_destroy(s)

	guest_mac := [6]u8{0x52, 0x54, 0x00, 0x77, 0x88, 0x99}
	d: Net_Device
	net_init(&d, s, guest_mac, 1500, test_on_irq, &irq_log)

	RX_DESC  :: 0x1000
	RX_AVAIL :: 0x2000
	RX_USED  :: 0x3000
	TX_DESC  :: 0x4000
	TX_AVAIL :: 0x5000
	TX_USED  :: 0x6000
	QSIZE    :: u16(16)

	setup_net_transport(
		t, &d, GPA_BASE,
		RX_DESC, RX_AVAIL, RX_USED,
		TX_DESC, TX_AVAIL, TX_USED,
		QSIZE,
		VIRTIO_F_VERSION_1 | VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS | VIRTIO_NET_F_MTU,
	)

	RX_BUF_OFF :: 0x8000
	put_desc(ram, RX_DESC, 0, GPA_BASE + RX_BUF_OFF, 2048, VRING_DESC_F_WRITE, 0)
	put_avail(ram, RX_AVAIL, QSIZE, 0, 0, 1)

	TX_HDR_OFF :: 0x9000
	TX_FRM_OFF :: 0x9100
	for i in 0 ..< VIRTIO_NET_HDR_SIZE {
		ram[TX_HDR_OFF + i] = 0
	}
	arp_len := net.build_arp_frame(
		ram[TX_FRM_OFF : TX_FRM_OFF + 128],
		net.BROADCAST_MAC,
		guest_mac,
		net.ARP_OP_REQUEST,
		guest_mac,
		net.DEFAULT_GUEST_IP,
		{},
		net.DEFAULT_GATEWAY_IP,
	)
	put_desc(ram, TX_DESC, 0, GPA_BASE + TX_HDR_OFF, VIRTIO_NET_HDR_SIZE, VRING_DESC_F_NEXT, 1)
	put_desc(ram, TX_DESC, 1, GPA_BASE + TX_FRM_OFF, u32(arp_len), 0, 0)
	put_avail(ram, TX_AVAIL, QSIZE, 0, 0, 1)

	q_idx, kicked := mmio_write(&d.transport, MMIO_QUEUE_NOTIFY, NET_QUEUE_TX, 4)
	testing.expect(t, kicked && q_idx == NET_QUEUE_TX, "TX notify must kick queue 1")
	net_handle_kick(&d, q_idx, gmem)

	tx_used_idx, tx_id, tx_len := get_used(ram, TX_USED, QSIZE, 0)
	testing.expect_value(t, tx_used_idx, u16(1))
	testing.expect_value(t, tx_id, u32(0))
	testing.expect_value(t, tx_len, u32(0))

	rx_used_idx, rx_id, rx_len := get_used(ram, RX_USED, QSIZE, 0)
	testing.expect_value(t, rx_used_idx, u16(1))
	testing.expect_value(t, rx_id, u32(0))
	testing.expect_value(t, rx_len, u32(VIRTIO_NET_HDR_SIZE + net.ETH_HDR_LEN + net.ARP_HDR_LEN))

	for i in 0 ..< 10 {
		testing.expect_value(t, ram[RX_BUF_OFF + i], u8(0))
	}
	num_bufs, _ := endian.get_u16(ram[RX_BUF_OFF + 10 : RX_BUF_OFF + 12], .Little)
	testing.expect_value(t, num_bufs, u16(1))

	if int(rx_len) < VIRTIO_NET_HDR_SIZE {
		return
	}
	eth, epay, eok := net.parse_eth(ram[RX_BUF_OFF + VIRTIO_NET_HDR_SIZE : RX_BUF_OFF + int(rx_len)])
	testing.expect(t, eok && eth.ethertype == net.ETH_TYPE_ARP, "RX frame must be ARP Reply")
	arp, aok := net.parse_arp(epay)
	testing.expect(t, aok && arp.oper == net.ARP_OP_REPLY, "ARP Reply op=2")
	testing.expect_value(t, arp.sha, net.DEFAULT_GATEWAY_MAC)
	testing.expect_value(t, arp.spa, net.DEFAULT_GATEWAY_IP)
	testing.expect(t, len(irq_log.levels) >= 1 && irq_log.levels[0], "coalesced SPI IRQ raised")
}

@(test)
test_virtio_net_rejects_oob_gpa_safely :: proc(t: ^testing.T) {
	ram := make([]u8, 64 * 1024)
	defer delete(ram)
	GPA_BASE :: u64(0x4000_0000)
	gmem := Guest_Mem{ptr = raw_data(ram), gpa_base = GPA_BASE, size = u64(len(ram))}

	s := new(net.Stack)
	defer free(s)
	net.stack_init(s)
	defer net.stack_destroy(s)

	d: Net_Device
	net_init(&d, s)

	RX_DESC  :: 0x1000
	RX_AVAIL :: 0x2000
	RX_USED  :: 0x3000
	TX_DESC  :: 0x4000
	TX_AVAIL :: 0x5000
	TX_USED  :: 0x6000
	QSIZE    :: u16(16)

	setup_net_transport(
		t, &d, GPA_BASE,
		RX_DESC, RX_AVAIL, RX_USED,
		TX_DESC, TX_AVAIL, TX_USED,
		QSIZE,
		VIRTIO_F_VERSION_1,
	)

	put_desc(ram, TX_DESC, 0, GPA_BASE + 0x20000, 64, 0, 0)
	put_avail(ram, TX_AVAIL, QSIZE, 0, 0, 1)
	net_handle_kick(&d, NET_QUEUE_TX, gmem)
	testing.expect_value(t, d.stats.tx_errors, u64(1))
	testing.expect_value(t, d.stats.tx_packets, u64(0))

	put_desc(ram, RX_DESC, 0, GPA_BASE + 0x20000, 2048, VRING_DESC_F_WRITE, 0)
	put_avail(ram, RX_AVAIL, QSIZE, 0, 0, 1)
	frame: [64]u8
	ok := net_inject_rx_frame(&d, gmem, frame[:])
	testing.expect(t, !ok, "OOB RX GPA must be rejected")
	testing.expect_value(t, d.stats.rx_errors, u64(1))
}

@(test)
test_virtio_net_end_to_end_loopback_udp_echo :: proc(t: ^testing.T) {
	// Real loopback UDP echo server on 127.0.0.1:0
	srv_fd := posix.socket(.INET, .DGRAM, .UDP)
	testing.expect(t, srv_fd >= 0, "create loopback UDP server")
	if srv_fd < 0 {
		return
	}
	defer posix.close(srv_fd)
	fl := posix.fcntl(srv_fd, .GETFL)
	_ = posix.fcntl(srv_fd, .SETFL, fl | posix.O_NONBLOCK)

	sa: posix.sockaddr_in
	when ODIN_OS == .Darwin {
		sa.sin_len = size_of(posix.sockaddr_in)
	}
	sa.sin_family = .INET
	sa.sin_port = posix.in_port_t(0)
	sa.sin_addr.s_addr = posix.in_addr_t(0x7F00_0001)
	testing.expect(t, posix.bind(srv_fd, (^posix.sockaddr)(&sa), size_of(sa)) == .OK, "bind UDP server")
	bound: posix.sockaddr_in
	blen := posix.socklen_t(size_of(bound))
	testing.expect(t, posix.getsockname(srv_fd, (^posix.sockaddr)(&bound), &blen) == .OK, "getsockname")
	srv_port := u16(bound.sin_port)

	ram := make([]u8, 128 * 1024)
	defer delete(ram)
	GPA_BASE :: u64(0x4000_0000)
	gmem := Guest_Mem{ptr = raw_data(ram), gpa_base = GPA_BASE, size = u64(len(ram))}

	s := new(net.Stack)
	defer free(s)
	net.stack_init(s)
	defer net.stack_destroy(s)

	d: Net_Device
	net_init(&d, s)

	RX_DESC  :: 0x1000
	RX_AVAIL :: 0x2000
	RX_USED  :: 0x3000
	TX_DESC  :: 0x4000
	TX_AVAIL :: 0x5000
	TX_USED  :: 0x6000
	QSIZE    :: u16(16)

	setup_net_transport(
		t, &d, GPA_BASE,
		RX_DESC, RX_AVAIL, RX_USED,
		TX_DESC, TX_AVAIL, TX_USED,
		QSIZE,
		VIRTIO_F_VERSION_1 | VIRTIO_RING_F_EVENT_IDX | VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS | VIRTIO_NET_F_MTU,
	)

	// Post RX buffer in Queue 0
	RX_BUF_OFF :: 0x8000
	put_desc(ram, RX_DESC, 0, GPA_BASE + RX_BUF_OFF, 2048, VRING_DESC_F_WRITE, 0)
	put_avail(ram, RX_AVAIL, QSIZE, 0, 0, 1)

	// Put single-descriptor TX buffer: 12-byte virtio_net_hdr_v1 + UDP frame to 10.0.2.2:<srv_port>
	// (host gateway NATs 10.0.2.2 -> host 127.0.0.1 under default block_host_loopback == false;
	// direct 127.0.0.0/8 egress from the guest is intentionally blocked).
	TX_BUF_OFF :: 0x9000
	for i in 0 ..< VIRTIO_NET_HDR_SIZE {
		ram[TX_BUF_OFF + i] = 0
	}
	msg := "virtio-net-udp-e2e"
	flen := net.build_udp_frame(
		ram[TX_BUF_OFF + VIRTIO_NET_HDR_SIZE : TX_BUF_OFF + 1024],
		net.DEFAULT_GATEWAY_MAC,
		net.DEFAULT_GUEST_MAC,
		net.DEFAULT_GUEST_IP,
		net.DEFAULT_GATEWAY_IP,
		42000,
		srv_port,
		transmute([]u8)msg,
		100,
	)
	put_desc(ram, TX_DESC, 0, GPA_BASE + TX_BUF_OFF, u32(VIRTIO_NET_HDR_SIZE + flen), 0, 0)
	put_avail(ram, TX_AVAIL, QSIZE, 0, 0, 1)

	// Kick TX -> forwards UDP packet to host loopback server
	net_handle_kick(&d, NET_QUEUE_TX, gmem)
	testing.expect_value(t, d.stats.tx_packets, u64(1))

	// Host UDP server echoes back
	srv_buf: [256]u8
	peer: posix.sockaddr_in
	plen := posix.socklen_t(size_of(peer))
	pfd := posix.pollfd{fd = srv_fd, events = {.IN}}
	_ = posix.poll(&pfd, 1, 200)
	rn := posix.recvfrom(srv_fd, &srv_buf[0], len(srv_buf), {}, (^posix.sockaddr)(&peer), &plen)
	testing.expect_value(t, int(rn), len(msg))
	if rn > 0 {
		_ = posix.sendto(srv_fd, &srv_buf[0], c.size_t(rn), {}, (^posix.sockaddr)(&peer), plen)
	}

	// Poll virtio-net -> injects echoed UDP packet into guest RAM with 12-byte header
	delivered := net_poll(&d, gmem, 200)
	testing.expect_value(t, delivered, 1)

	rx_used_idx, rx_id, rx_len := get_used(ram, RX_USED, QSIZE, 0)
	testing.expect_value(t, rx_used_idx, u16(1))
	testing.expect_value(t, rx_id, u32(0))
	if int(rx_len) < VIRTIO_NET_HDR_SIZE {
		return
	}
	num_bufs, _ := endian.get_u16(ram[RX_BUF_OFF + 10 : RX_BUF_OFF + 12], .Little)
	testing.expect_value(t, num_bufs, u16(1))

	_, epay, eok := net.parse_eth(ram[RX_BUF_OFF + VIRTIO_NET_HDR_SIZE : RX_BUF_OFF + int(rx_len)])
	ip, ipay, iok := net.parse_ipv4(epay)
	udp, upay, uok := net.parse_udp(ip.src_ip, ip.dst_ip, ipay)
	testing.expect(t, eok && iok && uok, "valid echoed UDP frame in guest RAM")
	testing.expect_value(t, ip.src_ip, net.DEFAULT_GATEWAY_IP)
	testing.expect_value(t, string(upay), msg)
	testing.expect_value(t, udp.dst_port, u16(42000))
}

@(test)
test_virtio_net_batched_tx_coalesces_single_irq :: proc(t: ^testing.T) {
	ram := make([]u8, 128 * 1024)
	defer delete(ram)
	GPA_BASE :: u64(0x4000_0000)
	gmem := Guest_Mem{ptr = raw_data(ram), gpa_base = GPA_BASE, size = u64(len(ram))}

	irq_log: Test_IRQ_Log
	defer delete(irq_log.levels)

	s := new(net.Stack)
	defer free(s)
	net.stack_init(s)
	defer net.stack_destroy(s)

	d: Net_Device
	net_init(&d, s, net.DEFAULT_GUEST_MAC, 1500, test_on_irq, &irq_log)

	RX_DESC  :: 0x1000
	RX_AVAIL :: 0x2000
	RX_USED  :: 0x3000
	TX_DESC  :: 0x4000
	TX_AVAIL :: 0x5000
	TX_USED  :: 0x6000
	QSIZE    :: u16(16)

	setup_net_transport(
		t, &d, GPA_BASE,
		RX_DESC, RX_AVAIL, RX_USED,
		TX_DESC, TX_AVAIL, TX_USED,
		QSIZE,
		VIRTIO_F_VERSION_1 | VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS | VIRTIO_NET_F_MTU,
	)

	// Post 2 RX buffers in queue 0
	put_desc(ram, RX_DESC, 0, GPA_BASE + 0x8000, 2048, VRING_DESC_F_WRITE, 0)
	put_desc(ram, RX_DESC, 1, GPA_BASE + 0x8800, 2048, VRING_DESC_F_WRITE, 0)
	put_avail(ram, RX_AVAIL, QSIZE, 0, 0, 1)
	put_avail(ram, RX_AVAIL, QSIZE, 1, 1, 2)

	// Batch 2 TX frames (ARP gateway + ARP DNS) in one kick
	for i in 0 ..< VIRTIO_NET_HDR_SIZE {
		ram[0x9000 + i] = 0
		ram[0x9200 + i] = 0
	}
	l0 := net.build_arp_frame(ram[0x9000 + VIRTIO_NET_HDR_SIZE : 0x9100], net.BROADCAST_MAC, net.DEFAULT_GUEST_MAC, net.ARP_OP_REQUEST, net.DEFAULT_GUEST_MAC, net.DEFAULT_GUEST_IP, {}, net.DEFAULT_GATEWAY_IP)
	l1 := net.build_arp_frame(ram[0x9200 + VIRTIO_NET_HDR_SIZE : 0x9300], net.BROADCAST_MAC, net.DEFAULT_GUEST_MAC, net.ARP_OP_REQUEST, net.DEFAULT_GUEST_MAC, net.DEFAULT_GUEST_IP, {}, net.DEFAULT_DNS_IP)

	put_desc(ram, TX_DESC, 0, GPA_BASE + 0x9000, u32(VIRTIO_NET_HDR_SIZE + l0), 0, 0)
	put_desc(ram, TX_DESC, 1, GPA_BASE + 0x9200, u32(VIRTIO_NET_HDR_SIZE + l1), 0, 0)
	put_avail(ram, TX_AVAIL, QSIZE, 0, 0, 1)
	put_avail(ram, TX_AVAIL, QSIZE, 1, 1, 2)

	net_handle_kick(&d, NET_QUEUE_TX, gmem)

	testing.expect_value(t, d.stats.tx_packets, u64(2))
	testing.expect_value(t, d.stats.rx_packets, u64(2))
	// Single coalesced SPI IRQ assertion for the entire batch!
	testing.expect_value(t, len(irq_log.levels), 1)
	testing.expect_value(t, irq_log.levels[0], true)
}

@(test)
test_virtio_net_offload_features_and_gso_rx_header :: proc(t: ^testing.T) {
	ram := make([]u8, 128 * 1024)
	defer delete(ram)
	GPA_BASE :: u64(0x4000_0000)
	gmem := Guest_Mem{ptr = raw_data(ram), gpa_base = GPA_BASE, size = u64(len(ram))}

	s := new(net.Stack)
	defer free(s)
	net.stack_init(s)
	defer net.stack_destroy(s)

	d: Net_Device
	net_init(&d, s)

	feats := d.transport.device_features
	testing.expect(t, (feats & VIRTIO_NET_F_CSUM) != 0, "CSUM advertised")
	testing.expect(t, (feats & VIRTIO_NET_F_GUEST_CSUM) != 0, "GUEST_CSUM advertised")
	testing.expect(t, (feats & VIRTIO_NET_F_GUEST_TSO4) != 0, "GUEST_TSO4 advertised")
	testing.expect(t, (feats & VIRTIO_NET_F_HOST_TSO4) != 0, "HOST_TSO4 advertised")

	RX_DESC  :: 0x1000
	RX_AVAIL :: 0x2000
	RX_USED  :: 0x3000
	TX_DESC  :: 0x4000
	TX_AVAIL :: 0x5000
	TX_USED  :: 0x6000
	QSIZE    :: u16(16)

	setup_net_transport(
		t, &d, GPA_BASE,
		RX_DESC, RX_AVAIL, RX_USED,
		TX_DESC, TX_AVAIL, TX_USED,
		QSIZE,
		VIRTIO_F_VERSION_1 | VIRTIO_NET_F_CSUM | VIRTIO_NET_F_GUEST_CSUM | VIRTIO_NET_F_GUEST_TSO4 | VIRTIO_NET_F_HOST_TSO4 | VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS | VIRTIO_NET_F_MTU,
	)
	net_sync_offload_features(&d)
	testing.expect(t, s.rx_csum_offload && s.rx_gso_enabled, "negotiated GUEST_CSUM+GUEST_TSO4 enables stack RX offloads")

	// Verify net_write_rx_chain populates virtio_net_hdr_v1 GSO_TCPV4 fields across multi-descriptor chain.
	put_desc(ram, RX_DESC, 0, GPA_BASE + 0x8000, 128, VRING_DESC_F_WRITE | VRING_DESC_F_NEXT, 1)
	put_desc(ram, RX_DESC, 1, GPA_BASE + 0x9000, 4096, VRING_DESC_F_WRITE, 0)
	put_avail(ram, RX_AVAIL, QSIZE, 0, 0, 1)

	fake_gso: [3000]u8
	for i in 0 ..< len(fake_gso) {
		fake_gso[i] = u8(i & 0xFF)
	}
	q := &d.transport.queues[NET_QUEUE_RX]
	has_item, valid := queue_pop(q, gmem, false)
	testing.expect(t, has_item && valid, "pop multi-desc RX chain")
	written, wok := net_write_rx_chain(q, gmem, fake_gso[:], net.RX_FRAME_FLAG_GSO_TCPV4, net.TCP_MSS)
	testing.expect(t, wok && written == u32(VIRTIO_NET_HDR_SIZE + len(fake_gso)), "GSO scatter write succeeds")
	testing.expect_value(t, ram[0x8000 + 0], VIRTIO_NET_HDR_F_NEEDS_CSUM)
	testing.expect_value(t, ram[0x8000 + 1], VIRTIO_NET_HDR_GSO_TCPV4)
	got_hdr_len, _ := endian.get_u16(ram[0x8000 + 2 : 0x8000 + 4], .Little)
	got_gso_size, _ := endian.get_u16(ram[0x8000 + 4 : 0x8000 + 6], .Little)
	got_csum_start, _ := endian.get_u16(ram[0x8000 + 6 : 0x8000 + 8], .Little)
	got_csum_off, _ := endian.get_u16(ram[0x8000 + 8 : 0x8000 + 10], .Little)
	got_num_bufs, _ := endian.get_u16(ram[0x8000 + 10 : 0x8000 + 12], .Little)
	testing.expect_value(t, got_hdr_len, u16(net.TCP_GSO_HDR_LEN))
	testing.expect_value(t, got_gso_size, net.TCP_MSS)
	testing.expect_value(t, got_csum_start, u16(34))
	testing.expect_value(t, got_csum_off, u16(16))
	testing.expect_value(t, got_num_bufs, u16(1))
}
