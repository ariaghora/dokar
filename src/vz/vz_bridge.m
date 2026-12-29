#import "vz_bridge.h"

#import <Foundation/Foundation.h>
#import <Virtualization/Virtualization.h>
#import <dispatch/dispatch.h>
#import <net/ethernet.h>
#import <os/lock.h>
#import <string.h>
#import <unistd.h>

static void copy_err_cstr(char *buf, size_t cap, const char *msg) {
    if (!buf || cap == 0) {
        return;
    }
    if (!msg) {
        buf[0] = '\0';
        return;
    }
    size_t n = strlen(msg);
    if (n >= cap) {
        n = cap - 1;
    }
    memcpy(buf, msg, n);
    buf[n] = '\0';
}

static void copy_nserror(char *buf, size_t cap, NSError *err, const char *fallback) {
    if (!buf || cap == 0) {
        return;
    }
    if (err) {
        NSString *desc = err.localizedDescription;
        if (desc && desc.length > 0) {
            copy_err_cstr(buf, cap, desc.UTF8String);
            return;
        }
    }
    copy_err_cstr(buf, cap, fallback);
}

static vz_vm_state_t map_vz_state(VZVirtualMachineState st) {
    switch (st) {
        case VZVirtualMachineStateStopped:  return VZ_STATE_STOPPED;
        case VZVirtualMachineStateRunning:  return VZ_STATE_RUNNING;
        case VZVirtualMachineStatePaused:   return VZ_STATE_PAUSED;
        case VZVirtualMachineStateError:    return VZ_STATE_ERROR;
        case VZVirtualMachineStateStarting: return VZ_STATE_STARTING;
        case VZVirtualMachineStatePausing:  return VZ_STATE_PAUSING;
        case VZVirtualMachineStateResuming: return VZ_STATE_RESUMING;
        case VZVirtualMachineStateStopping: return VZ_STATE_STOPPING;
        default:                            return VZ_STATE_STOPPED;
    }
}

