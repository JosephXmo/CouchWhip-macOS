#pragma once
#include <CoreAudio/AudioServerPlugIn.h>
#include <stdatomic.h>

enum {
    pluginID = kAudioObjectPlugInObject, deviceID = 2, inputID = 3, outputID = 4,
    sampleRate = 16000, loopbackDelay = 2048, clockPeriod = 16384
};
typedef AudioServerPlugInDriverRef Driver;
extern _Atomic UInt32 runningClients;
extern _Atomic bool inputActive, outputActive;
extern AudioServerPlugInHostRef audioHost;

Boolean hasProperty(Driver, AudioObjectID, pid_t, const AudioObjectPropertyAddress *);
OSStatus isSettable(Driver, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, Boolean *);
OSStatus propertySize(Driver, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32 *);
OSStatus getProperty(Driver, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, UInt32 *, void *);
OSStatus setProperty(Driver, AudioObjectID, pid_t, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, const void *);
