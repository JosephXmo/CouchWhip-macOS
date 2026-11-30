// Independent CFPlugIn host. Run with the absolute path to the built .driver.
#include <CoreAudio/AudioServerPlugIn.h>
#ifdef NDEBUG
#error "Build this test with assertions enabled"
#endif
#include <assert.h>
#include <stdio.h>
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

int main(int argc, char **argv) {
    if (argc != 2 && argc != 3) {
        fprintf(stderr, "usage: %s /absolute/RemoConAudio.driver [1600-sample-int16le.raw]\n", argv[0]);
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

    AudioObjectID device, input, output;
    property(kAudioObjectPlugInObject, kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, sizeof(device), &device);
    property(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeInput, sizeof(input), &input);
    property(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, sizeof(output), &output);
    assert(input != output);
    UInt32 delay;
    property(device, kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput, sizeof(delay), &delay);
    AudioStreamBasicDescription format;
    property(input, kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, sizeof(format), &format);
    assert(format.mSampleRate == 16000 && format.mChannelsPerFrame == 1 && format.mFormatID == kAudioFormatLinearPCM);
    assert(format.mFormatFlags == kAudioFormatFlagsNativeFloatPacked && format.mBytesPerFrame == 4);

    enum { count = 1600 };
    float source[count], received[count];
    if (argc == 3) {
        FILE *file = fopen(argv[2], "rb");
        int16_t pcm[count];
        assert(file && fread(pcm, sizeof(*pcm), count, file) == count && fgetc(file) == EOF);
        fclose(file);
        for (int i = 0; i < count; ++i) source[i] = pcm[i] / 32768.f;
    } else {
        for (int i = 0; i < count; ++i) source[i] = (i - 800) / 1024.f;
    }
    assert(!(*driver)->StartIO(driver, device, 1));
    assert(!(*driver)->StartIO(driver, device, 2));
    double sampleTime;
    UInt64 hostTime, seed;
    assert(!(*driver)->GetZeroTimeStamp(driver, device, 1, &sampleTime, &hostTime, &seed) && hostTime && seed);
    // Cross the ring boundary. Write and read in different buffer sizes.
    const int64_t first = 32768 - 400;
    for (int i = 0; i < count; i += 160)
        transfer(device, output, kAudioServerPlugInIOOperationWriteMix, 1, first+i, &source[i], 160);
    for (UInt32 client = 1; client <= 2; ++client) {
        for (int i = 0; i < count; i += 64)
            transfer(device, input, kAudioServerPlugInIOOperationReadInput, client, first+delay+i, &received[i], 64);
        assert(memcmp(source, received, sizeof(source)) == 0);
    }
    transfer(device, input, kAudioServerPlugInIOOperationReadInput, 1, first+delay+32768, received, count);
    for (int i = 0; i < count; ++i) assert(received[i] == 0);
    assert(!(*driver)->StopIO(driver, device, 1));
    assert(!(*driver)->StopIO(driver, device, 2));
    assert(!(*driver)->StartIO(driver, device, 3));
    transfer(device, input, kAudioServerPlugInIOOperationReadInput, 3, first+delay, received, count);
    for (int i = 0; i < count; ++i) assert(received[i] == 0);
    assert(!(*driver)->StopIO(driver, device, 3));

    (*driver)->Release(driver);
    CFRelease(factories);
    CFRelease(plugin);
    CFRelease(url);
    printf("Loaded HAL factory, enumerated mono 16000 Hz input/output, verified %u frames for two readers, delay %u frames; stale and restarted input silent.\n", count, delay);
    return 0;
}
