package virtio

import "core:encoding/endian"
import "core:sync"

// VirtIO 1.2 MMIO v2 register offsets (Section 4.2.2)
MMIO_MAGIC_VALUE         :: u64(0x000)
MMIO_VERSION             :: u64(0x004)
MMIO_DEVICE_ID           :: u64(0x008)
MMIO_VENDOR_ID           :: u64(0x00C)
MMIO_DEVICE_FEATURES     :: u64(0x010)
MMIO_DEVICE_FEATURES_SEL :: u64(0x014)
MMIO_DRIVER_FEATURES     :: u64(0x020)
MMIO_DRIVER_FEATURES_SEL :: u64(0x024)
MMIO_QUEUE_SEL           :: u64(0x030)
MMIO_QUEUE_NUM_MAX       :: u64(0x034)
MMIO_QUEUE_NUM           :: u64(0x038)
MMIO_QUEUE_READY         :: u64(0x044)
MMIO_QUEUE_NOTIFY        :: u64(0x050)
MMIO_INTERRUPT_STATUS    :: u64(0x060)
MMIO_INTERRUPT_ACK       :: u64(0x064)
MMIO_STATUS              :: u64(0x070)
MMIO_QUEUE_DESC_LOW      :: u64(0x080)
MMIO_QUEUE_DESC_HIGH     :: u64(0x084)
MMIO_QUEUE_DRIVER_LOW    :: u64(0x090)
MMIO_QUEUE_DRIVER_HIGH   :: u64(0x094)
MMIO_QUEUE_DEVICE_LOW    :: u64(0x0A0)
MMIO_QUEUE_DEVICE_HIGH   :: u64(0x0A4)
MMIO_CONFIG_GENERATION   :: u64(0x0FC)
MMIO_CONFIG_SPACE        :: u64(0x100)

VIRTIO_MMIO_MAGIC   :: u32(0x74726976) // "virt"
VIRTIO_MMIO_VERSION :: u32(2)          // Modern VirtIO 1.2
VIRTIO_VENDOR_DOKAR :: u32(0x444F4B52) // "DOKR"

// VirtIO device IDs
VIRTIO_ID_NET     :: u32(1)
VIRTIO_ID_BLOCK   :: u32(2)
VIRTIO_ID_CONSOLE :: u32(3)
VIRTIO_ID_BALLOON :: u32(5)

// Device status bits
STATUS_ACKNOWLEDGE        :: u32(1)
STATUS_DRIVER             :: u32(2)
STATUS_DRIVER_OK          :: u32(4)
STATUS_FEATURES_OK        :: u32(8)
STATUS_DEVICE_NEEDS_RESET :: u32(64)
STATUS_FAILED             :: u32(128)

// Interrupt status bits
IRQ_USED_BUFFER   :: u32(1 << 0)
IRQ_CONFIG_CHANGE :: u32(1 << 1)

MAX_VIRTIO_QUEUES :: 10
MAX_CONFIG_SPACE  :: 64

MMIO_Transport :: struct {
	device_id:           u32,
	vendor_id:           u32,
	device_features:     u64,
	driver_features:     u64,
	device_features_sel: u32,
	driver_features_sel: u32,
	queue_sel:           u32,
	num_queues:          u32,
	queue_max_sizes:     [MAX_VIRTIO_QUEUES]u16,
	queues:              [MAX_VIRTIO_QUEUES]Queue,
	status:              u32,
	interrupt_status:    u32,
	config_generation:   u32,
	config:              [MAX_CONFIG_SPACE]u8,
	config_len:          u32,
	irq_level:           bool,
	on_irq:              proc(ctx: rawptr, level: bool),
	irq_ctx:             rawptr,
}

mmio_init :: proc(
	t: ^MMIO_Transport,
	device_id: u32,
	features: u64,
	queue_sizes: []u16,
	on_irq: proc(ctx: rawptr, level: bool) = nil,
	irq_ctx: rawptr = nil,
) {
	t^ = MMIO_Transport{
		device_id       = device_id,
		vendor_id       = VIRTIO_VENDOR_DOKAR,
		device_features = features | VIRTIO_F_VERSION_1,
		num_queues      = u32(min(len(queue_sizes), MAX_VIRTIO_QUEUES)),
		on_irq          = on_irq,
		irq_ctx         = irq_ctx,
	}
	for i in u32(0) ..< t.num_queues {
		t.queue_max_sizes[i] = queue_sizes[i]
		queue_reset(&t.queues[i], queue_sizes[i])
	}
}

