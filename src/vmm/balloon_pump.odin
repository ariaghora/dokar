package vmm

import "core:c"
import "core:sync"
import "core:sys/posix"
import "core:thread"

import "../hv"
import "../virtio"

// Zero-idle-CPU background stats timer for virtio-balloon.
// Sleeps in posix.poll() on its stop pipe for 5-10 seconds per tick and ONLY
// returns the held statsq buffer (and wakes vCPU 0) when a guest virtio_balloon
// driver is active and has parked a statsq buffer.
Balloon_Pump :: struct {
	balloon_dev:      ^virtio.Balloon_Device,
	guest_mem:        virtio.Guest_Mem,
	balloon_mu:       ^sync.Mutex,
	vcpu:             hv.VCPU,
	wake_requested:   ^bool,
	wake_pipe:        [2]posix.FD,
	stop:             bool,
	th:               ^thread.Thread,
	started:          bool,
	wake_vcpu_on_req: bool,
	override_ms:      int, // > 0 overrides poll interval (used by unit tests)
	poll_iters:       u64,
}

@(private)
balloon_pump_proc :: proc(t: ^thread.Thread) {
	p := (^Balloon_Pump)(t.data)
	drain: [32]u8

	for !sync.atomic_load(&p.stop) {
		sync.mutex_lock(p.balloon_mu)
		interval_ms := p.override_ms if p.override_ms > 0 else virtio.balloon_next_poll_interval_ms(p.balloon_dev)
		sync.mutex_unlock(p.balloon_mu)

		pfd := posix.pollfd{fd = p.wake_pipe[0], events = {.IN}}
		rc := posix.poll(&pfd, 1, c.int(interval_ms))
		sync.atomic_add(&p.poll_iters, 1)

		if sync.atomic_load(&p.stop) {
			break
		}

		if rc > 0 {
			rev := pfd.revents
			if .IN in rev {
				for posix.read(p.wake_pipe[0], &drain[0], len(drain)) > 0 {}
			}
			if (.HUP in rev) || (.ERR in rev) || (.NVAL in rev) {
				break
			}
			continue
		}

		// Poll timeout elapsed: request fresh guest stats only if guest driver is live.
		sync.mutex_lock(p.balloon_mu)
		requested := virtio.balloon_request_stats(p.balloon_dev, p.guest_mem)
		sync.mutex_unlock(p.balloon_mu)

		if requested && p.wake_vcpu_on_req {
			if p.wake_requested != nil {
				sync.atomic_store(p.wake_requested, true)
			}
			v := p.vcpu
			_ = hv.hv_vcpus_exit(&v, 1)
		}
	}
}

balloon_pump_start :: proc(
	p: ^Balloon_Pump,
	balloon_dev: ^virtio.Balloon_Device,
	guest_mem: virtio.Guest_Mem,
	balloon_mu: ^sync.Mutex,
	vcpu: hv.VCPU,
	wake_requested: ^bool,
	wake_vcpu_on_req: bool = true,
	override_ms: int = 0,
) -> bool {
	p^ = Balloon_Pump{
		balloon_dev      = balloon_dev,
		guest_mem        = guest_mem,
		balloon_mu       = balloon_mu,
		vcpu             = vcpu,
		wake_requested   = wake_requested,
		wake_pipe        = {-1, -1},
		wake_vcpu_on_req = wake_vcpu_on_req,
		override_ms      = override_ms,
	}
	if posix.pipe(&p.wake_pipe) != .OK {
		return false
	}
	set_fd_nonblock(p.wake_pipe[0])
	set_fd_nonblock(p.wake_pipe[1])

	p.th = thread.create(balloon_pump_proc)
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

balloon_pump_stop :: proc(p: ^Balloon_Pump) {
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