static VZVirtualMachineConfiguration *build_vz_configuration(
    const vz_vm_config_t *cfg,
    char *err_buf,
    size_t err_cap
) {
    if (!cfg) {
        copy_err_cstr(err_buf, err_cap, "null VZ VM configuration");
        return nil;
    }
    if (!cfg->kernel_path || cfg->kernel_path[0] == '\0') {
        copy_err_cstr(err_buf, err_cap, "kernel path is required");
        return nil;
    }
    if (cfg->vcpu_count == 0) {
        copy_err_cstr(err_buf, err_cap, "vcpu_count must be greater than 0");
        return nil;
    }
    if (cfg->memory_bytes == 0) {
        copy_err_cstr(err_buf, err_cap, "memory_bytes must be greater than 0");
        return nil;
    }

    VZVirtualMachineConfiguration *config = [[VZVirtualMachineConfiguration alloc] init];
    config.CPUCount = (NSUInteger)cfg->vcpu_count;
    config.memorySize = cfg->memory_bytes;
    config.platform = [[VZGenericPlatformConfiguration alloc] init];

    NSString *kernelStr = [NSString stringWithUTF8String:cfg->kernel_path];
    if (!kernelStr) {
        copy_err_cstr(err_buf, err_cap, "invalid UTF-8 in kernel_path");
        return nil;
    }
    NSURL *kernelURL = [NSURL fileURLWithPath:kernelStr];
    VZLinuxBootLoader *bootLoader = [[VZLinuxBootLoader alloc] initWithKernelURL:kernelURL];
    if (cfg->cmdline && cfg->cmdline[0] != '\0') {
        NSString *cmdStr = [NSString stringWithUTF8String:cfg->cmdline];
        if (!cmdStr) {
            copy_err_cstr(err_buf, err_cap, "invalid UTF-8 in cmdline");
            return nil;
        }
        bootLoader.commandLine = cmdStr;
    }
    if (cfg->initrd_path && cfg->initrd_path[0] != '\0') {
        NSString *initrdStr = [NSString stringWithUTF8String:cfg->initrd_path];
        if (!initrdStr) {
            copy_err_cstr(err_buf, err_cap, "invalid UTF-8 in initrd_path");
            return nil;
        }
        bootLoader.initialRamdiskURL = [NSURL fileURLWithPath:initrdStr];
    }
    config.bootLoader = bootLoader;

    // Storage devices (primary rootfs, optional overlay lower deltas, optional upper disk).
    if (cfg->disk_count > 0 && cfg->disks) {
        NSMutableArray<VZStorageDeviceConfiguration *> *storage =
            [NSMutableArray arrayWithCapacity:cfg->disk_count];
        for (size_t i = 0; i < cfg->disk_count; i++) {
            const vz_disk_config_t *d = &cfg->disks[i];
            if (!d->path || d->path[0] == '\0') {
                copy_err_cstr(err_buf, err_cap, "empty disk path in VZ configuration");
                return nil;
            }
            NSString *dPath = [NSString stringWithUTF8String:d->path];
            if (!dPath) {
                copy_err_cstr(err_buf, err_cap, "invalid UTF-8 in disk path");
                return nil;
            }
            NSURL *dURL = [NSURL fileURLWithPath:dPath];
            NSError *dErr = nil;
            VZDiskImageStorageDeviceAttachment *att = nil;
            if (d->read_only) {
                att = [[VZDiskImageStorageDeviceAttachment alloc] initWithURL:dURL readOnly:YES error:&dErr];
            } else {
                VZDiskImageCachingMode cacheMode = d->no_fsync
                    ? VZDiskImageCachingModeCached
                    : VZDiskImageCachingModeAutomatic;
                VZDiskImageSynchronizationMode syncMode = d->no_fsync
                    ? VZDiskImageSynchronizationModeNone
                    : VZDiskImageSynchronizationModeFsync;
                att = [[VZDiskImageStorageDeviceAttachment alloc]
                    initWithURL:dURL
                       readOnly:NO
                    cachingMode:cacheMode
            synchronizationMode:syncMode
                          error:&dErr];
            }
            if (!att) {
                copy_nserror(err_buf, err_cap, dErr, "failed to attach VirtIO block disk image");
                return nil;
            }
            VZVirtioBlockDeviceConfiguration *blk =
                [[VZVirtioBlockDeviceConfiguration alloc] initWithAttachment:att];
            [storage addObject:blk];
        }
        config.storageDevices = storage;
    }

    // Serial consoles (hvc0 app I/O, hvc1 control channel, hvc2 exec/docker.sock bridge).
    // Always pass closeOnDealloc:NO so Odin owns deterministic FD lifetime.
    if (cfg->serial_count > 0 && cfg->serials) {
        NSMutableArray<VZSerialPortConfiguration *> *serials =
            [NSMutableArray arrayWithCapacity:cfg->serial_count];
        for (size_t i = 0; i < cfg->serial_count; i++) {
            const vz_serial_config_t *s = &cfg->serials[i];
            NSFileHandle *rfh = (s->read_fd >= 0)
                ? [[NSFileHandle alloc] initWithFileDescriptor:s->read_fd closeOnDealloc:NO]
                : nil;
            NSFileHandle *wfh = (s->write_fd >= 0)
                ? [[NSFileHandle alloc] initWithFileDescriptor:s->write_fd closeOnDealloc:NO]
                : nil;
            VZFileHandleSerialPortAttachment *att =
                [[VZFileHandleSerialPortAttachment alloc] initWithFileHandleForReading:rfh
                                                                  fileHandleForWriting:wfh];
            VZVirtioConsoleDeviceSerialPortConfiguration *port =
                [[VZVirtioConsoleDeviceSerialPortConfiguration alloc] init];
            port.attachment = att;
            [serials addObject:port];
        }
        config.serialPorts = serials;
    }

    // Networking via connected AF_UNIX SOCK_DGRAM socketpair bridged to dokar's Odin net.Stack.
    if (cfg->net_fd >= 0) {
        NSFileHandle *nfh = [[NSFileHandle alloc] initWithFileDescriptor:cfg->net_fd closeOnDealloc:NO];
        VZFileHandleNetworkDeviceAttachment *natt =
            [[VZFileHandleNetworkDeviceAttachment alloc] initWithFileHandle:nfh];
        if (cfg->net_mtu >= 1500 && cfg->net_mtu <= 65535) {
            natt.maximumTransmissionUnit = (NSInteger)cfg->net_mtu;
        }
        VZVirtioNetworkDeviceConfiguration *ndev = [[VZVirtioNetworkDeviceConfiguration alloc] init];
        ndev.attachment = natt;
        bool has_mac = false;
        for (int i = 0; i < 6; i++) {
            if (cfg->net_mac[i] != 0) {
                has_mac = true;
                break;
            }
        }
        if (has_mac) {
            ether_addr_t ea;
            memcpy(ea.octet, cfg->net_mac, 6);
            ndev.MACAddress = [[VZMACAddress alloc] initWithEthernetAddress:ea];
        }
        config.networkDevices = @[ndev];
    }

    // Directory sharing: Apple Rosetta 2 VirtIO-FS share + user bind/volume mounts.
    NSMutableArray<VZDirectorySharingDeviceConfiguration *> *dirShares = [NSMutableArray array];
    if (cfg->enable_rosetta) {
#ifdef __arm64__
        NSError *rErr = nil;
        VZLinuxRosettaDirectoryShare *rosettaShare =
            [[VZLinuxRosettaDirectoryShare alloc] initWithError:&rErr];
        if (!rosettaShare) {
            copy_nserror(err_buf, err_cap, rErr, "failed to initialize Apple Rosetta 2 directory share");
            return nil;
        }
        // Enable AOT translation caching via Linux abstract socket so rosettad works across
        // pivot_root and --read-only container rootfs without needing /run/rosettad.
        // Gracefully fall back to uncached Rosetta if caching setup fails.
        if (@available(macOS 14.0, *)) {
            NSString *sockName = (cfg->rosetta_cache_socket && cfg->rosetta_cache_socket[0] != '\0')
                ? [NSString stringWithUTF8String:cfg->rosetta_cache_socket]
                : @"rosetta";
            if (sockName) {
                NSError *cErr = nil;
                VZLinuxRosettaAbstractSocketCachingOptions *cacheOpts =
                    [[VZLinuxRosettaAbstractSocketCachingOptions alloc] initWithName:sockName error:&cErr];
                if (cacheOpts) {
                    rosettaShare.options = cacheOpts;
                } else {
                    rosettaShare.options = nil;
                }
            }
        }
        NSString *rTag = (cfg->rosetta_tag && cfg->rosetta_tag[0] != '\0')
            ? [NSString stringWithUTF8String:cfg->rosetta_tag]
            : @"dokar-rosetta";
        if (!rTag) {
            copy_err_cstr(err_buf, err_cap, "invalid UTF-8 in rosetta_tag");
            return nil;
        }
        NSError *tagErr = nil;
        if (![VZVirtioFileSystemDeviceConfiguration validateTag:rTag error:&tagErr]) {
            copy_nserror(err_buf, err_cap, tagErr, "invalid Rosetta VirtIO-FS tag");
            return nil;
        }
        VZVirtioFileSystemDeviceConfiguration *rDev =
            [[VZVirtioFileSystemDeviceConfiguration alloc] initWithTag:rTag];
        rDev.share = rosettaShare;
        [dirShares addObject:rDev];
#else
        copy_err_cstr(err_buf, err_cap, "Apple Rosetta 2 for Linux requires Apple Silicon (arm64)");
        return nil;
#endif
    }

    if (cfg->share_count > 0 && cfg->shares) {
        for (size_t i = 0; i < cfg->share_count; i++) {
            const vz_share_config_t *sh = &cfg->shares[i];
            if (!sh->tag || sh->tag[0] == '\0' || !sh->host_dir || sh->host_dir[0] == '\0') {
                copy_err_cstr(err_buf, err_cap, "empty tag or host_dir in VirtIO-FS share");
                return nil;
            }
            NSString *tagStr = [NSString stringWithUTF8String:sh->tag];
            NSString *dirStr = [NSString stringWithUTF8String:sh->host_dir];
            if (!tagStr || !dirStr) {
                copy_err_cstr(err_buf, err_cap, "invalid UTF-8 in VirtIO-FS share");
                return nil;
            }
            NSError *tagErr = nil;
            if (![VZVirtioFileSystemDeviceConfiguration validateTag:tagStr error:&tagErr]) {
                copy_nserror(err_buf, err_cap, tagErr, "invalid VirtIO-FS mount tag");
                return nil;
            }
            NSURL *dirURL = [NSURL fileURLWithPath:dirStr isDirectory:YES];
            VZSharedDirectory *sharedDir =
                [[VZSharedDirectory alloc] initWithURL:dirURL readOnly:sh->read_only ? YES : NO];
            VZSingleDirectoryShare *single =
                [[VZSingleDirectoryShare alloc] initWithDirectory:sharedDir];
            VZVirtioFileSystemDeviceConfiguration *fsDev =
                [[VZVirtioFileSystemDeviceConfiguration alloc] initWithTag:tagStr];
            fsDev.share = single;
            [dirShares addObject:fsDev];
        }
    }
    if (dirShares.count > 0) {
        config.directorySharingDevices = dirShares;
    }

    if (cfg->enable_balloon) {
        config.memoryBalloonDevices = @[[[VZVirtioTraditionalMemoryBalloonDeviceConfiguration alloc] init]];
    }
    if (cfg->enable_entropy) {
        config.entropyDevices = @[[[VZVirtioEntropyDeviceConfiguration alloc] init]];
    }

    NSError *valErr = nil;
    if (![config validateWithError:&valErr]) {
        copy_nserror(err_buf, err_cap, valErr, "VZVirtualMachineConfiguration validation failed");
        return nil;
    }
    return config;
}

