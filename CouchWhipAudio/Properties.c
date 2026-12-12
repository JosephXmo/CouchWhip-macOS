#include "Device.h"
#include <string.h>
#include <math.h>

static AudioStreamBasicDescription format(void) {
    return (AudioStreamBasicDescription){
        .mSampleRate = sampleRate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked, .mBytesPerPacket = sizeof(float),
        .mFramesPerPacket = 1, .mBytesPerFrame = sizeof(float), .mChannelsPerFrame = 1, .mBitsPerChannel = 32
    };
}

typedef struct { void *data; UInt32 capacity; UInt32 *size; } Reply;

static OSStatus emit(Reply reply, const void *value, UInt32 size) {
    *reply.size = size;
    if (reply.data && size) {
        if (reply.capacity < size) return kAudioHardwareBadPropertySizeError;
        memcpy(reply.data, value, size);
    }
    return 0;
}

static OSStatus number(Reply reply, UInt32 value) { return emit(reply, &value, sizeof(value)); }
static OSStatus string(Reply reply, CFStringRef value) {
    OSStatus status = emit(reply, &value, sizeof(value));
    if (!status && reply.data) CFRetain(value);
    return status;
}

static bool matchesClass(AudioClassID objectClass, const AudioClassID *classes, UInt32 count) {
    if (!count) return true;
    for (UInt32 i = 0; i < count; ++i) {
        if (classes[i] == objectClass || classes[i] == kAudioObjectClassID) return true;
        if (objectClass == kAudioVolumeControlClassID &&
            (classes[i] == kAudioControlClassID || classes[i] == kAudioLevelControlClassID)) return true;
    }
    return false;
}

static OSStatus devices(Reply reply) {
    AudioObjectID ids[2 * routeCount];
    for (size_t i = 0; i < routeCount; ++i) {
        ids[2 * i] = routes[i].microphone;
        ids[2 * i + 1] = routes[i].feeder;
    }
    return emit(reply, ids, sizeof(ids));
}

