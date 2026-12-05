#include <CommonCrypto/CommonDigest.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <pwd.h>
#include <signal.h>
#include <spawn.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/sysctl.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#include "libfdt.h"
#include "../../guest/renderer/wire.h"

#define RESOURCES "/Library/Frameworks/Venus.framework/Resources/MicroVM"
#define GPU_SLOTS 4
#define PM_PORT "com.texel-arts.venus-vgpu.pm"
#define PCIE_GPU_WINDOW_MIB 512
#define VALUE_STRING(value) #value
#define STRINGIFY(value) VALUE_STRING(value)
#define POOL_SIZE (INT64_C(1536) << 20)

extern char **environ;
uint64_t venus_vgpu_pci_memory(const void *tree);
int venus_vgpu_add_pool(void *tree, size_t capacity, const uint8_t identity[16]);

struct Runtime {
    char appdir[PATH_MAX];
    char dir[64];
    char pointer[PATH_MAX];
    char console[108];
    char console_log[128];
    char qemu_log[128];
    char doorbell[108];
    char pm_socket[108];
    unsigned slot;
    unsigned transport_clients;
    pid_t server;
    pid_t qemu;
};

static volatile sig_atomic_t stopping;

static void on_signal(int signum)
{
    (void)signum;
    stopping = 1;
}

static bool path_join(char *dst, size_t size, const char *parent, const char *name)
{
    int n = snprintf(dst, size, "%s/%s", parent, name);
    return n >= 0 && (size_t)n < size;
}

#define PATH_TO(dst, parent, name) path_join((dst), sizeof(dst), (parent), (name))

static bool owned_directory(const char *path)
{
    struct stat st;
    return lstat(path, &st) == 0 && S_ISDIR(st.st_mode) &&
           st.st_uid == geteuid() && (st.st_mode & 0777) == 0700;
}

static bool append_all(int fd, const void *data, size_t size)
{
    const char *bytes = data;
    while (size) {
        ssize_t n = write(fd, bytes, size);
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n <= 0) {
            return false;
        }
        bytes += n;
        size -= (size_t)n;
    }
    return true;
}

static bool is_venus_driver(io_service_t service)
{
    CFTypeRef id = IORegistryEntryCreateCFProperty(service, CFSTR("CFBundleIdentifier"),
                                                  NULL, 0);
    bool found = id && CFEqual(id, CFSTR("com.texel-arts.venus-vgpu.driver"));
    if (id) {
        CFRelease(id);
    }
    return found;
}

static bool has_user_client(io_service_t service)
{
    io_iterator_t children;
    if (IORegistryEntryGetChildIterator(service, kIOServicePlane, &children) !=
        KERN_SUCCESS) {
        return true;
    }
    bool busy = false;
    io_object_t child;
    while ((child = IOIteratorNext(children))) {
        CFTypeRef creator = IORegistryEntryCreateCFProperty(
            child, CFSTR("IOUserClientCreator"), NULL, 0);
        if (creator) {
            busy = true;
            CFRelease(creator);
        }
        IOObjectRelease(child);
    }
    IOObjectRelease(children);
    return busy;
}

struct GPU {
    unsigned bdf[3];
    uint32_t vendor;
    uint32_t device;
    bool busy;
    io_string_t registry_path;
};

static bool parse_bdf(const char *text, unsigned bdf[3])
{
    char trailing;
    return (sscanf(text, "%2x:%2x.%1x%c", bdf, bdf + 1, bdf + 2, &trailing) == 3 ||
            sscanf(text, "%2x:%2x:%1x%c", bdf, bdf + 1, bdf + 2, &trailing) == 3) &&
           bdf[0] <= 255 && bdf[1] <= 31 && bdf[2] <= 7;
}

static uint32_t pci_id(io_registry_entry_t pci, CFStringRef key)
{
    CFTypeRef value = IORegistryEntryCreateCFProperty(pci, key, NULL, 0);
    uint32_t result = 0;
    if (value && CFGetTypeID(value) == CFDataGetTypeID() &&
        CFDataGetLength((CFDataRef)value) == sizeof(result)) {
        CFDataGetBytes((CFDataRef)value, CFRangeMake(0, sizeof(result)), (UInt8 *)&result);
    }
    if (value) {
        CFRelease(value);
    }
    return result;
}