@interface DokarVZHandle : NSObject <VZVirtualMachineDelegate>
@property (nonatomic, strong) VZVirtualMachine *vm;
@property (nonatomic, strong) dispatch_queue_t queue;
@end

@implementation DokarVZHandle {
    os_unfair_lock _lock;
    int            _stopEventFd;
    vz_stop_kind_t _stopKind;
    NSString      *_stopError;
    BOOL           _stopped;
}

- (instancetype)initWithConfiguration:(VZVirtualMachineConfiguration *)config stopEventFd:(int)stopFd {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _stopEventFd = stopFd;
        _stopKind = VZ_STOP_NONE;
        _stopError = nil;
        _stopped = NO;
        _queue = dispatch_queue_create("dev.dokar.vz.vm", DISPATCH_QUEUE_SERIAL);
        _vm = [[VZVirtualMachine alloc] initWithConfiguration:config queue:_queue];
        _vm.delegate = self;
    }
    return self;
}

- (void)signalStop:(vz_stop_kind_t)kind error:(NSError * _Nullable)error {
    int fd = -1;
    os_unfair_lock_lock(&_lock);
    if (!_stopped) {
        _stopped = YES;
        _stopKind = kind;
        if (error && error.localizedDescription) {
            _stopError = [error.localizedDescription copy];
        }
        fd = _stopEventFd;
    }
    os_unfair_lock_unlock(&_lock);

    if (fd >= 0) {
        uint8_t byte = (kind == VZ_STOP_ERROR) ? (uint8_t)'E' : (uint8_t)'G';
        ssize_t r;
        do {
            r = write(fd, &byte, 1);
        } while (r < 0 && errno == EINTR);
    }
}