@(private)
mmio_update_irq :: proc(t: ^MMIO_Transport) {
	level := t.interrupt_status != 0
	if level != t.irq_level {
		t.irq_level = level
		if t.on_irq != nil {
			t.on_irq(t.irq_ctx, level)
		}
	}
}

mmio_raise_irq :: proc(t: ^MMIO_Transport, bits: u32) {
	t.interrupt_status |= bits
	mmio_update_irq(t)
}

mmio_reset :: proc(t: ^MMIO_Transport) {
	t.driver_features = 0
	t.device_features_sel = 0
	t.driver_features_sel = 0
	t.queue_sel = 0
	sync.atomic_store(&t.status, 0)
	t.interrupt_status = 0
	for i in u32(0) ..< t.num_queues {
		queue_reset(&t.queues[i], t.queue_max_sizes[i])
	}
	mmio_update_irq(t)
}

mmio_has_feature :: proc(t: ^MMIO_Transport, feat: u64) -> bool {
	return (t.driver_features & feat) != 0
}

mmio_read :: proc(t: ^MMIO_Transport, offset: u64, access_bytes: u64) -> u64 {
	if offset >= MMIO_CONFIG_SPACE {
		cfg_off := offset - MMIO_CONFIG_SPACE
		if cfg_off >= u64(t.config_len) {
			return 0
		}
		n := min(access_bytes, u64(t.config_len) - cfg_off)
		switch n {
		case 1:
			return u64(t.config[cfg_off])
		case 2:
			v, _ := endian.get_u16(t.config[cfg_off : cfg_off + 2], .Little)
			return u64(v)
		case 4:
			v, _ := endian.get_u32(t.config[cfg_off : cfg_off + 4], .Little)
			return u64(v)
		case 8:
			v, _ := endian.get_u64(t.config[cfg_off : cfg_off + 8], .Little)
			return v
		}
		val: u64 = 0
		for i in u64(0) ..< n {
			val |= u64(t.config[cfg_off + i]) << (i * 8)
		}
		return val
	}

	switch offset {
	case MMIO_MAGIC_VALUE:
		return u64(VIRTIO_MMIO_MAGIC)
	case MMIO_VERSION:
		return u64(VIRTIO_MMIO_VERSION)
	case MMIO_DEVICE_ID:
		return u64(t.device_id)
	case MMIO_VENDOR_ID:
		return u64(t.vendor_id)
	case MMIO_DEVICE_FEATURES:
		switch t.device_features_sel {
		case 0: return t.device_features & 0xFFFF_FFFF
		case 1: return (t.device_features >> 32) & 0xFFFF_FFFF
		}
		return 0
	case MMIO_QUEUE_NUM_MAX:
		if t.queue_sel < t.num_queues {
			return u64(t.queues[t.queue_sel].max_size)
		}
		return 0
	case MMIO_QUEUE_READY:
		if t.queue_sel < t.num_queues && t.queues[t.queue_sel].ready {
			return 1
		}
		return 0
	case MMIO_INTERRUPT_STATUS:
		return u64(t.interrupt_status)
	case MMIO_STATUS:
		return u64(t.status)
	case MMIO_CONFIG_GENERATION:
		return u64(t.config_generation)
	}
	return 0
}

