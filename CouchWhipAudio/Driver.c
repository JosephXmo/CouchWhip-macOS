#include "Device.h"
#include <mach/mach_time.h>
#include <math.h>
#include <pthread.h>
#include <string.h>

static _Atomic unsigned long long sampleRings[routeCount][ringSize];

// Each route owns a ring and its own volume. Mixed keeps the original object IDs and UIDs.
AudioRoute routes[routeCount] = {
    [mixedRoute] = {
        .microphone = 2, .inputStream = 3, .outputStream = 4, .gainControl = 5, .feeder = 6,
        .name = CFSTR("CW - Mixed Voice"), .feederName = CFSTR("CW Agent Feed - Mixed"),
        .uid = CFSTR("xyz.arianet.CouchWhip.Microphone"), .feederUID = CFSTR("xyz.arianet.CouchWhip.AgentFeed"),
        .inputActive = true, .outputActive = true, .gain = 1.0f, .ring = sampleRings[mixedRoute]
    },
    [selectedRoute] = {
        .microphone = 7, .inputStream = 8, .outputStream = 9, .gainControl = 10, .feeder = 11,
        .name = CFSTR("CW - Selected Voice"), .feederName = CFSTR("CW Agent Feed - Selected"),
        .uid = CFSTR("xyz.arianet.CouchWhip.SelectedVoice"), .feederUID = CFSTR("xyz.arianet.CouchWhip.SelectedVoice.AgentFeed"),
        .inputActive = true, .outputActive = true, .gain = 1.0f, .ring = sampleRings[selectedRoute]
    }
};
AudioServerPlugInHostRef audioHost;

static pthread_mutex_t lifecycle = PTHREAD_MUTEX_INITIALIZER;
// A shared, monotonically advancing clock lets independently started readers and writers
// address the same sample instant. Restarting one route only clears that route's ring.
static uint64_t anchor;
static double ticksPerFrame;

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "Audio callbacks need lock-free 64-bit atomics");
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
void *CouchWhipAudioFactory(CFAllocatorRef allocator, CFUUIDRef type) {
    if (!CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    addRef(&interface);
    return &interface;
}

static OSStatus initialize(Driver driver, AudioServerPlugInHostRef host) {
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    ticksPerFrame = 1e9 * timebase.denom / timebase.numer / (double)sampleRate;
    anchor = mach_absolute_time();
    audioHost = host;
    return 0;
}

static OSStatus createDevice(Driver d, CFDictionaryRef props, const AudioServerPlugInClientInfo *client, AudioObjectID *out) {
    return kAudioHardwareUnsupportedOperationError;
}
static OSStatus destroyDevice(Driver d, AudioObjectID id) { return kAudioHardwareUnsupportedOperationError; }
static OSStatus deviceClient(Driver d, AudioObjectID id, const AudioServerPlugInClientInfo *client) {
    return isDevice(routeForObject(id), id) ? 0 : kAudioHardwareBadObjectError;
}
static OSStatus configure(Driver d, AudioObjectID id, UInt64 action, void *info) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus startIO(Driver d, AudioObjectID id, UInt32 client) {
    AudioRoute *route = routeForObject(id);
    if (!isDevice(route, id)) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&lifecycle);
    if (!route->readers && !route->writers) {
        for (unsigned i = 0; i < ringSize; ++i) atomic_store_explicit(&route->ring[i], 0, memory_order_relaxed);
    }
    if (id == route->feeder) ++route->writers;
    else ++route->readers;
    pthread_mutex_unlock(&lifecycle);
    return 0;
}

static OSStatus stopIO(Driver d, AudioObjectID id, UInt32 client) {
    AudioRoute *route = routeForObject(id);
    if (!isDevice(route, id)) return kAudioHardwareBadObjectError;
    pthread_mutex_lock(&lifecycle);
    OSStatus status = 0;
    _Atomic UInt32 *clients = id == route->feeder ? &route->writers : &route->readers;
    if (*clients) --*clients;
    else status = kAudioHardwareIllegalOperationError;
    pthread_mutex_unlock(&lifecycle);
    return status;
}