- (void)guestDidStopVirtualMachine:(VZVirtualMachine *)virtualMachine {
    (void)virtualMachine;
    [self signalStop:VZ_STOP_GUEST error:nil];
}

- (void)virtualMachine:(VZVirtualMachine *)virtualMachine didStopWithError:(NSError *)error {
    (void)virtualMachine;
    [self signalStop:VZ_STOP_ERROR error:error];
}

- (void)virtualMachine:(VZVirtualMachine *)virtualMachine
         networkDevice:(VZNetworkDevice *)networkDevice
attachmentWasDisconnectedWithError:(NSError *)error {
    (void)virtualMachine;
    (void)networkDevice;
    (void)error;
}

- (vz_stop_kind_t)stopInfoCopyError:(char *)errBuf cap:(size_t)errCap {
    os_unfair_lock_lock(&_lock);
    vz_stop_kind_t kind = _stopKind;
    NSString *err = _stopError;
    os_unfair_lock_unlock(&_lock);
    if (errBuf && errCap > 0) {
        copy_err_cstr(errBuf, errCap, err ? err.UTF8String : "");
    }
    return kind;
}

- (void)markHostStopped {
    os_unfair_lock_lock(&_lock);
    if (!_stopped) {
        _stopped = YES;
        _stopKind = VZ_STOP_HOST;
    }
    os_unfair_lock_unlock(&_lock);
}

