#pragma once
#include <CoreAudio/AudioServerPlugIn.h>
#include <stdatomic.h>

enum {
    pluginID = kAudioObjectPlugInObject,
    sampleRate = 16000, loopbackDelay = 2048, clockPeriod = 16384, ringSize = 32768,
    mixedRoute = 0, selectedRoute = 1, routeCount = 2
};
typedef AudioServerPlugInDriverRef Driver;

typedef struct {
    AudioObjectID microphone, inputStream, outputStream, gainControl, feeder;
    CFStringRef name, feederName, uid, feederUID;
    _Atomic UInt32 readers, writers;
    _Atomic bool inputActive, outputActive;
    _Atomic float gain;
    _Atomic unsigned long long *ring;
} AudioRoute;

extern AudioRoute routes[routeCount];
static inline AudioRoute *routeForObject(AudioObjectID id) {
    for (size_t i = 0; i < routeCount; ++i) {
        AudioRoute *route = &routes[i];
        if (id >= route->microphone && id <= route->feeder) return route;
    }
    return NULL;
}
static inline bool isDevice(const AudioRoute *route, AudioObjectID id) {
    return route && (id == route->microphone || id == route->feeder);
}
extern AudioServerPlugInHostRef audioHost;

Boolean hasProperty(Driver, AudioObjectID, pid_t, const AudioObjectPropertyAddress *);
OSStatus isSettable(Driver, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, Boolean *);
OSStatus propertySize(Driver, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32 *);
OSStatus getProperty(Driver, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, UInt32 *, void *);
OSStatus setProperty(Driver, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, const void *);
