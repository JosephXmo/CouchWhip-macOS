// Independent CFPlugIn host. Run with the absolute path to the built .driver.
#include <CoreAudio/AudioServerPlugIn.h>
#include <math.h>
#ifdef NDEBUG
#error "Build this test with assertions enabled"
#endif
#include <assert.h>
#include <stdio.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

static AudioServerPlugInDriverRef driver;
static AudioServerPlugInHostInterface host;

static void property(AudioObjectID id, UInt32 key, UInt32 scope, UInt32 size, void *out) {
    AudioObjectPropertyAddress address = {key, scope, kAudioObjectPropertyElementMain};
    UInt32 returned = 0;
    assert((*driver)->HasProperty(driver, id, 0, &address));
    assert(!(*driver)->GetPropertyDataSize(driver, id, 0, &address, 0, NULL, &returned) && returned == size);
    assert(!(*driver)->GetPropertyData(driver, id, 0, &address, 0, NULL, size, &returned, out) && returned == size);
}

static void transfer(AudioObjectID device, AudioObjectID stream, UInt32 op, UInt32 client,
                     int64_t time, float *samples, UInt32 count) {
    AudioServerPlugInIOCycleInfo cycle = {0};
    cycle.mInputTime.mSampleTime = cycle.mOutputTime.mSampleTime = (Float64)time;
    cycle.mInputTime.mFlags = cycle.mOutputTime.mFlags = kAudioTimeStampSampleTimeValid;
    Boolean will, inPlace;
    assert(!(*driver)->WillDoIOOperation(driver, device, client, op, &will, &inPlace) && will && inPlace);
    assert(!(*driver)->BeginIOOperation(driver, device, client, op, count, &cycle));
    assert(!(*driver)->DoIOOperation(driver, device, stream, client, op, count, &cycle, samples, NULL));
    assert(!(*driver)->EndIOOperation(driver, device, client, op, count, &cycle));
}

enum { frameCount = 1600 };
typedef struct {
    AudioObjectID mic, feed, inputStream, outputStream, volume;
    UInt32 delay;
    float sent[frameCount];
} Route;

static AudioObjectID translate(CFStringRef uid) {
    AudioObjectPropertyAddress address = {kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, 0};
    UInt32 returned = 0;
    AudioObjectID result = 0;
    assert(!(*driver)->GetPropertyData(driver, kAudioObjectPlugInObject, 0, &address, sizeof(uid), &uid,
                                      sizeof(result), &returned, &result) && returned == sizeof(result));
    return result;
}

static void inspectRoute(Route *route, CFStringRef name, CFStringRef uid, CFStringRef feederUID) {
    route->mic = translate(uid);
    route->feed = translate(feederUID);
    assert(route->mic && route->feed && route->mic != route->feed);
    UInt32 hidden;
    property(route->mic, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal, sizeof(hidden), &hidden);
    assert(hidden == 0);
    property(route->feed, kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal, sizeof(hidden), &hidden);
    assert(hidden == 1);
    CFStringRef display;
    property(route->mic, kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, sizeof(display), &display);
    assert(CFEqual(display, name));
    CFRelease(display);
    // Empty opposite scopes and exactly one stream in each supported direction.
    property(route->mic, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, 0, NULL);
    property(route->feed, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, 0, NULL);
    property(route->mic, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, sizeof(route->inputStream), &route->inputStream);
    property(route->feed, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, sizeof(route->outputStream), &route->outputStream);
    property(route->mic, kAudioObjectPropertyControlList, kAudioObjectPropertyScopeInput, sizeof(route->volume), &route->volume);
    property(route->feed, kAudioObjectPropertyControlList, kAudioObjectPropertyScopeGlobal, 0, NULL);
    property(route->mic, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput, sizeof(route->delay), &route->delay);
    assert(route->delay == 2048);
    AudioObjectID children[2];
    property(route->mic, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeInput, sizeof(children), children);
    assert(children[0] == route->inputStream && children[1] == route->volume);
    AudioClassID cls = kAudioControlClassID;
    AudioObjectPropertyAddress owned = {kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, 0};
    UInt32 returned = 0;
    AudioObjectID filtered;
    assert(!(*driver)->GetPropertyData(driver, route->mic, 0, &owned, sizeof(cls), &cls,
                                      sizeof(filtered), &returned, &filtered));
    assert(returned == sizeof(filtered) && filtered == route->volume);
    AudioStreamBasicDescription format;
    const AudioObjectID streams[] = {route->inputStream, route->outputStream};
    for (size_t i = 0; i < 2; ++i) {
        property(streams[i], kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, sizeof(format), &format);
        assert(format.mSampleRate == 16000 && format.mChannelsPerFrame == 1 && format.mFormatID == kAudioFormatLinearPCM);
        assert(format.mFormatFlags == kAudioFormatFlagsNativeFloatPacked && format.mBytesPerFrame == 4);
    }
}

