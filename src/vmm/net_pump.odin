package vmm

import "core:c"
import "core:sync"
import "core:sys/posix"
import "core:thread"

import "../hv"
import "../net"
import "../virtio"

Net_Pump :: struct {
	net_dev:        ^virtio.Net_Device,
	guest_mem:      virtio.Guest_Mem,
	net_mu:         ^sync.Mutex,
	vcpu:           hv.VCPU,
	wake_requested: ^bool,
	wake_pipe:      [2]posix.FD,
	stop:           bool,
	sleeping:       bool,
	wake_pending:   bool,
	th:             ^thread.Thread,
	started:        bool,
}

@(private)
set_fd_nonblock :: proc(fd: posix.FD) {
	flags := posix.fcntl(fd, .GETFL)
	if flags >= 0 {
		_ = posix.fcntl(fd, .SETFL, flags | posix.O_NONBLOCK)
	}
}

@(private)
net_pump_proc :: proc(t: ^thread.Thread) {
	p := (^Net_Pump)(t.data)
	pfds: [net.MAX_POLL_FDS + 1]posix.pollfd
	drain: [64]u8

	for !sync.atomic_load(&p.stop) {
		sync.mutex_lock(p.net_mu)
		delivered := virtio.net_poll(p.net_dev, p.guest_mem, 0)
		n := 0
		timeout_ms: c.int = -1
		if p.net_dev.stack != nil {
			n = net.stack_collect_poll_fds(p.net_dev.stack, pfds[1:])
			timeout_ms = c.int(net.stack_next_poll_timeout_ms(p.net_dev.stack))
		}
		sync.mutex_unlock(p.net_mu)

		if delivered > 0 {
			sync.atomic_store(p.wake_requested, true)
			v := p.vcpu
			_ = hv.hv_vcpus_exit(&v, 1)
		}

		if sync.atomic_load(&p.stop) {
			break
		}

		// Publish sleeping=true and re-check wake_pending (Dekker protocol) so
		// net_pump_wake() can elide wake_pipe write() syscalls while active without losing wakeups.
		sync.atomic_store(&p.sleeping, true)
		if sync.atomic_exchange(&p.wake_pending, false) || sync.atomic_load(&p.stop) {
			sync.atomic_store(&p.sleeping, false)
			continue
		}

		pfds[0] = posix.pollfd{fd = p.wake_pipe[0], events = {.IN}}
		_ = posix.poll(&pfds[0], posix.nfds_t(1 + n), timeout_ms)
		sync.atomic_store(&p.sleeping, false)
		sync.atomic_store(&p.wake_pending, false)

		wrev := pfds[0].revents
		if .IN in wrev {
			for posix.read(p.wake_pipe[0], &drain[0], len(drain)) > 0 {}
		} else if (.HUP in wrev) || (.ERR in wrev) || (.NVAL in wrev) {
			break
		}
	}
}

net_pump_start :: proc(
	p: ^Net_Pump,
	net_dev: ^virtio.Net_Device,
	guest_mem: virtio.Guest_Mem,
	net_mu: ^sync.Mutex,
	vcpu: hv.VCPU,
	wake_requested: ^bool,
) -> bool {
	p^ = Net_Pump{
		net_dev        = net_dev,
		guest_mem      = guest_mem,
		net_mu         = net_mu,
		vcpu           = vcpu,
		wake_requested = wake_requested,
		wake_pipe      = {-1, -1},
	}
	if posix.pipe(&p.wake_pipe) != .OK {
		return false
	}
	set_fd_nonblock(p.wake_pipe[0])
	set_fd_nonblock(p.wake_pipe[1])

	p.th = thread.create(net_pump_proc)
	if p.th == nil {
		posix.close(p.wake_pipe[0])
		posix.close(p.wake_pipe[1])
		p.wake_pipe = {-1, -1}
		return false
	}
	p.th.data = p
	p.started = true
	thread.start(p.th)
	return true
}

net_pump_wake :: proc(p: ^Net_Pump) {
	if !p.started || p.wake_pipe[1] < 0 {
		return
	}
	already_pending := sync.atomic_exchange(&p.wake_pending, true)
	if !already_pending && sync.atomic_load(&p.sleeping) {
		b: u8 = 'W'
		_ = posix.write(p.wake_pipe[1], &b, 1)
	}
}

net_pump_stop :: proc(p: ^Net_Pump) {
	if !p.started {
		return
	}
	sync.atomic_store(&p.stop, true)
	b: u8 = 'S'
	_ = posix.write(p.wake_pipe[1], &b, 1)
	thread.join(p.th)
	thread.destroy(p.th)
	posix.close(p.wake_pipe[0])
	posix.close(p.wake_pipe[1])
	p.wake_pipe = {-1, -1}
	p.started = false
}
