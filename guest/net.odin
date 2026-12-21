package guest

@(private)
copy_ifname :: proc "contextless" (dst: ^[IFNAMSIZ]u8, src: string) {
	n := len(src)
	if n >= IFNAMSIZ {
		n = IFNAMSIZ - 1
	}
	for i := 0; i < n; i += 1 {
		dst[i] = src[i]
	}
	dst[n] = 0
}

@(private)
make_ipv4_sockaddr :: proc "contextless" (a, b, c, d: u8) -> Sockaddr_In {
	return Sockaddr_In{
		sin_family = AF_INET,
		sin_addr   = {a, b, c, d},
	}
}

@(private)
setup_iface_ipv4 :: proc "contextless" (
	sock: i32,
	ifname: string,
	ip0, ip1, ip2, ip3: u8,
	nm0, nm1, nm2, nm3: u8,
	mtu: i32,
) {
	ifr: Ifreq

	ifr = {}
	copy_ifname(&ifr.ifr_name, ifname)
	ifr.ifr_addr = make_ipv4_sockaddr(ip0, ip1, ip2, ip3)
	_ = sys_ioctl(sock, SIOCSIFADDR, uintptr(&ifr))

	ifr = {}
	copy_ifname(&ifr.ifr_name, ifname)
	ifr.ifr_addr = make_ipv4_sockaddr(nm0, nm1, nm2, nm3)
	_ = sys_ioctl(sock, SIOCSIFNETMASK, uintptr(&ifr))

	if mtu > 0 {
		ifr = {}
		copy_ifname(&ifr.ifr_name, ifname)
		ifr.ifr_mtu = mtu
		_ = sys_ioctl(sock, SIOCSIFMTU, uintptr(&ifr))
	}

	ifr = {}
	copy_ifname(&ifr.ifr_name, ifname)
	if sys_ioctl(sock, SIOCGIFFLAGS, uintptr(&ifr)) == 0 {
		ifr.ifr_flags |= (IFF_UP | IFF_RUNNING)
		_ = sys_ioctl(sock, SIOCSIFFLAGS, uintptr(&ifr))
	}
}

@(private)
setup_default_route :: proc "contextless" (sock: i32, ifname: cstring, gw0, gw1, gw2, gw3: u8) {
	rt: Rtentry
	rt.rt_dst = make_ipv4_sockaddr(0, 0, 0, 0)
	rt.rt_genmask = make_ipv4_sockaddr(0, 0, 0, 0)
	rt.rt_gateway = make_ipv4_sockaddr(gw0, gw1, gw2, gw3)
	rt.rt_flags = RTF_UP | RTF_GATEWAY
	rt.rt_dev = ([^]u8)(ifname)
	_ = sys_ioctl(sock, SIOCADDRT, uintptr(&rt))
}

setup_guest_network :: proc "contextless" (enable_net: bool, ip, mask, gw: [4]u8) {
	sock := sys_socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0)
	if sock < 0 {
		return
	}

	// Always bring up loopback lo (127.0.0.1/8).
	setup_iface_ipv4(sock, "lo", 127, 0, 0, 1, 255, 0, 0, 0, 0)

	if enable_net {
		ifr: Ifreq
		eth0_ready := false
		for attempt := 0; attempt < 300; attempt += 1 {
			ifr = {}
			copy_ifname(&ifr.ifr_name, "eth0")
			if sys_ioctl(sock, SIOCGIFFLAGS, uintptr(&ifr)) == 0 {
				eth0_ready = true
				break
			}
			ts := Timespec{tv_sec = 0, tv_nsec = 1_000_000}
			_ = sys_nanosleep(&ts)
		}
		if eth0_ready {
			setup_iface_ipv4(sock, "eth0", ip[0], ip[1], ip[2], ip[3], mask[0], mask[1], mask[2], mask[3], 1500)
			setup_default_route(sock, "eth0", gw[0], gw[1], gw[2], gw[3])
		}
	}

	_ = sys_close(sock)
}