static OSStatus ownedObjects(Reply reply, AudioObjectID id, const AudioRoute *route,
                             AudioObjectPropertyScope scope, UInt32 qs, const void *q) {
    if ((qs && !q) || qs % sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
    UInt32 classes = qs / sizeof(AudioClassID);
    if (id == pluginID && matchesClass(kAudioDeviceClassID, q, classes)) return devices(reply);
    AudioObjectID children[2];
    UInt32 count = 0;
    if (route && id == route->microphone && scope != kAudioObjectPropertyScopeOutput) {
        if (matchesClass(kAudioStreamClassID, q, classes)) children[count++] = route->inputStream;
        if (matchesClass(kAudioVolumeControlClassID, q, classes)) children[count++] = route->gainControl;
    }
    if (route && id == route->feeder && scope != kAudioObjectPropertyScopeInput &&
        matchesClass(kAudioStreamClassID, q, classes)) children[count++] = route->outputStream;
    return emit(reply, children, count * sizeof(AudioObjectID));
}

static OSStatus property(AudioObjectID id, const AudioObjectPropertyAddress *address,
                         UInt32 qualifierSize, const void *qualifier, Reply reply) {
    const AudioRoute *route = routeForObject(id);
    if (id != pluginID && !route) return kAudioHardwareBadObjectError;
    if (!address || !reply.size) return kAudioHardwareIllegalOperationError;
    UInt32 key = address->mSelector, scope = address->mScope;
    bool directionalScope = scope == kAudioObjectPropertyScopeInput || scope == kAudioObjectPropertyScopeOutput;
    if ((scope != kAudioObjectPropertyScopeGlobal && !(directionalScope && isDevice(route, id))) ||
        address->mElement != kAudioObjectPropertyElementMain) return kAudioHardwareUnknownPropertyError;
    if (key == kAudioObjectPropertyOwnedObjects) return ownedObjects(reply, id, route, scope, qualifierSize, qualifier);

    if (id == pluginID) {
        switch (key) {
            case kAudioObjectPropertyClass: return number(reply, kAudioPlugInClassID);
            case kAudioObjectPropertyBaseClass: return number(reply, kAudioObjectClassID);
            case kAudioObjectPropertyOwner: return number(reply, kAudioObjectUnknown);
            case kAudioObjectPropertyName: return string(reply, CFSTR("CouchWhip Audio"));
            case kAudioObjectPropertyManufacturer: return string(reply, CFSTR("CouchWhip"));
            case kAudioPlugInPropertyBundleID: return string(reply, CFSTR("xyz.arianet.CouchWhip.Audio"));
            case kAudioPlugInPropertyResourceBundle: return string(reply, CFSTR(""));
            case kAudioPlugInPropertyDeviceList: return devices(reply);
            case kAudioPlugInPropertyBoxList:
            case kAudioPlugInPropertyClockDeviceList: return emit(reply, NULL, 0);
            case kAudioPlugInPropertyTranslateUIDToDevice: {
                AudioObjectID found = kAudioObjectUnknown;
                if (reply.data) {
                    if (!qualifier || qualifierSize != sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                    CFStringRef uid = *(const CFStringRef *)qualifier;
                    for (size_t i = 0; uid && i < routeCount; ++i) {
                        if (CFEqual(uid, routes[i].uid)) found = routes[i].microphone;
                        if (CFEqual(uid, routes[i].feederUID)) found = routes[i].feeder;
                    }
                }
                return number(reply, found);
            }
            default: return kAudioHardwareUnknownPropertyError;
        }
    }
    if (id == route->gainControl) {
        Float32 value = atomic_load_explicit(&route->gain, memory_order_relaxed);
        switch (key) {
            case kAudioObjectPropertyClass: return number(reply, kAudioVolumeControlClassID);
            case kAudioObjectPropertyBaseClass: return number(reply, kAudioLevelControlClassID);
            case kAudioObjectPropertyOwner: return number(reply, route->microphone);
            case kAudioObjectPropertyName: return string(reply, CFSTR("Input Volume"));
            case kAudioControlPropertyScope: return number(reply, kAudioObjectPropertyScopeInput);
            case kAudioControlPropertyElement: return number(reply, kAudioObjectPropertyElementMain);
            case kAudioLevelControlPropertyScalarValue: break;
            case kAudioLevelControlPropertyDecibelRange: {
                AudioValueRange range = {-96, 0};
                return emit(reply, &range, sizeof(range));
            }
            case kAudioLevelControlPropertyDecibelValue: value = fmaxf(-96, 20 * log10f(value)); break;
            case kAudioLevelControlPropertyConvertScalarToDecibels:
            case kAudioLevelControlPropertyConvertDecibelsToScalar:
                if (reply.data) {
                    if (reply.capacity < sizeof(value)) return kAudioHardwareBadPropertySizeError;
                    value = *(Float32 *)reply.data;
                    value = key == kAudioLevelControlPropertyConvertScalarToDecibels ?
                        fmaxf(-96, 20 * log10f(fminf(1, fmaxf(0, value)))) :
                        (value <= -96 ? 0 : powf(10, fminf(0, value)/20));
                }
                break;
            default: return kAudioHardwareUnknownPropertyError;
        }
        return emit(reply, &value, sizeof(value));
    }
    if (isDevice(route, id)) {
        const bool microphone = id == route->microphone;
        const bool input = microphone && scope != kAudioObjectPropertyScopeOutput;
        const bool output = !microphone && scope != kAudioObjectPropertyScopeInput;
        switch (key) {
            case kAudioDevicePropertyStreams:
                if (input) return number(reply, route->inputStream);
                if (output) return number(reply, route->outputStream);
                return emit(reply, NULL, 0);
            case kAudioObjectPropertyControlList: return input ? number(reply, route->gainControl) : emit(reply, NULL, 0);
            case kAudioDevicePropertyLatency: return number(reply, input ? loopbackDelay : 0);
            case kAudioDevicePropertySafetyOffset:
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: return number(reply, 0);
            case kAudioDevicePropertyDeviceCanBeDefaultDevice: return number(reply, input);
        }
        if (directionalScope) return kAudioHardwareUnknownPropertyError;
        switch (key) {
            case kAudioObjectPropertyClass: return number(reply, kAudioDeviceClassID);
            case kAudioObjectPropertyBaseClass: return number(reply, kAudioObjectClassID);
            case kAudioObjectPropertyOwner: return number(reply, pluginID);
            case kAudioObjectPropertyName: return string(reply, microphone ? route->name : route->feederName);
            case kAudioObjectPropertyManufacturer: return string(reply, CFSTR("CouchWhip"));
            case kAudioDevicePropertyDeviceUID: return string(reply, microphone ? route->uid : route->feederUID);
            case kAudioDevicePropertyModelUID: return string(reply, CFSTR("xyz.arianet.CouchWhip.Loopback16K"));
            case kAudioDevicePropertyTransportType: return number(reply, kAudioDeviceTransportTypeVirtual);
            case kAudioDevicePropertyRelatedDevices: {
                AudioObjectID pair[] = {route->microphone, route->feeder};
                return emit(reply, pair, sizeof(pair));
            }
            case kAudioDevicePropertyClockDomain: return number(reply, 0x43574155);
            case kAudioDevicePropertyIsHidden: return number(reply, !microphone);
            case kAudioDevicePropertyDeviceIsAlive: return number(reply, 1);
            case kAudioDevicePropertyDeviceIsRunning: return number(reply, microphone ? route->readers != 0 : route->writers != 0);
            case kAudioDevicePropertyZeroTimeStampPeriod: return number(reply, clockPeriod);
            case kAudioDevicePropertyNominalSampleRate: {
                Float64 rate = sampleRate;
                return emit(reply, &rate, sizeof(rate));
            }
            case kAudioDevicePropertyAvailableNominalSampleRates: {
                AudioValueRange range = {sampleRate, sampleRate};
                return emit(reply, &range, sizeof(range));
            }
        }
    } else {
        switch (key) {
            case kAudioObjectPropertyClass: return number(reply, kAudioStreamClassID);
            case kAudioObjectPropertyBaseClass: return number(reply, kAudioObjectClassID);
            case kAudioObjectPropertyOwner: return number(reply, id == route->inputStream ? route->microphone : route->feeder);
            case kAudioObjectPropertyName: return string(reply, id == route->inputStream ? route->name : route->feederName);
            case kAudioObjectPropertyManufacturer: return string(reply, CFSTR("CouchWhip"));
            case kAudioStreamPropertyIsActive: return number(reply, id == route->inputStream ? route->inputActive : route->outputActive);
            case kAudioStreamPropertyDirection: return number(reply, id == route->inputStream);
            case kAudioStreamPropertyStartingChannel: return number(reply, 1);
            case kAudioStreamPropertyLatency: return number(reply, 0);
            case kAudioStreamPropertyTerminalType: return number(reply, id == route->inputStream ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeLine);
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat: {
                AudioStreamBasicDescription asbd = format();
                return emit(reply, &asbd, sizeof(asbd));
            }
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats: {
                AudioStreamRangedDescription range = {format(), {sampleRate, sampleRate}};
                return emit(reply, &range, sizeof(range));
            }
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

OSStatus propertySize(Driver driver, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *address,
                      UInt32 qs, const void *q, UInt32 *size) {
    return property(id, address, qs, q, (Reply){NULL, 0, size});
}
Boolean hasProperty(Driver d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *address) {
    UInt32 size;
    return propertySize(d, id, pid, address, 0, NULL, &size) == 0;
}
OSStatus getProperty(Driver d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *address,
                     UInt32 qs, const void *q, UInt32 capacity, UInt32 *size, void *data) {
    return property(id, address, qs, q, (Reply){data, capacity, size});
}
OSStatus isSettable(Driver d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *address, Boolean *settable) {
    if (!settable) return kAudioHardwareIllegalOperationError;
    UInt32 size;
    OSStatus status = propertySize(d, id, pid, address, 0, NULL, &size);
    if (status) return status;
    const AudioRoute *route = routeForObject(id);
    *settable = false;
    if (route && id == route->gainControl)
        *settable = address->mSelector == kAudioLevelControlPropertyScalarValue ||
                    address->mSelector == kAudioLevelControlPropertyDecibelValue;
    else if (route && (id == route->inputStream || id == route->outputStream))
        *settable = address->mSelector == kAudioStreamPropertyIsActive;
    return 0;
}
OSStatus setProperty(Driver d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *address,
                     UInt32 qs, const void *q, UInt32 size, const void *data) {
    Boolean writable;
    OSStatus status = isSettable(d, id, pid, address, &writable);
    if (status) return status;
    if (!writable) return kAudioHardwareUnsupportedOperationError;
    if (!data || size != sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
    AudioRoute *route = routeForObject(id);
    if (id == route->gainControl) {
        Float32 value = *(const Float32 *)data;
        if (!isfinite(value)) return kAudioHardwareIllegalOperationError;
        if (address->mSelector == kAudioLevelControlPropertyDecibelValue) {
            value = value <= -96 ? 0 : powf(10, fminf(0, value)/20);
        }
        value = fmaxf(0, fminf(1, value));
        if (atomic_exchange(&route->gain, value) != value && audioHost && audioHost->PropertiesChanged) {
            AudioObjectPropertyAddress changed[] = {
                { kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
                { kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain }
            };
            audioHost->PropertiesChanged(audioHost, route->gainControl, 2, changed);
        }
        return 0;
    }
    bool active = *(const UInt32 *)data != 0;
    bool old = atomic_exchange(id == route->inputStream ? &route->inputActive : &route->outputActive, active);
    if (active != old && audioHost && audioHost->PropertiesChanged) audioHost->PropertiesChanged(audioHost, id, 1, address);
    return 0;
}