- (void)detachEventFd {
    os_unfair_lock_lock(&_lock);
    _stopEventFd = -1;
    os_unfair_lock_unlock(&_lock);
}

@end

vz_rosetta_availability_t vz_rosetta_availability(void) {
    @autoreleasepool {
#ifdef __arm64__
        switch ([VZLinuxRosettaDirectoryShare availability]) {
            case VZLinuxRosettaAvailabilityInstalled:
                return VZ_ROSETTA_INSTALLED;
            case VZLinuxRosettaAvailabilityNotInstalled:
                return VZ_ROSETTA_NOT_INSTALLED;
            case VZLinuxRosettaAvailabilityNotSupported:
            default:
                return VZ_ROSETTA_NOT_SUPPORTED;
        }
#else
        return VZ_ROSETTA_NOT_SUPPORTED;
#endif
    }
}

bool vz_is_supported(void) {
    @autoreleasepool {
        return [VZVirtualMachine isSupported] ? true : false;
    }
}

void vz_get_limits(vz_limits_t *out_limits) {
    if (!out_limits) {
        return;
    }
    @autoreleasepool {
        out_limits->min_cpus         = (uint32_t)[VZVirtualMachineConfiguration minimumAllowedCPUCount];
        out_limits->max_cpus         = (uint32_t)[VZVirtualMachineConfiguration maximumAllowedCPUCount];
        out_limits->min_memory_bytes = [VZVirtualMachineConfiguration minimumAllowedMemorySize];
        out_limits->max_memory_bytes = [VZVirtualMachineConfiguration maximumAllowedMemorySize];
        out_limits->supported        = [VZVirtualMachine isSupported] ? true : false;
    }
}

bool vz_validate_config(const vz_vm_config_t *cfg, char *err_buf, size_t err_cap) {
    @autoreleasepool {
        copy_err_cstr(err_buf, err_cap, "");
        VZVirtualMachineConfiguration *config = build_vz_configuration(cfg, err_buf, err_cap);
        return config != nil;
    }
}

vz_vm_t *vz_vm_create(const vz_vm_config_t *cfg, char *err_buf, size_t err_cap) {
    @autoreleasepool {
        copy_err_cstr(err_buf, err_cap, "");
        VZVirtualMachineConfiguration *config = build_vz_configuration(cfg, err_buf, err_cap);
        if (!config) {
            return NULL;
        }
        DokarVZHandle *handle = [[DokarVZHandle alloc] initWithConfiguration:config
                                                                 stopEventFd:cfg->stop_event_fd];
        if (!handle || !handle.vm) {
            copy_err_cstr(err_buf, err_cap, "failed to allocate VZVirtualMachine");
            return NULL;
        }
        return (vz_vm_t *)CFBridgingRetain(handle);
    }
}

bool vz_vm_start(vz_vm_t *vm, char *err_buf, size_t err_cap) {
    if (!vm) {
        copy_err_cstr(err_buf, err_cap, "null VZ VM handle");
        return false;
    }
    @autoreleasepool {
        copy_err_cstr(err_buf, err_cap, "");
        DokarVZHandle *handle = (__bridge DokarVZHandle *)vm;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block BOOL ok = NO;
        __block NSError *startErr = nil;

        dispatch_async(handle.queue, ^{
            if (!handle.vm.canStart) {
                startErr = [NSError errorWithDomain:@"dev.dokar.vz"
                                               code:1
                                           userInfo:@{NSLocalizedDescriptionKey: @"VZVirtualMachine cannot start in current state"}];
                dispatch_semaphore_signal(sem);
                return;
            }
            [handle.vm startWithCompletionHandler:^(NSError * _Nullable err) {
                if (!err) {
                    ok = YES;
                } else {
                    startErr = err;
                }
                dispatch_semaphore_signal(sem);
            }];
        });

        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        if (!ok) {
            copy_nserror(err_buf, err_cap, startErr, "VZVirtualMachine start failed");
            return false;
        }
        return true;
    }
}