static OSStatus zeroTime(Driver d, AudioObjectID id, UInt32 client, Float64 *sample, UInt64 *host, UInt64 *seed) {
    AudioRoute *route = routeForObject(id);
    if (!isDevice(route, id)) return kAudioHardwareBadObjectError;
    if (!sample || !host || !seed) return kAudioHardwareIllegalOperationError;
    uint64_t origin = anchor;
    uint64_t periods = (mach_absolute_time() - origin) / (ticksPerFrame * (double)clockPeriod);
    *sample = (double)periods * (double)clockPeriod;
    *host = origin + (uint64_t)(*sample * ticksPerFrame);
    *seed = 1;
    return 0;
}

static OSStatus willDo(Driver d, AudioObjectID id, UInt32 client, UInt32 op, Boolean *will, Boolean *inPlace) {
    AudioRoute *route = routeForObject(id);
    if (!isDevice(route, id)) return kAudioHardwareBadObjectError;
    if (!will || !inPlace) return kAudioHardwareIllegalOperationError;
    *will = (id == route->microphone && op == kAudioServerPlugInIOOperationReadInput) ||
            (id == route->feeder && op == kAudioServerPlugInIOOperationWriteMix);
    *inPlace = true;
    return 0;
}

static OSStatus boundary(Driver d, AudioObjectID id, UInt32 client, UInt32 op, UInt32 frames,
                         const AudioServerPlugInIOCycleInfo *cycle) {
    return isDevice(routeForObject(id), id) ? 0 : kAudioHardwareBadObjectError;
}

static OSStatus processIO(Driver d, AudioObjectID id, AudioObjectID stream, UInt32 client,
                          UInt32 op, UInt32 frames, const AudioServerPlugInIOCycleInfo *cycle,
                          void *buffer, void *secondary) {
    AudioRoute *route = routeForObject(id);
    if (!isDevice(route, id)) return kAudioHardwareBadObjectError;
    if (!buffer || !cycle) return kAudioHardwareIllegalOperationError;
    const AudioTimeStamp *time = op == kAudioServerPlugInIOOperationWriteMix ? &cycle->mOutputTime : &cycle->mInputTime;
    // During reconfiguration a callback may lack a sample clock. Only convert
    // a representable instant; reserve room for the loopback delay and block.
    if (!(time->mFlags & kAudioTimeStampSampleTimeValid) || !isfinite(time->mSampleTime) ||
        time->mSampleTime <= -0x1p63 || time->mSampleTime >= 0x1p63)
        return kAudioHardwareIllegalOperationError;
    int64_t first = (int64_t)time->mSampleTime;
    if (first < INT64_MIN + loopbackDelay || first > INT64_MAX - frames) return kAudioHardwareIllegalOperationError;
    float *samples = buffer;
    if (id == route->feeder && op == kAudioServerPlugInIOOperationWriteMix && stream == route->outputStream) {
        bool active = route->outputActive;
        for (UInt32 i = 0; i < frames; ++i) {
            int64_t frame = first + i;
            if (frame < 0) continue;
            float value = active ? samples[i] : 0;
            uint32_t bits;
            memcpy(&bits, &value, sizeof(bits));
            uint64_t generation = (uint64_t)frame / ringSize + 1;
            uint64_t word = (generation << 32) | bits;
            atomic_store_explicit(&route->ring[frame % ringSize], word, memory_order_relaxed);
        }
    } else if (id == route->microphone && op == kAudioServerPlugInIOOperationReadInput && stream == route->inputStream) {
        first -= loopbackDelay;
        bool active = route->inputActive;
        float gain = atomic_load_explicit(&route->gain, memory_order_relaxed);
        for (UInt32 i = 0; i < frames; ++i) {
            int64_t frame = first + i;
            samples[i] = 0;
            if (frame < 0 || !active) continue;
            uint64_t word = atomic_load_explicit(&route->ring[frame % ringSize], memory_order_relaxed);
            if ((word >> 32) == (uint64_t)frame / ringSize + 1) {
                uint32_t bits = (uint32_t)word;
                memcpy(&samples[i], &bits, sizeof(bits));
                samples[i] *= gain;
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