enum GPUProfile {
    GPU_NVIDIA = 1 << 0,
    GPU_AMD = 1 << 1,
    GPU_INTEL = 1 << 2,
    GPU_NOUVEAU = 1 << 3,
};

static const char *profile_name(enum GPUProfile profile)
{
    switch (profile) {
    case GPU_NVIDIA: return "nvidia";
    case GPU_AMD: return "amd";
    case GPU_INTEL: return "intel";
    case GPU_NOUVEAU: return "nouveau";
    }
    return NULL;
}

static unsigned guest_profiles(void)
{
    FILE *file = fopen(RESOURCES "/gpu-profiles", "r");
    if (!file) {
        // Older standalone images only advertised NVIDIA through the download manifest.
        return errno == ENOENT ? GPU_NVIDIA : 0;
    }
    unsigned profiles = 0;
    char name[32];
    while (fgets(name, sizeof(name), file)) {
        name[strcspn(name, "\n")] = '\0';
        for (unsigned profile = GPU_NVIDIA; profile <= GPU_NOUVEAU; profile <<= 1) {
            if (!strcmp(name, profile_name(profile))) {
                profiles |= profile;
                break;
            }
        }
    }
    fclose(file);
    return profiles;
}

static enum GPUProfile choose_profile(unsigned profiles, uint32_t vendor, bool proprietary_nvidia)
{
    switch (vendor) {
    case 0x1002: return profiles & GPU_AMD;
    case 0x8086: return profiles & GPU_INTEL;
    case 0x10de:
        if (proprietary_nvidia) return profiles & GPU_NVIDIA;
        return (profiles & GPU_NOUVEAU) ? GPU_NOUVEAU : profiles & GPU_NVIDIA;
    default: return 0;
    }
}

static bool external_nvidia(enum GPUProfile profile)
{
    return profile == GPU_NVIDIA && access(RESOURCES "/nvidia-driver.json", F_OK) == 0;
}

static bool list_gpus(const unsigned *requested, struct GPU *selected)
{
    const unsigned profiles = selected ? 0 : guest_profiles();
    io_iterator_t services;
    if (IOServiceGetMatchingServices(kIOMainPortDefault,
          IOServiceNameMatching("VFIOUserPCIDriver"), &services) != KERN_SUCCESS) {
        return false;
    }
    bool found = false;
    io_service_t service;
    while ((service = IOIteratorNext(services))) {
        io_registry_entry_t pci;
        if (is_venus_driver(service) &&
            IORegistryEntryGetParentEntry(service, kIOServicePlane, &pci) == KERN_SUCCESS) {
            CFTypeRef value = IORegistryEntryCreateCFProperty(pci, CFSTR("pcidebug"), NULL, 0);
            char text[48];
            struct GPU gpu = {0};
            if (value && CFGetTypeID(value) == CFStringGetTypeID() &&
                CFStringGetCString((CFStringRef)value, text, sizeof(text), kCFStringEncodingASCII) &&
                parse_bdf(text, gpu.bdf)) {
                gpu.vendor = pci_id(pci, CFSTR("vendor-id"));
                gpu.device = pci_id(pci, CFSTR("device-id"));
                gpu.busy = has_user_client(service);
                if (!selected) {
                    enum GPUProfile profile = choose_profile(profiles, gpu.vendor, false);
                    printf("%02x:%02x.%x\t%04x\t%04x\t%s\t%s\n", gpu.bdf[0], gpu.bdf[1], gpu.bdf[2],
                           gpu.vendor, gpu.device, gpu.busy ? "busy" : "idle",
                           !profile ? "unsupported" : external_nvidia(profile) ? "download" :
                           profile == GPU_NOUVEAU && external_nvidia(profiles & GPU_NVIDIA) ? "choice" : "ready");
                } else if (!memcmp(requested, gpu.bdf, sizeof(gpu.bdf))) {
                    if (IORegistryEntryGetPath(pci, kIOServicePlane, gpu.registry_path) ==
                        KERN_SUCCESS && gpu.registry_path[0]) {
                        *selected = gpu;
                        found = true;
                    }
                }
            }
            if (value) {
                CFRelease(value);
            }
            IOObjectRelease(pci);
        }
        IOObjectRelease(service);
        if (found) {
            break;
        }
    }
    IOObjectRelease(services);
    return selected ? found : true;
}

