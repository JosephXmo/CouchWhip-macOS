#include "Device.h"
#include <mach/mach_time.h>
#include <pthread.h>
#include <string.h>

_Atomic UInt32 runningClients;
_Atomic bool inputActive = true, outputActive = true;
AudioServerPlugInHostRef audioHost;

static pthread_mutex_t lifecycle = PTHREAD_MUTEX_INITIALIZER;
static _Atomic uint64_t anchor, clockSeed;
static double ticksPerFrame;
enum { ringSize = 32768 };

// A ring generation and one Float32 bit pattern fit in a lock-free word. A stale slot
// reads as silence, and any number of clients may read the same timeline.
_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "Audio callbacks need lock-free 64-bit atomics");
static _Atomic unsigned long long ring[ringSize];
static _Atomic UInt32 references = 1;
static AudioServerPlugInDriverInterface callbacks;
static AudioServerPlugInDriverInterface *interface = &callbacks;

static ULONG addRef(void *driver) { return atomic_fetch_add(&references, 1) + 1; }
static ULONG releaseRef(void *driver) { return atomic_fetch_sub(&references, 1) - 1; }

static HRESULT query(void *driver, REFIID iid, LPVOID *out) {
    if (!out) return E_POINTER;
    *out = NULL;
    CFUUIDRef uuid = CFUUIDCreateFromUUIDBytes(NULL, iid);
    bool supported = CFEqual(uuid, IUnknownUUID) || CFEqual(uuid, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(uuid);
    if (!supported) return E_NOINTERFACE;
    addRef(driver);
    *out = &interface;
    return S_OK;
}

__attribute__((visibility("default")))
void *RemoConAudioFactory(CFAllocatorRef allocator, CFUUIDRef type) {
    if (!CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    addRef(&interface);
    return &interface;
}

static OSStatus initialize(Driver driver, AudioServerPlugInHostRef host) {
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    ticksPerFrame = 1e9 * timebase.denom / timebase.numer / (double)sampleRate;
    audioHost = host;
    return 0;
}

static OSStatus createDevice(Driver d, CFDictionaryRef props, const AudioServerPlugInClientInfo *client, AudioObjectID *out) {
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus destroyDevice(Driver d, AudioObjectID id) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus deviceClient(Driver d, AudioObjectID id, const AudioServerPlugInClientInfo *client) {
    return id == deviceID ? 0 : kAudioHardwareBadObjectError;
}
static OSStatus configure(Driver d, AudioObjectID id, UInt64 action, void *info) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus startIO(Driver d, AudioObjectID id, UInt32 client) {
    if (id != deviceID) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&lifecycle);
    if (!runningClients) {
        for (unsigned i = 0; i < ringSize; ++i) atomic_store_explicit(&ring[i], 0, memory_order_relaxed);
        anchor = mach_absolute_time();
        ++clockSeed;
    }
    ++runningClients;
    pthread_mutex_unlock(&lifecycle);
    return 0;
}

static OSStatus stopIO(Driver d, AudioObjectID id, UInt32 client) {
    if (id != deviceID) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&lifecycle);
    OSStatus status = 0;
    if (runningClients) --runningClients;
    else status = kAudioHardwareIllegalOperationError;
    pthread_mutex_unlock(&lifecycle);
    return status;
}

static OSStatus zeroTime(Driver d, AudioObjectID id, UInt32 client, Float64 *sample, UInt64 *host, UInt64 *seed) {
    if (id != deviceID) return kAudioHardwareBadObjectError;
    uint64_t origin = anchor;
    uint64_t periods = (mach_absolute_time() - origin) / (ticksPerFrame * (double)clockPeriod);
    *sample = (double)periods * (double)clockPeriod;
    *host = origin + (uint64_t)(*sample * ticksPerFrame);
    *seed = clockSeed;
    return 0;
}

static OSStatus willDo(Driver d, AudioObjectID id, UInt32 client, UInt32 op, Boolean *will, Boolean *inPlace) {
    if (id != deviceID) return kAudioHardwareBadObjectError;
    *will = op == kAudioServerPlugInIOOperationReadInput || op == kAudioServerPlugInIOOperationWriteMix;
    *inPlace = true;
    return 0;
}

static OSStatus boundary(Driver d, AudioObjectID id, UInt32 client, UInt32 op, UInt32 frames,
                         const AudioServerPlugInIOCycleInfo *cycle) {
    return id == deviceID ? 0 : kAudioHardwareBadObjectError;
}

static OSStatus processIO(Driver d, AudioObjectID id, AudioObjectID stream, UInt32 client,
                          UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle,
                          void *buffer, void *secondary) {
    if (id != deviceID) return kAudioHardwareBadObjectError;
    if (!buffer || !cycle) return kAudioHardwareIllegalOperationError;
    float *samples = buffer;
    if (op == kAudioServerPlugInIOOperationWriteMix && stream == outputID) {
        int64_t first = (int64_t)cycle->mOutputTime.mSampleTime;
        bool active = outputActive;
        for (UInt32 i = 0; i < frames; ++i) {
            int64_t frame = first + i;
            if (frame < 0) continue;
            float value = active ? samples[i] : 0;
            uint32_t bits;
            memcpy(&bits, &value, sizeof(bits));
            uint64_t generation = (uint64_t)frame / ringSize + 1;
            uint64_t word = (generation << 32) | bits;
            atomic_store_explicit(&ring[frame % ringSize], word, memory_order_relaxed);
        }
    } else if (op == kAudioServerPlugInIOOperationReadInput && stream == inputID) {
        int64_t first = (int64_t)cycle->mInputTime.mSampleTime - loopbackDelay;
        bool active = inputActive;
        for (UInt32 i = 0; i < frames; ++i) {
            int64_t frame = first + i;
            samples[i] = 0;
            if (frame < 0 || !active) continue;
            uint64_t word = atomic_load_explicit(&ring[frame % ringSize], memory_order_relaxed);
            if ((word >> 32) == (uint64_t)frame / ringSize + 1) {
                uint32_t bits = (uint32_t)word;
                memcpy(&samples[i], &bits, sizeof(bits));
            }
        }
    } else {
        return kAudioHardwareUnsupportedOperationError;
    }
    return 0;
}

static AudioServerPlugInDriverInterface callbacks = {
    .QueryInterface = query, .AddRef = addRef, .Release = releaseRef, .Initialize = initialize,
    .CreateDevice = createDevice, .DestroyDevice = destroyDevice,
    .AddDeviceClient = deviceClient, .RemoveDeviceClient = deviceClient,
    .PerformDeviceConfigurationChange = configure, .AbortDeviceConfigurationChange = configure,
    .HasProperty = hasProperty, .IsPropertySettable = isSettable, .GetPropertyDataSize = propertySize,
    .GetPropertyData = getProperty, .SetPropertyData = setProperty,
    .StartIO = startIO, .StopIO = stopIO, .GetZeroTimeStamp = zeroTime, .WillDoIOOperation = willDo,
    .BeginIOOperation = boundary, .DoIOOperation = processIO, .EndIOOperation = boundary
};
