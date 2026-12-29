#ifndef DOKAR_VZ_BRIDGE_H
#define DOKAR_VZ_BRIDGE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum vz_rosetta_availability {
    VZ_ROSETTA_NOT_SUPPORTED = 0,
    VZ_ROSETTA_NOT_INSTALLED = 1,
    VZ_ROSETTA_INSTALLED     = 2,
} vz_rosetta_availability_t;

typedef enum vz_stop_kind {
    VZ_STOP_NONE  = 0,
    VZ_STOP_GUEST = 1,
    VZ_STOP_ERROR = 2,
    VZ_STOP_HOST  = 3,
} vz_stop_kind_t;

typedef enum vz_vm_state {
    VZ_STATE_STOPPED  = 0,
    VZ_STATE_RUNNING  = 1,
    VZ_STATE_PAUSED   = 2,
    VZ_STATE_ERROR    = 3,
    VZ_STATE_STARTING = 4,
    VZ_STATE_PAUSING  = 5,
    VZ_STATE_RESUMING = 6,
    VZ_STATE_STOPPING = 7,
} vz_vm_state_t;

typedef struct vz_limits {
    uint32_t min_cpus;
    uint32_t max_cpus;
    uint64_t min_memory_bytes;
    uint64_t max_memory_bytes;
    bool     supported;
} vz_limits_t;

typedef struct vz_disk_config {
    const char *path;
    bool        read_only;
    bool        no_fsync;
} vz_disk_config_t;

typedef struct vz_serial_config {
    int read_fd;  /* Host->guest pipe read end (-1 for nil). */
    int write_fd; /* Guest->host pipe write end (-1 for nil). */
} vz_serial_config_t;

typedef struct vz_share_config {
    const char *tag;
    const char *host_dir;
    bool        read_only;
} vz_share_config_t;

typedef struct vz_vm_config {
    const char               *kernel_path;
    const char               *initrd_path;
    const char               *cmdline;
    uint64_t                  memory_bytes;
    uint32_t                  vcpu_count;

    const vz_disk_config_t   *disks;
    size_t                    disk_count;

    const vz_serial_config_t *serials;
    size_t                    serial_count;

    int                       net_fd; /* Connected AF_UNIX SOCK_DGRAM fd, or -1 */
    uint8_t                   net_mac[6];
    uint32_t                  net_mtu;

    const vz_share_config_t  *shares;
    size_t                    share_count;

    bool                      enable_rosetta;
    const char               *rosetta_tag;
    const char               *rosetta_cache_socket;

    bool                      enable_balloon;
    bool                      enable_entropy;

    int                       stop_event_fd; /* Self-pipe write end signaled on VM stop, or -1 */
} vz_vm_config_t;

typedef struct vz_vm vz_vm_t;

vz_rosetta_availability_t vz_rosetta_availability(void);
bool                      vz_is_supported(void);
void                      vz_get_limits(vz_limits_t *out_limits);

bool     vz_validate_config(const vz_vm_config_t *cfg, char *err_buf, size_t err_cap);
vz_vm_t *vz_vm_create(const vz_vm_config_t *cfg, char *err_buf, size_t err_cap);
bool     vz_vm_start(vz_vm_t *vm, char *err_buf, size_t err_cap);
bool     vz_vm_request_stop(vz_vm_t *vm, char *err_buf, size_t err_cap);
bool     vz_vm_stop(vz_vm_t *vm, uint32_t timeout_ms, char *err_buf, size_t err_cap);
vz_vm_state_t  vz_vm_state(vz_vm_t *vm);
vz_stop_kind_t vz_vm_stop_info(vz_vm_t *vm, char *err_buf, size_t err_cap);
void     vz_vm_destroy(vz_vm_t *vm);

#ifdef __cplusplus
}
#endif

#endif /* DOKAR_VZ_BRIDGE_H */
