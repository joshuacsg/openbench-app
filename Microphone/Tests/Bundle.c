// Load the actual bundle via its Info.plist without starting or contacting HAL.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <assert.h>
#include <stdio.h>
#include <unistd.h>

static AudioServerPlugInDriverRef driver;
static AudioServerPlugInHostInterface host;
static AudioObjectPropertyAddress address(UInt32 key, UInt32 scope) {
    return (AudioObjectPropertyAddress){key, scope, kAudioObjectPropertyElementMain};
}

static void check(AudioObjectID id, UInt32 key, UInt32 scope, UInt32 size, void *value) {
    AudioObjectPropertyAddress a = address(key, scope);
    UInt32 actual = 0;
    assert((*driver)->HasProperty(driver, id, 0, &a));
    assert(!(*driver)->GetPropertyDataSize(driver, id, 0, &a, 0, NULL, &actual));
    assert(actual == size);
    if (size) {
        assert((*driver)->GetPropertyData(driver, id, 0, &a, 0, NULL, size - 1, &actual, value)
               == kAudioHardwareBadPropertySizeError);
    }
    assert(!(*driver)->GetPropertyData(driver, id, 0, &a, 0, NULL, size, &actual, value));
    assert(actual == size);
}

int main(int argc, char **argv) {
    assert(argc == 2);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (UInt8 *)argv[1], strlen(argv[1]), true);
    CFPlugInRef plugin = CFPlugInCreate(NULL, url);
    assert(plugin);
    CFArrayRef factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, plugin);
    assert(factories && CFArrayGetCount(factories) == 1);
    IUnknownVTbl **unknown = CFPlugInInstanceCreate(NULL, CFArrayGetValueAtIndex(factories, 0),
                                                   kAudioServerPlugInTypeUUID);
    assert(unknown);
    assert((*unknown)->QueryInterface(unknown, CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID),
                                      (void **)&driver) == S_OK);
    (*unknown)->Release(unknown);
    assert(!(*driver)->Initialize(driver, &host));
    UInt32 global = kAudioObjectPropertyScopeGlobal, input = kAudioObjectPropertyScopeInput;
    AudioObjectID device, stream;
    check(kAudioObjectPlugInObject, kAudioPlugInPropertyDeviceList, global, sizeof device, &device);
    CFStringRef name, uid;
    check(device, kAudioObjectPropertyName, global, sizeof name, &name);
    assert(CFEqual(name, CFSTR("FastPort Microphone")));
    check(device, kAudioDevicePropertyDeviceUID, global, sizeof uid, &uid);
    assert(CFEqual(uid, CFSTR("com.joshiee.fastport.microphone.input")));
    AudioObjectPropertyAddress translate = address(kAudioPlugInPropertyTranslateUIDToDevice, global);
    UInt32 actual, translated;
    assert(!(*driver)->GetPropertyData(driver, kAudioObjectPlugInObject, 0, &translate, sizeof uid,
                                       &uid, sizeof translated, &actual, &translated));
    assert(device == translated);
    CFRelease(name);
    CFRelease(uid);
    check(device, kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput, 0, NULL);
    check(device, kAudioDevicePropertyStreams, input, sizeof stream, &stream);
    AudioObjectPropertyAddress owned = address(kAudioObjectPropertyOwnedObjects, global);
    AudioClassID filter = kAudioControlClassID;
    assert(!(*driver)->GetPropertyDataSize(driver, device, 0, &owned, sizeof filter, &filter, &actual));
    assert(actual == 0);
    filter = kAudioStreamClassID;
    assert(!(*driver)->GetPropertyDataSize(driver, device, 0, &owned, sizeof filter, &filter, &actual));
    assert(actual == sizeof stream);
    UInt32 value;
    check(stream, kAudioStreamPropertyDirection, global, sizeof value, &value);
    assert(value == 1);
    check(device, kAudioDevicePropertyZeroTimeStampPeriod, global, sizeof value, &value);
    assert(value >= 10923);
    AudioStreamBasicDescription format;
    check(stream, kAudioStreamPropertyPhysicalFormat, global, sizeof format, &format);
    assert(format.mSampleRate == 24000 && format.mChannelsPerFrame == 1 &&
           format.mFormatFlags == kAudioFormatFlagsNativeFloatPacked && format.mBytesPerFrame == 4);
    AudioServerPlugInCustomPropertyInfo info;
    check(device, kAudioObjectPropertyCustomPropertyInfoList, global, sizeof info, &info);
    assert(info.mSelector == 'fpM1' && info.mPropertyDataType == kAudioServerPlugInCustomPropertyDataTypeCFPropertyList);
    AudioObjectPropertyAddress feed = address(info.mSelector, global);
    Boolean writable;
    assert(!(*driver)->IsPropertySettable(driver, device, getpid(), &feed, &writable) && writable);
    UInt8 open[17] = {1};
    CFDataRef packet = CFDataCreate(NULL, open, sizeof open);
    // The harness is not signed as the host. Production must deny even a well-formed open.
    assert((*driver)->SetPropertyData(driver, device, getpid(), &feed, 0, NULL,
                                      sizeof packet, &packet) == kAudioHardwareIllegalOperationError);
    CFRelease(packet);
    CFTypeRef result;
    check(device, 'fpM1', global, sizeof result, &result);
    assert(result == kCFBooleanTrue);
    CFRelease(result);
    assert(!(*driver)->StartIO(driver, device, 1));
    Boolean handles, inPlace;
    assert(!(*driver)->WillDoIOOperation(driver, device, 1, kAudioServerPlugInIOOperationWriteMix, &handles, &inPlace));
    assert(!handles);
    assert(!(*driver)->WillDoIOOperation(driver, device, 1, kAudioServerPlugInIOOperationReadInput, &handles, &inPlace));
    assert(handles && inPlace);
    Float64 sample;
    UInt64 time, seed;
    assert(!(*driver)->GetZeroTimeStamp(driver, device, 1, &sample, &time, &seed));
    assert(sample >= 0 && time && seed);
    usleep(525000);
    Float64 later;
    UInt64 nextTime, nextSeed;
    assert(!(*driver)->GetZeroTimeStamp(driver, device, 1, &later, &nextTime, &nextSeed));
    assert(later > sample && (UInt64)(later - sample) % value == 0 && nextTime > time && nextSeed == seed);
    float buffer[512] = {1};
    AudioServerPlugInIOCycleInfo cycle = {0};
    assert(!(*driver)->DoIOOperation(driver, device, stream, 1, kAudioServerPlugInIOOperationReadInput,
                                     512, &cycle, buffer, NULL));
    for (int i = 0; i < 512; ++i) assert(buffer[i] == 0);
    assert(!(*driver)->StopIO(driver, device, 1));
    (*driver)->Release(driver);
    CFRelease(factories);
    CFRelease(plugin);
    CFRelease(url);
    puts("PASS bundle factory, properties, unauthorized writer, clock and silence");
}