bool vz_vm_request_stop(vz_vm_t *vm, char *err_buf, size_t err_cap) {
    if (!vm) {
        copy_err_cstr(err_buf, err_cap, "null VZ VM handle");
        return false;
    }
    @autoreleasepool {
        copy_err_cstr(err_buf, err_cap, "");
        DokarVZHandle *handle = (__bridge DokarVZHandle *)vm;
        __block BOOL ok = NO;
        __block NSError *reqErr = nil;

        dispatch_sync(handle.queue, ^{
            if (handle.vm.state == VZVirtualMachineStateStopped) {
                ok = YES;
                return;
            }
            if (handle.vm.canRequestStop) {
                ok = [handle.vm requestStopWithError:&reqErr];
            } else {
                reqErr = [NSError errorWithDomain:@"dev.dokar.vz"
                                             code:2
                                         userInfo:@{NSLocalizedDescriptionKey: @"VZVirtualMachine cannot request stop in current state"}];
            }
        });

        if (!ok) {
            copy_nserror(err_buf, err_cap, reqErr, "VZVirtualMachine requestStopWithError failed");
            return false;
        }
        return true;
    }
}

bool vz_vm_stop(vz_vm_t *vm, uint32_t timeout_ms, char *err_buf, size_t err_cap) {
    if (!vm) {
        copy_err_cstr(err_buf, err_cap, "null VZ VM handle");
        return false;
    }
    @autoreleasepool {
        copy_err_cstr(err_buf, err_cap, "");
        DokarVZHandle *handle = (__bridge DokarVZHandle *)vm;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        __block BOOL ok = NO;
        __block NSError *stopErr = nil;

        dispatch_async(handle.queue, ^{
            if (handle.vm.state == VZVirtualMachineStateStopped) {
                ok = YES;
                dispatch_semaphore_signal(sem);
                return;
            }
            if (!handle.vm.canStop) {
                ok = YES;
                dispatch_semaphore_signal(sem);
                return;
            }
            [handle.vm stopWithCompletionHandler:^(NSError * _Nullable err) {
                if (!err) {
                    ok = YES;
                    [handle markHostStopped];
                } else {
                    stopErr = err;
                }
                dispatch_semaphore_signal(sem);
            }];
        });

        uint32_t wait_ms = timeout_ms > 0 ? timeout_ms : 5000;
        dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)wait_ms * NSEC_PER_MSEC);
        if (dispatch_semaphore_wait(sem, deadline) != 0) {
            copy_err_cstr(err_buf, err_cap, "timed out waiting for VZVirtualMachine stop");
            return false;
        }
        if (!ok) {
            copy_nserror(err_buf, err_cap, stopErr, "VZVirtualMachine stopWithCompletionHandler failed");
            return false;
        }
        return true;
    }
}

vz_vm_state_t vz_vm_state(vz_vm_t *vm) {
    if (!vm) {
        return VZ_STATE_STOPPED;
    }
    @autoreleasepool {
        DokarVZHandle *handle = (__bridge DokarVZHandle *)vm;
        __block vz_vm_state_t st = VZ_STATE_STOPPED;
        dispatch_sync(handle.queue, ^{
            st = map_vz_state(handle.vm.state);
        });
        return st;
    }
}

vz_stop_kind_t vz_vm_stop_info(vz_vm_t *vm, char *err_buf, size_t err_cap) {
    if (!vm) {
        copy_err_cstr(err_buf, err_cap, "");
        return VZ_STOP_NONE;
    }
    @autoreleasepool {
        DokarVZHandle *handle = (__bridge DokarVZHandle *)vm;
        return [handle stopInfoCopyError:err_buf cap:err_cap];
    }
}

void vz_vm_destroy(vz_vm_t *vm) {
    if (!vm) {
        return;
    }
    @autoreleasepool {
        DokarVZHandle *handle = (DokarVZHandle *)CFBridgingRelease(vm);
        [handle detachEventFd];
        dispatch_sync(handle.queue, ^{
            handle.vm.delegate = nil;
        });
        handle.vm = nil;
    }
}