static pid_t spawn(const char *path, char *const args[], const char *log)
{
    posix_spawn_file_actions_t actions;
    int error = posix_spawn_file_actions_init(&actions);
    if (error) {
        errno = error;
        return -1;
    }
    pid_t pid = -1;
    error = posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, log,
                                           O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (!error) {
        error = posix_spawn_file_actions_adddup2(&actions, STDOUT_FILENO, STDERR_FILENO);
    }
    if (!error) {
        error = posix_spawn(&pid, path, &actions, NULL, args, environ);
    }
    posix_spawn_file_actions_destroy(&actions);
    errno = error;
    return error ? -1 : pid;
}

static bool exited(pid_t *pid)
{
    if (*pid <= 0) {
        return true;
    }
    int status;
    pid_t result = waitpid(*pid, &status, WNOHANG);
    if (result == *pid || (result < 0 && errno == ECHILD)) {
        *pid = 0;
        return true;
    }
    return false;
}

static bool ready_socket(const char *path)
{
    struct stat st;
    return lstat(path, &st) == 0 && S_ISSOCK(st.st_mode) && st.st_uid == geteuid();
}

static bool guest_ready(const char *path)
{
    const char marker[] = "VENUS MICROVM READY enforcing=1 gpu=";
    FILE *file = fopen(path, "r");
    if (!file) {
        return false;
    }
    char line[512];
    bool ready = false;
    while (fgets(line, sizeof(line), file)) {
        if (!strncmp(line, marker, sizeof(marker) - 1)) {
            ready = true;
            break;
        }
    }
    fclose(file);
    return ready;
}

