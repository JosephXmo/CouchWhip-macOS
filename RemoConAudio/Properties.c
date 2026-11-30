#include "Device.h"
#include <string.h>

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

static bool isStream(AudioObjectID id) { return id == inputID || id == outputID; }

static OSStatus streams(Reply reply, AudioObjectPropertyScope scope) {
    const AudioObjectID ids[] = {inputID, outputID};
    if (scope == kAudioObjectPropertyScopeInput) return number(reply, inputID);
    if (scope == kAudioObjectPropertyScopeOutput) return number(reply, outputID);
    return emit(reply, ids, sizeof(ids));
}

static OSStatus property(AudioObjectID id, const AudioObjectPropertyAddress *address,
                         UInt32 qualifierSize, const void *qualifier, Reply reply) {
    if (id != pluginID && id != deviceID && !isStream(id)) return kAudioHardwareBadObjectError;
    if (!address || !reply.size) return kAudioHardwareIllegalOperationError;
    UInt32 key = address->mSelector, scope = address->mScope;
    bool scoped = id == deviceID && (scope == kAudioObjectPropertyScopeInput || scope == kAudioObjectPropertyScopeOutput);
    if ((scope != kAudioObjectPropertyScopeGlobal && !scoped) || address->mElement != kAudioObjectPropertyElementMain)
        return kAudioHardwareUnknownPropertyError;
    if (key == kAudioObjectPropertyOwnedObjects && qualifierSize) {
        if (!qualifier || qualifierSize % sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
        AudioClassID ownedClass = id == pluginID ? kAudioDeviceClassID : kAudioStreamClassID;
        const AudioClassID *filters = qualifier;
        bool matches = false;
        for (UInt32 i = 0; i < qualifierSize / sizeof(*filters); ++i) {
            if (filters[i] == ownedClass || filters[i] == kAudioObjectClassID) matches = true;
        }
        if (!matches) return emit(reply, NULL, 0);
    }
    if (scoped) {
        switch (key) {
            case kAudioDevicePropertyStreams:
            case kAudioObjectPropertyOwnedObjects: return streams(reply, scope);
            case kAudioObjectPropertyControlList: return emit(reply, NULL, 0);
            case kAudioDevicePropertyLatency: return number(reply, scope == kAudioObjectPropertyScopeInput ? loopbackDelay : 0);
            case kAudioDevicePropertySafetyOffset:
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice: return number(reply, 0);
            case kAudioDevicePropertyDeviceCanBeDefaultDevice: return number(reply, scope == kAudioObjectPropertyScopeInput);
            default: return kAudioHardwareUnknownPropertyError;
        }
    }
    switch (key) {
        case kAudioObjectPropertyBaseClass: return number(reply, kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            if (id == pluginID) return number(reply, kAudioPlugInClassID);
            return number(reply, id == deviceID ? kAudioDeviceClassID : kAudioStreamClassID);
        case kAudioObjectPropertyOwner:
            if (id == pluginID) return number(reply, kAudioObjectUnknown);
            return number(reply, id == deviceID ? pluginID : deviceID);
        case kAudioObjectPropertyName:
            if (isStream(id)) return string(reply, id == inputID ? CFSTR("Remote Microphone") : CFSTR("Remote PCM Feed"));
            return string(reply, CFSTR("RemoCon Microphone"));
        case kAudioObjectPropertyManufacturer: return string(reply, CFSTR("RemoCon"));
        case kAudioObjectPropertyOwnedObjects:
            if (id == pluginID) return number(reply, deviceID);
            if (id == deviceID) return streams(reply, scope);
            return emit(reply, NULL, 0);
    }
    if (id == pluginID) {
        switch (key) {
            case kAudioPlugInPropertyBundleID: return string(reply, CFSTR("xyz.arianet.RemoCon.Audio"));
            case kAudioPlugInPropertyResourceBundle: return string(reply, CFSTR(""));
            case kAudioPlugInPropertyDeviceList: return number(reply, deviceID);
            case kAudioPlugInPropertyBoxList:
            case kAudioPlugInPropertyClockDeviceList: return emit(reply, NULL, 0);
            case kAudioPlugInPropertyTranslateUIDToDevice: {
                AudioObjectID found = kAudioObjectUnknown;
                if (reply.data) {
                    if (qualifierSize != sizeof(CFStringRef) || !qualifier) return kAudioHardwareBadPropertySizeError;
                    CFStringRef uid = *(const CFStringRef *)qualifier;
                    if (uid && CFEqual(uid, CFSTR("xyz.arianet.RemoCon.Microphone"))) found = deviceID;
                }
                return number(reply, found);
            }
        }
    } else if (id == deviceID) {
        switch (key) {
            case kAudioDevicePropertyDeviceUID: return string(reply, CFSTR("xyz.arianet.RemoCon.Microphone"));
            case kAudioDevicePropertyModelUID: return string(reply, CFSTR("xyz.arianet.RemoCon.Loopback16K"));
            case kAudioDevicePropertyTransportType: return number(reply, kAudioDeviceTransportTypeVirtual);
            case kAudioDevicePropertyRelatedDevices: return number(reply, deviceID);
            case kAudioDevicePropertyClockDomain:
            case kAudioDevicePropertyIsHidden: return number(reply, 0);
            case kAudioDevicePropertyDeviceIsAlive: return number(reply, 1);
            case kAudioDevicePropertyDeviceIsRunning: return number(reply, runningClients != 0);
            case kAudioObjectPropertyControlList: return emit(reply, NULL, 0);
            case kAudioDevicePropertyStreams: return streams(reply, scope);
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
            case kAudioStreamPropertyIsActive: return number(reply, id == inputID ? inputActive : outputActive);
            case kAudioStreamPropertyDirection: return number(reply, id == inputID);
            case kAudioStreamPropertyStartingChannel: return number(reply, 1);
            case kAudioStreamPropertyLatency: return number(reply, 0);
            case kAudioStreamPropertyTerminalType: return number(reply, id == inputID ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeLine);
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
    UInt32 size;
    OSStatus status = propertySize(d, id, pid, address, 0, NULL, &size);
    if (status) return status;
    *settable = isStream(id) && address->mSelector == kAudioStreamPropertyIsActive;
    return 0;
}
OSStatus setProperty(Driver d, AudioObjectID id, pid_t pid, const AudioObjectPropertyAddress *address,
                     UInt32 qs, const void *q, UInt32 size, const void *data) {
    Boolean writable;
    OSStatus status = isSettable(d, id, pid, address, &writable);
    if (status) return status;
    if (!writable) return kAudioHardwareUnsupportedOperationError;
    if (!data || size != sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
    bool active = *(const UInt32 *)data != 0;
    bool old = atomic_exchange(id == inputID ? &inputActive : &outputActive, active);
    if (active != old) audioHost->PropertiesChanged(audioHost, id, 1, address);
    return 0;
}
