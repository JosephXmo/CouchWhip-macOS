// Build: xcrun clang -Wall -Wextra Tools/rc003-capture.c -framework IOKit -framework CoreFoundation -o rc003-capture
// Usage: rc003-capture [--exclusive] button-label [seconds]. One JSON object per line on stdout.
#include <IOKit/hid/IOHIDManager.h>
#include <IOKit/hid/IOHIDKeys.h>
#include <ctype.h>
#include <inttypes.h>
#include <mach/mach_time.h>
#include <mach/mach_error.h>
#include <IOKit/hidsystem/IOHIDLib.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const char *label;
static uint64_t start;
static mach_timebase_info_data_t timebase;

static double elapsed(void) {
    return (mach_absolute_time() - start) * (double)timebase.numer / timebase.denom / 1e6;
}

static void report(void *ctx, IOReturn result, void *sender, IOHIDReportType type,
                   uint32_t id, uint8_t *bytes, CFIndex len) {
    if (result || type != kIOHIDReportTypeInput) return;
    printf("{\"event\":\"report\",\"button\":\"%s\",\"ms\":%.3f,\"id\":%u,\"hex\":\"", label, elapsed(), id);
    for (CFIndex i = 0; i < len; i++) printf("%02x", bytes[i]);
    puts("\"}");
}

static void value(void *ctx, IOReturn result, void *sender, IOHIDValueRef v) {
    if (result || IOHIDValueGetLength(v) > (CFIndex)sizeof(CFIndex)) return;
    IOHIDElementRef e = IOHIDValueGetElement(v);
    printf("{\"event\":\"value\",\"button\":\"%s\",\"ms\":%.3f,\"id\":%u,\"page\":%u,\"usage\":%u,\"value\":%ld}\n",
           label, elapsed(), IOHIDElementGetReportID(e), IOHIDElementGetUsagePage(e),
           IOHIDElementGetUsage(e), (long)IOHIDValueGetIntegerValue(v));
}

static bool disconnected;
static void removed(void *ctx, IOReturn result, void *sender) {
    disconnected = true;
    puts("{\"event\":\"disconnected\"}");
    CFRunLoopStop(CFRunLoopGetCurrent());
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--request-access")) {
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent);
        printf("ListenEvent access: %d (granted=0, denied=1, unknown=2)\n", IOHIDCheckAccess(kIOHIDRequestTypeListenEvent));
        return 0;
    }
    bool exclusive = argc >= 2 && !strcmp(argv[1], "--exclusive");
    if (exclusive) { ++argv; --argc; }
    if (argc < 2 || argc > 3 || !*argv[1] || strspn(argv[1], "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_") != strlen(argv[1])) {
        fprintf(stderr, "Usage: %s [--exclusive] button-label [seconds]\n", argv[0]);
        return 2;
    }
    label = argv[1];
    char *end = NULL;
    long seconds = argc == 3 ? strtol(argv[2], &end, 10) : 180;
    if ((end && *end) || seconds < 1 || seconds > 3600) return 2;
    setvbuf(stdout, NULL, _IOLBF, 0);
    int vid = 0x2717, pid = 0x32b8;
    CFNumberRef vendor = CFNumberCreate(NULL, kCFNumberIntType, &vid);
    CFNumberRef product = CFNumberCreate(NULL, kCFNumberIntType, &pid);
    const void *keys[] = {CFSTR(kIOHIDVendorIDKey), CFSTR(kIOHIDProductIDKey), CFSTR(kIOHIDTransportKey)};
    const void *values[] = {vendor, product, CFSTR("Bluetooth Low Energy")};
    CFDictionaryRef match = CFDictionaryCreate(NULL, keys, values, 3, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    IOHIDManagerRef manager = IOHIDManagerCreate(NULL, 0);
    IOHIDManagerSetDeviceMatching(manager, match);
    CFSetRef devices = IOHIDManagerCopyDevices(manager);
    long count = devices ? CFSetGetCount(devices) : 0;
    if (count != 1) {
        fprintf(stderr, "Expected one BLE HID 2717:32b8, found %ld\n", count);
        return 3;
    }
    IOHIDDeviceRef device;
    CFSetGetValues(devices, (const void **)&device);
    if (!strcmp(label, "--describe")) {
        CFDataRef descriptor = IOHIDDeviceGetProperty(device, CFSTR(kIOHIDReportDescriptorKey));
        if (!descriptor || CFGetTypeID(descriptor) != CFDataGetTypeID()) return 5;
        printf("{\"event\":\"descriptor\",\"vid\":%d,\"pid\":%d,\"hex\":\"", vid, pid);
        for (CFIndex i = 0; i < CFDataGetLength(descriptor); ++i) printf("%02x", CFDataGetBytePtr(descriptor)[i]);
        puts("\"}");
        return 0;
    }
    IOOptionBits options = exclusive ? kIOHIDOptionsTypeSeizeDevice : kIOHIDOptionsTypeNone;
    IOReturn status = IOHIDDeviceOpen(device, options);
    if (status != kIOReturnSuccess) {
        fprintf(stderr, "IOHIDDeviceOpen(%s) failed 0x%08x (%s); ListenEvent access %d\n", exclusive ? "exclusive" : "shared", status, mach_error_string(status), IOHIDCheckAccess(kIOHIDRequestTypeListenEvent));
        return 4;
    }
    int capacity = 0;
    CFNumberRef max = IOHIDDeviceGetProperty(device, CFSTR(kIOHIDMaxInputReportSizeKey));
    if (!max || !CFNumberGetValue(max, kCFNumberIntType, &capacity) || capacity < 1 || capacity > 65536) return 5;
    uint8_t *buffer = calloc((size_t)capacity, 1);
    if (!buffer) return 5;
    mach_timebase_info(&timebase);
    start = mach_absolute_time();
    IOHIDDeviceRegisterInputReportCallback(device, buffer, capacity, report, NULL);
    IOHIDDeviceRegisterInputValueCallback(device, value, NULL);
    IOHIDDeviceRegisterRemovalCallback(device, removed, NULL);
    IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    printf("{\"event\":\"ready\",\"button\":\"%s\",\"transport\":\"Bluetooth Low Energy\",\"vid\":10007,\"pid\":12984,\"exclusive\":%s,\"reportCapacity\":%d}\n", label, exclusive ? "true" : "false", capacity);
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false);
    IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetCurrent(), kCFRunLoopDefaultMode);
    IOHIDDeviceClose(device, options);
    CFRelease(devices); CFRelease(manager); CFRelease(match); CFRelease(product); CFRelease(vendor);
    free(buffer);
    puts("{\"event\":\"end\"}");
    return disconnected ? 6 : 0;
}
