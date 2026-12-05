#ifndef REVERSE_VENUS_WIRE_H
#define REVERSE_VENUS_WIRE_H

#include <stddef.h>
#include <stdint.h>

enum {
    RV_MAGIC = 0x36565652,
    RV_HELLO = 1,
    RV_SUBMIT,
    RV_READBACK,
    RV_CLOSE,
    RV_CONTROL,
    RV_STREAM,
    RV_WAIT_GPU,
    RV_CONTEXT_OPEN,
    RV_CONTEXT_CLOSE,
    RV_CONTEXT_COUNT = 16,
    /* IVSHMEM doorbells use 16-bit peer IDs. One ID is reserved for the VM. */
    RV_IVSHMEM_CLIENT_CAPACITY = UINT16_MAX - 1,
    RV_REPLY_RESOURCE = 1,
    RV_READBACK_RESOURCE = 2,
    RV_LIMIT = 1024 * 1024,
    RV_APERTURE_SIZE = 32 * 1024 * 1024,
    RV_DIRECTORY_SIZE = 16 * 1024,
    RV_DIRECTORY_WORDS = (RV_IVSHMEM_CLIENT_CAPACITY + 63) / 64,
    RV_RING_SIZE = 8,
    RV_GPU_WAIT_CAPABILITY = 0x57414954,
    RV_ORDERED_STREAM_CAPABILITY = 0x4f524452,
    RV_GPU_WAIT_SLOTS = 16,
    RV_GPU_WAIT_BYTES = 144,
    RV_COMMAND_LIMIT = 64 * 1024,
    RV_REPLY_LIMIT = 256 * 1024,
};

struct rv_request {
    uint32_t operation;
    uint32_t command_bytes;
    uint32_t reply_bytes;
    uint32_t context_id;
    uint64_t memory_id;
    uint64_t memory_size;
    uint64_t offset;
};

struct rv_submission {
    struct rv_request request;
    unsigned char command[RV_COMMAND_LIMIT];
};

struct rv_completion {
    int32_t status;
    uint32_t bytes;
    unsigned char reply[RV_REPLY_LIMIT];
};

struct rv_gpu_wait_slot {
    uint64_t requested;
    uint64_t completed;
    uint32_t context;
    int32_t status;
    unsigned char command[RV_GPU_WAIT_BYTES];
};

/* Tickets are one-based. A slot cannot be reused until the host retires its
 * completion. The only data on the notification channel after setup is a kick. */
struct rv_directory {
    uint32_t ready;
    uint32_t guest_peer;
    uint32_t gpu_wait_capability;
    uint32_t ordered_stream_capability;
    _Alignas(64) uint64_t active[RV_DIRECTORY_WORDS];
};

struct rv_aperture {
    uint32_t client_peer;
    int32_t client_status;
    uint64_t client_epoch;
    uint64_t accepted_epoch;
    _Alignas(64) uint64_t submitted;
    _Alignas(64) uint64_t completed;
    _Alignas(64) struct rv_submission requests[RV_RING_SIZE];
    _Alignas(64) struct rv_completion replies[RV_RING_SIZE];
    struct rv_gpu_wait_slot gpu_waits[RV_GPU_WAIT_SLOTS];
};

static inline uint32_t rv_lane_count(uint64_t size)
{
    if (size < RV_DIRECTORY_SIZE || (size & (size - 1)))
        return 0;
    const uint64_t lanes = (size - RV_DIRECTORY_SIZE) / RV_APERTURE_SIZE;
    return lanes > RV_IVSHMEM_CLIENT_CAPACITY ? RV_IVSHMEM_CLIENT_CAPACITY : (uint32_t)lanes;
}

static inline uint64_t rv_lane_offset(uint32_t lane)
{
    return RV_DIRECTORY_SIZE + (uint64_t)lane * RV_APERTURE_SIZE;
}

/* Virglrenderer resource handles are global to the guest renderer. */
#define RV_VRAM_ID_FIRST UINT32_C(0x40000000)
#define RV_SHMEM_ID_FIRST UINT32_C(0x80000000)

static inline uint32_t rv_lane_id_stride(uint32_t clients)
{
    return RV_VRAM_ID_FIRST / clients;
}

static inline uint32_t rv_lane_id_base(uint32_t first, uint32_t lane, uint32_t clients)
{
    return first + lane * rv_lane_id_stride(clients);
}

static inline int rv_lane_owns_id(uint32_t first, uint32_t lane, uint32_t clients, uint64_t id)
{
    const uint32_t base = rv_lane_id_base(first, lane, clients);
    return id >= base && id - base < rv_lane_id_stride(clients);
}

static inline size_t rv_slot(uint64_t sequence)
{
    return (sequence - 1) % RV_RING_SIZE;
}

_Static_assert(sizeof(struct rv_directory) <= RV_DIRECTORY_SIZE, "client directory capacity");
_Static_assert(sizeof(struct rv_request) == 40, "wire request layout");
_Static_assert(offsetof(struct rv_aperture, requests) == 192, "wire aperture layout");
_Static_assert((sizeof(struct rv_aperture) + 4095) / 4096 ==
               (offsetof(struct rv_aperture, gpu_waits) + 4095) / 4096,
               "fence slots must fit before the existing lease area");
_Static_assert(sizeof(struct rv_aperture) <= RV_APERTURE_SIZE, "wire aperture capacity");
_Static_assert(__atomic_always_lock_free(sizeof(uint64_t), 0), "shared index must be lock free");

#endif