// Handles an MMIO write to the VirtIO v2 transport.
// Returns (kicked_queue, true) when the guest writes QueueNotify for a ready queue.
mmio_write :: proc(t: ^MMIO_Transport, offset: u64, value: u64, access_bytes: u64) -> (kicked_queue: int, did_kick: bool) {
	if offset >= MMIO_CONFIG_SPACE {
		cfg_off := offset - MMIO_CONFIG_SPACE
		// VirtIO device config space is read-only except virtio-balloon's
		// `actual` field [4..8) (VirtIO 1.2 §5.5.4).
		if t.device_id != VIRTIO_ID_BALLOON || cfg_off < BALLOON_CFG_ACTUAL || cfg_off >= u64(t.config_len) {
			return 0, false
		}
		n := min(access_bytes, u64(t.config_len) - cfg_off)
		switch n {
		case 1:
			t.config[cfg_off] = u8(value)
		case 2:
			endian.put_u16(t.config[cfg_off : cfg_off + 2], .Little, u16(value))
		case 4:
			endian.put_u32(t.config[cfg_off : cfg_off + 4], .Little, u32(value))
		case 8:
			endian.put_u64(t.config[cfg_off : cfg_off + 8], .Little, value)
		case:
			for i in u64(0) ..< n {
				t.config[cfg_off + i] = u8(value >> (i * 8))
			}
		}
		return 0, false
	}

	v := u32(value)

	switch offset {
	case MMIO_DEVICE_FEATURES_SEL:
		t.device_features_sel = v
	case MMIO_DRIVER_FEATURES_SEL:
		t.driver_features_sel = v
	case MMIO_DRIVER_FEATURES:
		switch t.driver_features_sel {
		case 0:
			t.driver_features = (t.driver_features & 0xFFFF_FFFF_0000_0000) | (u64(v) & t.device_features & 0xFFFF_FFFF)
		case 1:
			hi := (u64(v) << 32) & (t.device_features & 0xFFFF_FFFF_0000_0000)
			t.driver_features = (t.driver_features & 0xFFFF_FFFF) | hi
		}
	case MMIO_QUEUE_SEL:
		t.queue_sel = v
	case MMIO_QUEUE_NUM:
		if t.queue_sel < t.num_queues {
			q := &t.queues[t.queue_sel]
			if !q.ready && v > 0 && v <= u32(q.max_size) && (v & (v - 1)) == 0 {
				q.size = u16(v)
			}
		}
	case MMIO_QUEUE_READY:
		if t.queue_sel < t.num_queues {
			q := &t.queues[t.queue_sel]
			if v == 1 && q.size > 0 {
				q.ready = true
			} else if v == 0 {
				q.ready = false
			}
		}
	case MMIO_QUEUE_NOTIFY:
		if v < t.num_queues && t.queues[v].ready && (t.status & STATUS_DRIVER_OK) != 0 {
			return int(v), true
		}
	case MMIO_INTERRUPT_ACK:
		t.interrupt_status &= ~v
		mmio_update_irq(t)
	case MMIO_STATUS:
		if v == 0 {
			mmio_reset(t)
			return 0, false
		}
		new_status := v
		if (new_status & STATUS_FEATURES_OK) != 0 && (t.driver_features & VIRTIO_F_VERSION_1) == 0 {
			new_status &= ~STATUS_FEATURES_OK
		}
		sync.atomic_store(&t.status, new_status)
	case MMIO_QUEUE_DESC_LOW:
		if t.queue_sel < t.num_queues {
			q := &t.queues[t.queue_sel]
			if !q.ready {
				q.desc_gpa = (q.desc_gpa & 0xFFFF_FFFF_0000_0000) | u64(v)
			}
		}
	case MMIO_QUEUE_DESC_HIGH:
		if t.queue_sel < t.num_queues {
			q := &t.queues[t.queue_sel]
			if !q.ready {
				q.desc_gpa = (q.desc_gpa & 0xFFFF_FFFF) | (u64(v) << 32)
			}
		}
	case MMIO_QUEUE_DRIVER_LOW:
		if t.queue_sel < t.num_queues {
			q := &t.queues[t.queue_sel]
			if !q.ready {
				q.avail_gpa = (q.avail_gpa & 0xFFFF_FFFF_0000_0000) | u64(v)
			}
		}
	case MMIO_QUEUE_DRIVER_HIGH:
		if t.queue_sel < t.num_queues {
			q := &t.queues[t.queue_sel]
			if !q.ready {
				q.avail_gpa = (q.avail_gpa & 0xFFFF_FFFF) | (u64(v) << 32)
			}
		}
	case MMIO_QUEUE_DEVICE_LOW:
		if t.queue_sel < t.num_queues {
			q := &t.queues[t.queue_sel]
			if !q.ready {
				q.used_gpa = (q.used_gpa & 0xFFFF_FFFF_0000_0000) | u64(v)
			}
		}
	case MMIO_QUEUE_DEVICE_HIGH:
		if t.queue_sel < t.num_queues {
			q := &t.queues[t.queue_sel]
			if !q.ready {
				q.used_gpa = (q.used_gpa & 0xFFFF_FFFF) | (u64(v) << 32)
			}
		}
	}
	return 0, false
}