static bool prepare_ram(const char *pool, const char *base, const char *dtb, uint64_t *pci_memory)
{
    const size_t cap = 1024 * 1024 + 4096;
    uint8_t id[16];
    uint8_t *tree = calloc(1, cap);
    FILE *source = fopen(base, "rb");
    bool ok = false;
    int fd = -1;
    arc4random_buf(id, sizeof(id));

    if (!tree || !source || fread(tree, 1, cap, source) < sizeof(struct fdt_header) ||
        venus_vgpu_add_pool(tree, cap, id)) {
        goto done;
    }
    *pci_memory = venus_vgpu_pci_memory(tree);
    fd = open(pool, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (fd < 0 || ftruncate(fd, POOL_SIZE) < 0 || !append_all(fd, id, sizeof(id))) {
        goto done;
    }
    close(fd);
    fd = open(dtb, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    ok = fd >= 0 && append_all(fd, tree, fdt_totalsize(tree));

done:
    if (fd >= 0) {
        close(fd);
    }
    if (source) {
        fclose(source);
    }
    free(tree);
    return ok;
}

static bool publish(struct Runtime *rt, const struct GPU *gpu)
{
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    char id[32 + 1];
    char path[PATH_MAX], identity[42];
    CC_SHA256(gpu->registry_path, (CC_LONG)strlen(gpu->registry_path), digest);
    for (size_t i = 0; i < 16; i++) {
        snprintf(id + 2 * i, 3, "%02x", digest[i]);
    }
    int size = snprintf(identity, sizeof(identity), "%s %02x:%02x.%x\n",
                        id, gpu->bdf[0], gpu->bdf[1], gpu->bdf[2]);
    if (size != (int)sizeof(identity) - 1 || !PATH_TO(path, rt->dir, "gpu.identity")) {
        return false;
    }
    int identity_fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
    if (identity_fd < 0) {
        return false;
    }
    bool identity_written = append_all(identity_fd, identity, (size_t)size);
    close(identity_fd);
    if (!identity_written) {
        return false;
    }

    char temporary[PATH_MAX], record[80];
    if (!PATH_TO(temporary, rt->appdir, "runtime.XXXXXX")) {
        return false;
    }
    int fd = mkstemp(temporary);
    int length = snprintf(record, sizeof(record), "%s\n", rt->dir);
    if (fd < 0) {
        return false;
    }
    bool written = append_all(fd, record, (size_t)length);
    close(fd);
    bool ok = written && rename(temporary, rt->pointer) == 0;
    if (!ok) {
        unlink(temporary);
    }
    return ok;
}

static void request_guest_shutdown(const char *path)
{
    struct sockaddr_un address = { .sun_family = AF_UNIX };
    if (strlen(path) >= sizeof(address.sun_path)) {
        return;
    }
    strcpy(address.sun_path, path);
    address.sun_len = SUN_LEN(&address);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return;
    }
    if (fcntl(fd, F_SETFL, O_NONBLOCK) == 0 &&
        connect(fd, (struct sockaddr *)&address, address.sun_len) == 0) {
        (void)append_all(fd, "poweroff\n", 9);
    }
    close(fd);
}

static void clean_runtime(struct Runtime *rt)
{
    unlink(rt->pointer);
    if (!exited(&rt->qemu)) {
        request_guest_shutdown(rt->console);
        for (int i = 0; i < 60 && !exited(&rt->qemu); i++) {
            usleep(250000);
        }
    }
    if (!exited(&rt->qemu)) {
        kill(rt->qemu, SIGTERM);
        for (int i = 0; i < 20 && !exited(&rt->qemu); i++) {
            usleep(250000);
        }
        if (!exited(&rt->qemu)) {
            fprintf(stderr, "QEMU has not released the GPU. Keep its enclosure connected. Waiting at %s.\n", rt->dir);
            /* Retain the slot, GPU, and cache locks until QEMU closes the device. */
            while (!exited(&rt->qemu)) {
                usleep(250000);
            }
        }
    }
    if (!exited(&rt->server)) {
        kill(rt->server, SIGTERM);
        waitpid(rt->server, NULL, 0);
    }
    char path[PATH_MAX];
    char guest_name[32] = "last-guest.log", qemu_name[32] = "last-qemu.log";
    if (rt->slot) {
        snprintf(guest_name, sizeof(guest_name), "last-guest.%u.log", rt->slot);
        snprintf(qemu_name, sizeof(qemu_name), "last-qemu.%u.log", rt->slot);
    }
    if (PATH_TO(path, rt->appdir, guest_name)) {
        rename(rt->console_log, path);
    }
    if (PATH_TO(path, rt->appdir, qemu_name)) {
        rename(rt->qemu_log, path);
    }
    const char *files[] = { "pool.ram", "pool.dtb", "vram.qcow2", "doorbell.sock",
                           "doorbell.sock.lock", "pm-link.sock", "venus-pm.sock",
                           "console.sock", "runtime-root.qcow2", "nvidia-driver.raw", "gpu.identity" };
    for (size_t i = 0; i < sizeof(files) / sizeof(files[0]); i++) {
        if (PATH_TO(path, rt->dir, files[i])) {
            unlink(path);
        }
    }
    for (unsigned lane = 0; lane < rt->transport_clients; ++lane) {
        char lock[32];
        snprintf(lock, sizeof(lock), "doorbell.sock.lock.%u", lane);
        if (PATH_TO(path, rt->dir, lock))
            unlink(path);
    }
    rmdir(rt->dir);
}

static uint64_t transport_aperture(const char *directory, uint64_t pci_memory)
{
    const uint64_t gpu_window = (uint64_t)PCIE_GPU_WINDOW_MIB << 20;
    uint64_t physical_memory;
    size_t bytes = sizeof(physical_memory);
    struct statvfs filesystem;
    if (pci_memory <= gpu_window || sysctlbyname("hw.memsize", &physical_memory, &bytes, NULL, 0) ||
        bytes != sizeof(physical_memory) || statvfs(directory, &filesystem) || !filesystem.f_frsize)
        return 0;

    uint64_t budget = pci_memory - gpu_window;
    if (physical_memory < budget)
        budget = physical_memory;
    if (filesystem.f_bavail <= budget / filesystem.f_frsize)
        budget = (uint64_t)filesystem.f_bavail * filesystem.f_frsize;
    /* A PCI BAR is a power of two. Round down to fit the resources above. */
    return budget ? UINT64_C(1) << (63 - __builtin_clzll(budget)) : 0;
}

static bool boot(struct Runtime *rt, const struct GPU *selected, enum GPUProfile profile)
{
    const unsigned *bdf = selected->bdf;
    const bool needs_swap = profile == GPU_NOUVEAU;
    const bool needs_scratch = profile == GPU_NVIDIA || needs_swap;
    char helper[PATH_MAX], helpers[PATH_MAX], qemu_path[PATH_MAX];
    char image_tool[PATH_MAX], doorbell_server[PATH_MAX], qemu_data[PATH_MAX];
    char kernel[PATH_MAX], initrd[PATH_MAX], base[PATH_MAX], template[PATH_MAX];
    char root[PATH_MAX], root_drive[PATH_MAX + 64];
    char archive[PATH_MAX], archive_link[PATH_MAX];
    char runtime_root[PATH_MAX], nvidia_drive[PATH_MAX + 64];
    char pool[128], dtb[128], scratch[128], link[128];
    uint32_t helper_size = sizeof(helper);
    if (_NSGetExecutablePath(helper, &helper_size) ||
        !realpath(helper, helpers)) {
        fputs("Cannot locate the Venus runtime. Reinstall Venus vGPU.\n", stderr);
        return false;
    }
    *strrchr(helpers, '/') = '\0';
    if (!PATH_TO(qemu_path, helpers, "qemu-system-aarch64-vfio") ||
        !PATH_TO(image_tool, helpers, "qemu-img") ||
        !PATH_TO(doorbell_server, helpers, "ivshmem-server") ||
        !PATH_TO(qemu_data, helpers, "../Resources/QEMU") ||
        access(qemu_path, X_OK) || access(image_tool, X_OK) ||
        access(doorbell_server, X_OK) || access(qemu_data, R_OK | X_OK)) {
        fputs("The bundled QEMU runtime is incomplete. Reinstall Venus vGPU.\n", stderr);
        return false;
    }
    uint64_t pci_memory;
    if (!PATH_TO(kernel, RESOURCES, "Image") ||
        !PATH_TO(initrd, RESOURCES, "guest.initrd") ||
        !PATH_TO(base, RESOURCES, needs_swap ? "base-nouveau.dtb" : "base.dtb") ||
        !PATH_TO(template, RESOURCES, needs_swap ? "nouveau-swap.qcow2" : "vram.qcow2") ||
        !PATH_TO(root, RESOURCES, "venus-root.qcow2") ||
        !PATH_TO(pool, rt->dir, "pool.ram") ||
        !PATH_TO(dtb, rt->dir, "pool.dtb") ||
        !PATH_TO(scratch, rt->dir, "vram.qcow2") ||
        !PATH_TO(link, rt->dir, "pm-link.sock") ||
        access(kernel, R_OK) || access(initrd, R_OK) || (needs_scratch && access(template, R_OK)) || access(root, R_OK) ||
        !prepare_ram(pool, base, dtb, &pci_memory)) {
        fputs("Cannot prepare the bundled microVM kernel, guest or RAM.\n", stderr);
        return false;
    }
    const uint64_t aperture_bytes = transport_aperture(rt->dir, pci_memory);
    rt->transport_clients = rv_lane_count(aperture_bytes);
    if (!rt->transport_clients) {
        fputs("Insufficient resources for the Venus shared transport.\n", stderr);
        return false;
    }
    const char *boot_root = root;
    const bool provision_nvidia = external_nvidia(profile);
    if (provision_nvidia) {
        struct stat info;
        if (!PATH_TO(archive, rt->appdir, "nvidia-driver.raw") ||
            !PATH_TO(archive_link, rt->dir, "nvidia-driver.raw") ||
            !PATH_TO(runtime_root, rt->dir, "runtime-root.qcow2") ||
            stat(archive, &info) || !S_ISREG(info.st_mode) || info.st_uid != geteuid() ||
            info.st_size <= 0 || info.st_size % 512 || symlink(archive, archive_link)) {
            fputs("Download the NVIDIA driver in Venus vGPU Settings before starting the VM.\n", stderr);
            return false;
        }
        boot_root = runtime_root;
    }
    const char *backings[] = { template, root };
    const char *overlays[] = { scratch, boot_root };
    for (int i = needs_scratch ? 0 : 1; i < (provision_nvidia ? 2 : 1); i++) {
        char *img[] = { image_tool, "create", "-q", "-f", "qcow2", "-F", "qcow2",
                        "-b", (char *)backings[i], (char *)overlays[i], NULL };
        int status;
        pid_t disk = spawn(img[0], img, rt->qemu_log);
        if (disk <= 0 || waitpid(disk, &status, 0) != disk ||
            !WIFEXITED(status) || WEXITSTATUS(status)) {
            fputs("Cannot create a microVM scratch disk.\n", stderr);
            return false;
        }
    }
    char aperture_capacity[16];
    snprintf(aperture_capacity, sizeof(aperture_capacity), "%lluM",
             (unsigned long long)(aperture_bytes >> 20));
    char *server[] = { doorbell_server, "-F", "-V", "-S", rt->doorbell,
                       "-m", rt->dir, "-l", aperture_capacity, "-n", "1", NULL };
    rt->server = spawn(server[0], server, rt->qemu_log);
    for (int i = 0; i < 50 && !stopping && !exited(&rt->server); i++) {
        if (ready_socket(rt->doorbell)) {
            break;
        }
        usleep(100000);
    }
    if (stopping || !ready_socket(rt->doorbell) || chmod(rt->doorbell, 0600)) {
        fputs("IVSHMEM did not create the Venus socket.\n", stderr);
        return false;
    }

    char memory[240], drive[240], guest_chardev[240], host_chardev[240];
    char serial[360], ivshmem[240], gpu[400], dma[240], cmdline[256];
    snprintf(cmdline, sizeof(cmdline),
             "console=ttyAMA0,115200n8 rdinit=/init enforcing=1 module.sig_enforce=1 "
             "pci=hpmmiosize=32M,hpmmioprefsize=" STRINGIFY(PCIE_GPU_WINDOW_MIB) "M venus.gpu=%s",
             profile_name(profile));
    if (profile == GPU_INTEL) {
        const size_t length = strlen(cmdline);
        snprintf(cmdline + length, sizeof(cmdline) - length, " venus.intel-device=%04x", selected->device);
    }
    snprintf(memory, sizeof(memory), "memory-backend-file,id=pool,size=1536M,mem-path=%s,share=on", pool);
    snprintf(drive, sizeof(drive), "file=%s,if=none,id=vram,format=qcow2", scratch);
    snprintf(root_drive, sizeof(root_drive), "file=%s,if=none,id=venusroot,format=qcow2,readonly=%s",
             boot_root, provision_nvidia ? "off" : "on");
    if (provision_nvidia) {
        snprintf(nvidia_drive, sizeof(nvidia_drive), "file=%s,if=none,id=nvidiaarchive,format=raw,readonly=on",
                 archive_link);
    }
    snprintf(guest_chardev, sizeof(guest_chardev), "socket,id=venusport,path=%s,server=on,wait=off", link);
    snprintf(host_chardev, sizeof(host_chardev), "socket,id=venushost,path=%s,server=off", link);
    snprintf(serial, sizeof(serial), "socket,id=console,path=%s,server=on,wait=off,logfile=%s", rt->console, rt->console_log);
    snprintf(ivshmem, sizeof(ivshmem), "socket,id=ivshmem,path=%s", rt->doorbell);
    snprintf(gpu, sizeof(gpu), "vfio-apple-pci,id=rtx,host=%02x:%02x.%x,bus=gpuport,addr=0,dma-companion=off,dma-bounce-size=0,venus-pm-socket=%s,venus-pm-chardev=venushost",
             bdf[0], bdf[1], bdf[2], rt->pm_socket);
    snprintf(dma, sizeof(dma), "apple-dma-pci,bus=dmaport,addr=0,managed-bdf=256,x-apple-host-bus=%u,x-apple-host-device=%u,x-apple-host-function=%u",
             bdf[0], bdf[1], bdf[2]);
    char *base_args[] = {
        qemu_path, "-L", qemu_data, "-nodefaults",
        "-machine", "virt,accel=hvf", "-cpu", "host", "-smp", "2", "-m", needs_swap ? "8192" : "3072",
        "-object", needs_swap ? "memory-backend-ram,id=ram0,size=6656M" :
                               "memory-backend-ram,id=ram0,size=1536M",
        "-object", memory,
        "-numa", "node,nodeid=0,cpus=0-1,memdev=ram0", "-numa", "node,nodeid=1,memdev=pool",
        "-display", "none", "-monitor", "none", "-chardev", serial, "-serial", "chardev:console",
        "-kernel", kernel, "-initrd", initrd, "-dtb", dtb,
        "-append", cmdline,
        /* The HVF reporting bottom half can stall NVK teardown. */
        "-device", needs_swap ? "virtio-balloon-pci,addr=0x6,free-page-reporting=off,romfile=" :
                                 "virtio-balloon-pci,addr=0x6,free-page-reporting=on,romfile=",
        "-device", "virtio-serial-pci,addr=0x9", "-chardev", guest_chardev, "-chardev", host_chardev,
        "-device", "virtserialport,chardev=venusport,name=" PM_PORT,
        "-device", "pcie-root-port,id=gpuport,bus=pcie.0,addr=0x3,slot=3,chassis=3,mem-reserve=32M,pref64-reserve=" STRINGIFY(PCIE_GPU_WINDOW_MIB) "M,bus-reserve=1",
        "-device", "pcie-root-port,id=dmaport,bus=pcie.0,addr=0x4,slot=4,chassis=4,mem-reserve=8M",
        "-chardev", ivshmem, "-device", "ivshmem-doorbell,chardev=ivshmem,vectors=1,ioeventfd=off,addr=0x5",
        "-device", gpu, "-device", dma,
    };
    char *scratch_args[] = { "-drive", drive, "-device",
        needs_swap ? "virtio-blk-pci,drive=vram,addr=0xc,serial=venus-nvk-swap" :
                     "virtio-blk-pci,drive=vram,addr=0x8" };
    char *root_args[] = { "-drive", root_drive, "-device", "virtio-blk-pci,drive=venusroot,addr=0xa" };
    char *nvidia_args[] = { "-drive", nvidia_drive, "-device", "virtio-blk-pci,drive=nvidiaarchive,addr=0xb" };
    char *qemu[(sizeof(base_args) + sizeof(scratch_args) + sizeof(root_args) + sizeof(nvidia_args)) / sizeof(char *) + 1];
    size_t bytes = sizeof(base_args);
    memcpy(qemu, base_args, bytes);
    if (needs_scratch) {
        memcpy((char *)qemu + bytes, scratch_args, sizeof(scratch_args));
        bytes += sizeof(scratch_args);
    }
    memcpy((char *)qemu + bytes, root_args, sizeof(root_args));
    bytes += sizeof(root_args);
    if (provision_nvidia) {
        memcpy((char *)qemu + bytes, nvidia_args, sizeof(nvidia_args));
        bytes += sizeof(nvidia_args);
    }
    qemu[bytes / sizeof(char *)] = NULL;
    rt->qemu = spawn(qemu[0], qemu, rt->qemu_log);
    return rt->qemu > 0;
}

int main(int argc, char **argv)
{
    if (argc == 2 && !strcmp(argv[1], "--list-gpus")) {
        return list_gpus(NULL, NULL) ? 0 : 1;
    }
    bool probe = argc == 3 && !strcmp(argv[1], "--probe");
    bool proprietary_nvidia = argc == 6 && !strcmp(argv[5], "--proprietary-nvidia");
    bool launch = (argc == 5 || proprietary_nvidia) && !strcmp(argv[1], "--gpu") && !strcmp(argv[3], "--slot");
    unsigned address[3];
    if ((!probe && !launch) || !parse_bdf(argv[2], address) ||
        (launch && (strlen(argv[4]) != 1 || argv[4][0] < '0' || argv[4][0] >= '0' + GPU_SLOTS))) {
        return 2;
    }
    struct GPU gpu;
    if (!list_gpus(address, &gpu) || gpu.busy) {
        fputs("The requested Venus GPU is unavailable or in use.\n", stderr);
        return 1;
    }
    if (probe) {
        printf("Available Venus GPU: %02x:%02x.%x\n", gpu.bdf[0], gpu.bdf[1], gpu.bdf[2]);
        return 0;
    }
    unsigned slot = (unsigned)(argv[4][0] - '0');
    const enum GPUProfile profile = choose_profile(guest_profiles(), gpu.vendor, proprietary_nvidia);
    if (!profile) {
        fputs("The installed Venus guest has no driver for this GPU vendor.\n", stderr);
        return 1;
    }
    struct passwd *user = getpwuid(geteuid());
    struct Runtime rt = { .dir = "/private/tmp/venus-vgpu.XXXXXX", .slot = slot };
    char support[PATH_MAX], lock[PATH_MAX], slot_lock[PATH_MAX], gpu_lock[PATH_MAX];
    char record[16] = "runtime", lock_name[24], gpu_lock_name[24];
    if (slot) {
        snprintf(record, sizeof(record), "runtime.%u", slot);
    }
    snprintf(lock_name, sizeof(lock_name), "manager.%u.lock", slot);
    snprintf(gpu_lock_name, sizeof(gpu_lock_name), "gpu-%02x-%02x-%x.lock", gpu.bdf[0], gpu.bdf[1], gpu.bdf[2]);
    umask(077);
    signal(SIGTERM, on_signal);
    signal(SIGINT, on_signal);
    signal(SIGPIPE, SIG_IGN);
    setvbuf(stdout, NULL, _IOLBF, 0);
    if (!user || !geteuid() || !PATH_TO(support, user->pw_dir, "Library/Application Support") ||
        !PATH_TO(rt.appdir, support, "Venus vGPU") ||
        (mkdir(rt.appdir, 0700) && errno != EEXIST) || !owned_directory(rt.appdir) ||
        !PATH_TO(lock, rt.appdir, "manager.lock") ||
        !PATH_TO(slot_lock, rt.appdir, lock_name) ||
        !PATH_TO(gpu_lock, rt.appdir, gpu_lock_name) ||
        !PATH_TO(rt.pointer, rt.appdir, record)) {
        fputs("Cannot create the private Venus vGPU support directory.\n", stderr);
        return 1;
    }
    int fd = open(lock, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    int slot_fd = open(slot_lock, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    int gpu_fd = open(gpu_lock, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0 || slot_fd < 0 || gpu_fd < 0 || flock(fd, LOCK_SH | LOCK_NB) ||
        flock(slot_fd, LOCK_EX | LOCK_NB) || flock(gpu_fd, LOCK_EX | LOCK_NB)) {
        fputs("The Venus runtime slot or driver cache is in use.\n", stderr);
        return 1;
    }
    if (!mkdtemp(rt.dir) ||
        !PATH_TO(rt.console, rt.dir, "console.sock") ||
        !PATH_TO(rt.console_log, rt.dir, "guest.log") ||
        !PATH_TO(rt.qemu_log, rt.dir, "qemu.log") ||
        !PATH_TO(rt.doorbell, rt.dir, "doorbell.sock") ||
        !PATH_TO(rt.pm_socket, rt.dir, "venus-pm.sock")) {
        fputs("Cannot create the Venus vGPU runtime directory.\n", stderr);
        return 1;
    }
    unlink(rt.pointer);
    puts("Starting the Venus microVM…");
    bool ready = false;
    if (boot(&rt, &gpu, profile)) {
        for (int i = 0; i < 900 && !stopping &&
             !exited(&rt.qemu) && !exited(&rt.server); i++) {
            if (ready_socket(rt.pm_socket) && guest_ready(rt.console_log)) {
                ready = publish(&rt, &gpu);
                break;
            }
            usleep(100000);
        }
    }
    if (ready) {
        puts("Venus vGPU ready");
        while (!stopping && !exited(&rt.qemu) && !exited(&rt.server)) {
            usleep(250000);
        }
    }
    if (!stopping) {
        fprintf(stderr, "%s. See the matching guest and QEMU logs in %s.\n",
                ready ? "Venus microVM exited unexpectedly" : "Venus renderer did not become ready",
                rt.appdir);
    }
    clean_runtime(&rt);
    close(gpu_fd);
    close(slot_fd);
    close(fd);
    return stopping ? 0 : 1;
}