// Write and read across the end of each ring using different IO buffer sizes.
static const int64_t first = 32768 - 400;
static void *writeSignal(void *arg) {
    Route *route = arg;
    for (int i = 0; i < frameCount; i += 160)
        transfer(route->feed, route->outputStream, kAudioServerPlugInIOOperationWriteMix, 7, first+i, &route->sent[i], 160);
    return NULL;
}

static void checkSignal(const Route *route, UInt32 reader, float gain, int64_t offset) {
    float received[64];
    for (int i = 0; i < frameCount; i += 64) {
        transfer(route->mic, route->inputStream, kAudioServerPlugInIOOperationReadInput, reader,
                 first + route->delay + offset + i, received, 64);
        for (int j = 0; j < 64; ++j) assert(received[j] == route->sent[i+j] * gain);
    }
}

int main(int argc, char **argv) {
    if (argc != 2 && argc != 3) {
        fprintf(stderr, "usage: %s /absolute/CouchWhipAudio.driver [1600-sample-int16le.raw]\n", argv[0]);
        return 2;
    }
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)argv[1], strlen(argv[1]), true);
    CFPlugInRef plugin = CFPlugInCreate(NULL, url);
    assert(plugin);
    CFArrayRef factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, plugin);
    assert(factories && CFArrayGetCount(factories) == 1);
    IUnknownVTbl **unknown = CFPlugInInstanceCreate(NULL, CFArrayGetValueAtIndex(factories, 0), kAudioServerPlugInTypeUUID);
    assert(unknown);
    assert((*unknown)->QueryInterface(unknown, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID),
                                     (void **)&driver) == S_OK);
    (*unknown)->Release(unknown);
    assert(!(*driver)->Initialize(driver, &host));

    Route mixed = {0}, selected = {0};
    inspectRoute(&mixed, CFSTR("CW - Mixed Voice"), CFSTR("xyz.arianet.CouchWhip.Microphone"), CFSTR("xyz.arianet.CouchWhip.AgentFeed"));
    inspectRoute(&selected, CFSTR("CW - Selected Voice"), CFSTR("xyz.arianet.CouchWhip.SelectedVoice"), CFSTR("xyz.arianet.CouchWhip.SelectedVoice.AgentFeed"));
    assert(translate(CFSTR("unknown.uid")) == kAudioObjectUnknown);
    AudioObjectID ids[4], owned[4];
    property(kAudioObjectPlugInObject, kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, sizeof(ids), ids);
    property(kAudioObjectPlugInObject, kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, sizeof(owned), owned);
    assert(memcmp(ids, owned, sizeof(ids)) == 0);
    assert(ids[0] == mixed.mic && ids[1] == mixed.feed && ids[2] == selected.mic && ids[3] == selected.feed);
    assert(mixed.mic != selected.mic && mixed.feed != selected.feed && mixed.volume != selected.volume);
    AudioServerPlugInIOCycleInfo unavailable = {0};
    float scratch = 0;
    assert((*driver)->DoIOOperation(driver, mixed.feed, mixed.outputStream, 7,
        kAudioServerPlugInIOOperationWriteMix, 1, &unavailable, &scratch, NULL) == kAudioHardwareIllegalOperationError);
    unavailable.mInputTime.mFlags = kAudioTimeStampSampleTimeValid;
    unavailable.mInputTime.mSampleTime = NAN;
    assert((*driver)->DoIOOperation(driver, mixed.mic, mixed.inputStream, 1,
        kAudioServerPlugInIOOperationReadInput, 1, &unavailable, &scratch, NULL) == kAudioHardwareIllegalOperationError);
    if (argc == 3) {
        FILE *file = fopen(argv[2], "rb");
        int16_t pcm[frameCount];
        assert(file && fread(pcm, sizeof(*pcm), frameCount, file) == frameCount && fgetc(file) == EOF);
        fclose(file);
        for (int i = 0; i < frameCount; ++i) mixed.sent[i] = pcm[i] / 32768.f;
    } else {
        for (int i = 0; i < frameCount; ++i) mixed.sent[i] = (i - 800) / 1024.f;
    }
    for (int i = 0; i < frameCount; ++i) selected.sent[i] = ((i % 97) - 31) / 128.f;
    Route *routes[] = {&mixed, &selected};
    for (size_t i = 0; i < 2; ++i) {
        assert(!(*driver)->StartIO(driver, routes[i]->feed, 7));
        assert(!(*driver)->StartIO(driver, routes[i]->mic, 1));
        assert(!(*driver)->StartIO(driver, routes[i]->mic, 2));
        checkSignal(routes[i], 1, 0, 0);
    }
    double sampleTimes[2];
    UInt64 hostTimes[2], seeds[2];
    for (size_t i = 0; i < 2; ++i) {
        assert(!(*driver)->GetZeroTimeStamp(driver, routes[i]->mic, 1, &sampleTimes[i], &hostTimes[i], &seeds[i]));
    }
    assert(hostTimes[0] && hostTimes[1] && seeds[0] == seeds[1]);
    assert(sampleTimes[1] >= sampleTimes[0] && hostTimes[1] >= hostTimes[0]);
    if (sampleTimes[0] == sampleTimes[1]) assert(hostTimes[0] == hostTimes[1]);
    pthread_t writers[2];
    for (size_t i = 0; i < 2; ++i) assert(!pthread_create(&writers[i], NULL, writeSignal, routes[i]));
    for (size_t i = 0; i < 2; ++i) assert(!pthread_join(writers[i], NULL));
    for (size_t i = 0; i < 2; ++i) {
        checkSignal(routes[i], 1, 1, 0);
        checkSignal(routes[i], 2, 1, 0);
        checkSignal(routes[i], 1, 0, 32768);
    }
    AudioObjectPropertyAddress level = {kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, 0};
    float half = 0.5f;
    assert(!(*driver)->SetPropertyData(driver, mixed.volume, 0, &level, 0, NULL, sizeof(half), &half));
    checkSignal(&mixed, 1, half, 0);
    checkSignal(&selected, 1, 1, 0);
    AudioObjectPropertyAddress active = {kAudioStreamPropertyIsActive, kAudioObjectPropertyScopeGlobal, 0};
    UInt32 off = 0;
    assert(!(*driver)->SetPropertyData(driver, selected.inputStream, 0, &active, 0, NULL, sizeof(off), &off));
    checkSignal(&selected, 1, 0, 0);
    checkSignal(&mixed, 1, half, 0);
    UInt32 on = 1;
    assert(!(*driver)->SetPropertyData(driver, selected.inputStream, 0, &active, 0, NULL, sizeof(on), &on));
    assert(!(*driver)->StopIO(driver, mixed.feed, 7));
    assert(!(*driver)->StopIO(driver, mixed.mic, 1));
    assert(!(*driver)->StopIO(driver, mixed.mic, 2));
    assert(!(*driver)->StartIO(driver, mixed.mic, 3));
    checkSignal(&mixed, 3, 0, 0);
    checkSignal(&selected, 2, 1, 0);
    assert(!(*driver)->StopIO(driver, mixed.mic, 3));
    assert(!(*driver)->StopIO(driver, selected.feed, 7));
    assert(!(*driver)->StopIO(driver, selected.mic, 1));
    assert(!(*driver)->StopIO(driver, selected.mic, 2));

    (*driver)->Release(driver);
    CFRelease(factories);
    CFRelease(plugin);
    CFRelease(url);
    printf("Verified both 16 kHz microphone/feed pairs, %d distinct frames per route, two readers each, "
           "concurrent writes, independent gain, activation, stale data and restart.\n", frameCount);
    return 0;
}
