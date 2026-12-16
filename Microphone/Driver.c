// One fixed-format input. No client HAL calls, capture, persistence or named IPC.
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CFPlugInCOM.h>
#include <Security/Security.h>
#include <mach/mach_time.h>
#include <sched.h>
#include <stdatomic.h>
#include <string.h>

typedef AudioServerPlugInDriverRef Driver;
typedef AudioObjectID Object;
typedef AudioObjectPropertyAddress Address;
typedef const AudioServerPlugInIOCycleInfo *Cycle;

enum {
    Plugin = kAudioObjectPlugInObject, Device = 2, Stream = 3,
    Rate = 24000, MaxFrames = 2400, Capacity = MaxFrames * 2,
    Period = Rate / 2, // zero timestamp period, independent of FIFO size (SDK minimum 10923)
    Feed = 'fpM1', Open = 1, Audio = 2, Close = 3, KeepAlive = 4,
    TokenSize = 16, HeaderSize = 1 + TokenSize
};
#define UID CFSTR("com.joshiee.fastport.microphone.input")
#define NAME CFSTR("FastPort Microphone")
static const AudioStreamBasicDescription format = {
    .mSampleRate = Rate, .mFormatID = kAudioFormatLinearPCM,
    .mFormatFlags = kAudioFormatFlagsNativeFloatPacked,
    .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4,
    .mChannelsPerFrame = 1, .mBitsPerChannel = 32
};

static AudioServerPlugInHostRef host;
static double ticksPerFrame;
static UInt64 leaseTicks, staleTicks;
static _Atomic UInt64 epoch;
static _Atomic UInt32 readers;
static atomic_bool active = true;

// Non-RT control paths serialize short memory operations. ReadInput tries once,
// never waits and never calls CF, the allocator or Security.
static atomic_flag busy = ATOMIC_FLAG_INIT;
static struct {
    pid_t owner;
    UInt8 token[TokenSize];
    UInt64 contact, received;
    UInt32 head, count;
    Float32 samples[Capacity];
} feed;

static void enter(void) {
    while (atomic_flag_test_and_set_explicit(&busy, memory_order_acquire)) sched_yield();
}

static void leave(void) {
    atomic_flag_clear_explicit(&busy, memory_order_release);
}

static void flush(void) {
    feed.head = feed.count = 0;
    memset(feed.samples, 0, sizeof feed.samples);
}

// Consult the running guest's signature without opening the application on disk.
// Only Open does this. HAL supplies the PID, never the property payload.
static bool authorized(pid_t pid) {
    if (pid <= 0) return false;
    CFNumberRef number = CFNumberCreate(NULL, kCFNumberIntType, &pid);
    const void *keys[] = { kSecGuestAttributePid, kSecGuestAttributeDynamicCode };
    const void *values[] = { number, kCFBooleanTrue };
    CFDictionaryRef attrs = CFDictionaryCreate(NULL, keys, values, 2,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    SecCodeRef code = NULL;
    SecRequirementRef requirement = NULL;
    bool ok = SecCodeCopyGuestWithAttributes(NULL, attrs, kSecCSDefaultFlags, &code) == errSecSuccess &&
        SecRequirementCreateWithString(CFSTR("anchor apple generic and identifier \"com.joshiee.fastport.host\""
            " and certificate leaf[subject.OU] = \"6T4Q524WV2\""), 0, &requirement) == errSecSuccess &&
        SecCodeCheckValidity(code, kSecCSDefaultFlags, requirement) == errSecSuccess;
    if (requirement) CFRelease(requirement);
    if (code) CFRelease(code);
    CFRelease(attrs);
    CFRelease(number);
    return ok;
}

static void enqueue(const UInt8 *bytes, UInt32 frames, UInt64 now) {
    if (!readers || !active) return;
    if (now - feed.received > staleTicks) flush();
    feed.received = now;
    if (feed.count + frames > Capacity) {
        UInt32 drop = feed.count + frames - Capacity;
        feed.head = (feed.head + drop) % Capacity;
        feed.count -= drop;
    }
    UInt32 tail = (feed.head + feed.count) % Capacity;
    for (UInt32 i = 0; i < frames; ++i) {
        int16_t sample = (int16_t)(bytes[2*i] | (bytes[2*i + 1] << 8));
        feed.samples[(tail + i) % Capacity] = sample / 32768.0f;
    }
    feed.count += frames;
}

static OSStatus command(pid_t pid, CFDataRef data) {
    if (!data || CFGetTypeID(data) != CFDataGetTypeID()) return kAudioHardwareIllegalOperationError;
    CFIndex length = CFDataGetLength(data);
    if (length < HeaderSize || length > HeaderSize + MaxFrames * 2)
        return kAudioHardwareBadPropertySizeError;
    const UInt8 *packet = CFDataGetBytePtr(data);
    UInt8 op = packet[0];
    CFIndex bytes = length - HeaderSize;
    if (op < Open || op > KeepAlive || pid <= 0) return kAudioHardwareIllegalOperationError;
    if (op == Audio ? (!bytes || bytes % 2) : (bytes != 0)) return kAudioHardwareBadPropertySizeError;
    if (op == Open && !authorized(pid)) return kAudioHardwareIllegalOperationError;

    enter();
    UInt64 now = mach_continuous_time();
    if (now - feed.contact > leaseTicks) memset(&feed, 0, sizeof feed);
    OSStatus status = noErr;
    if (op == Open && !feed.owner) {
        feed.owner = pid;
        memcpy(feed.token, packet + 1, TokenSize);
        feed.contact = now;
    } else if (feed.owner != pid || memcmp(feed.token, packet + 1, TokenSize) || op == Open) {
        status = kAudioHardwareIllegalOperationError;
    } else if (op == Close) {
        memset(&feed, 0, sizeof feed);
    } else {
        feed.contact = now;
        if (op == Audio) enqueue(packet + HeaderSize, (UInt32)bytes / 2, now);
    }
    leave();
    return status;
}

static void readInput(Float32 *out, UInt32 frames) {
    if (atomic_flag_test_and_set_explicit(&busy, memory_order_acquire)) {
        memset(out, 0, frames * sizeof *out);
        return;
    }
    if (feed.count && mach_continuous_time() - feed.received > staleTicks) flush();
    UInt32 count = frames < feed.count ? frames : feed.count;
    for (UInt32 i = 0; i < count; ++i) {
        out[i] = feed.samples[feed.head];
        feed.samples[feed.head] = 0;
        feed.head = (feed.head + 1) % Capacity;
    }
    feed.count -= count;
    leave();
    memset(out + count, 0, (frames - count) * sizeof *out);
}

// One dispatcher for discovery, size and value keeps the three APIs consistent.
// A null output is a size query. Lists here contain at most one object.
static OSStatus copyValue(UInt32 room, UInt32 *used, void *out, size_t size, const void *value) {
    if (out && room < size) return kAudioHardwareBadPropertySizeError;
    if (out && size) memcpy(out, value, size);
    *used = (UInt32)size;
    return noErr;
}

#define VALUE(type, ...) return copyValue(room, used, out, sizeof(type), &(type){__VA_ARGS__})
#define NUMBER(n) VALUE(UInt32, (n))
#define STRING(s) VALUE(CFStringRef, (s)) // immortal CFSTR constants
#define EMPTY() return copyValue(room, used, out, 0, NULL)

static OSStatus property(Object id, const Address *a, UInt32 qsize, const void *q,
                         UInt32 room, UInt32 *used, void *out) {
    if (!a || !used) return kAudioHardwareIllegalOperationError;
    *used = 0;
    if (id != Plugin && id != Device && id != Stream) return kAudioHardwareBadObjectError;
    if (a->mElement != kAudioObjectPropertyElementMain) return kAudioHardwareUnknownPropertyError;
    bool global = a->mScope == kAudioObjectPropertyScopeGlobal;
    bool input = a->mScope == kAudioObjectPropertyScopeInput;
    bool output = a->mScope == kAudioObjectPropertyScopeOutput;
    UInt32 key = a->mSelector;
    // OwnedObjects optionally filters children by class (including base classes).
    if (key == kAudioObjectPropertyOwnedObjects && qsize) {
        if (!q || qsize % sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
        AudioClassID child = id == Plugin ? kAudioDeviceClassID : kAudioStreamClassID;
        bool match = false;
        for (UInt32 i = 0; i < qsize; i += sizeof(AudioClassID)) {
            AudioClassID requested;
            memcpy(&requested, (const UInt8 *)q + i, sizeof requested);
            if (requested == child || requested == kAudioObjectClassID) {
                match = true;
                break;
            }
        }
        if (!match) EMPTY();
    }
    if (id == Device && (global || input || output)) {
        switch (key) {
            case kAudioObjectPropertyOwnedObjects:
            case kAudioDevicePropertyStreams:
                if (output) EMPTY();
                NUMBER(Stream);
            case kAudioObjectPropertyControlList: EMPTY();
            case kAudioDevicePropertyDeviceCanBeDefaultDevice: NUMBER(input);
            case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            case kAudioDevicePropertyLatency:
            case kAudioDevicePropertySafetyOffset: NUMBER(0);
        }
    }
    if (!global) return kAudioHardwareUnknownPropertyError;
    switch (key) {
        case kAudioObjectPropertyBaseClass: NUMBER(kAudioObjectClassID);
        case kAudioObjectPropertyClass:
            NUMBER(id == Plugin ? kAudioPlugInClassID : id == Device ? kAudioDeviceClassID : kAudioStreamClassID);
        case kAudioObjectPropertyOwner:
            NUMBER(id == Plugin ? kAudioObjectUnknown : id == Device ? Plugin : Device);
        case kAudioObjectPropertyName: STRING(NAME);
        case kAudioObjectPropertyManufacturer: STRING(CFSTR("FastPort"));
        case kAudioObjectPropertyOwnedObjects:
            if (id == Plugin) NUMBER(Device);
            EMPTY();
    }
    if (id == Plugin) {
        switch (key) {
            case kAudioPlugInPropertyBundleID: STRING(CFSTR("com.joshiee.fastport.microphone"));
            case kAudioPlugInPropertyResourceBundle: STRING(CFSTR(""));
            case kAudioPlugInPropertyDeviceList: NUMBER(Device);
            case kAudioPlugInPropertyBoxList:
            case kAudioPlugInPropertyClockDeviceList: EMPTY();
            case kAudioPlugInPropertyTranslateUIDToDevice: {
                if (!out) NUMBER(kAudioObjectUnknown);
                if (!q || qsize != sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
                CFStringRef uid;
                memcpy(&uid, q, sizeof uid);
                NUMBER(uid && CFEqual(uid, UID) ? Device : kAudioObjectUnknown);
            }
        }
    } else if (id == Device) {
        switch (key) {
            case kAudioDevicePropertyDeviceUID: STRING(UID);
            case kAudioDevicePropertyModelUID: STRING(CFSTR("com.joshiee.fastport.microphone.model"));
            case kAudioDevicePropertyTransportType: NUMBER(kAudioDeviceTransportTypeVirtual);
            case kAudioDevicePropertyRelatedDevices: NUMBER(Device);
            case kAudioDevicePropertyClockDomain:
            case kAudioDevicePropertyIsHidden: NUMBER(0);
            case kAudioDevicePropertyClockAlgorithm: NUMBER(kAudioDeviceClockAlgorithmRaw);
            case kAudioDevicePropertyClockIsStable:
            case kAudioDevicePropertyDeviceIsAlive: NUMBER(1);
            case kAudioDevicePropertyDeviceIsRunning: NUMBER(readers != 0);
            case kAudioDevicePropertyZeroTimeStampPeriod: NUMBER(Period);
            case kAudioDevicePropertyNominalSampleRate: VALUE(Float64, Rate);
            case kAudioDevicePropertyAvailableNominalSampleRates: VALUE(AudioValueRange, Rate, Rate);
            case kAudioObjectPropertyCustomPropertyInfoList:
                VALUE(AudioServerPlugInCustomPropertyInfo, Feed,
                    kAudioServerPlugInCustomPropertyDataTypeCFPropertyList,
                    kAudioServerPlugInCustomPropertyDataTypeNone);
            case Feed:
                // Never echo a previous write, token, PID or audio.
                VALUE(CFBooleanRef, kCFBooleanTrue);
        }
    } else {
        switch (key) {
            case kAudioStreamPropertyIsActive: NUMBER(active);
            case kAudioStreamPropertyDirection:
            case kAudioStreamPropertyStartingChannel: NUMBER(1);
            case kAudioStreamPropertyTerminalType: NUMBER(kAudioStreamTerminalTypeMicrophone);
            case kAudioStreamPropertyLatency: NUMBER(0);
            case kAudioStreamPropertyVirtualFormat:
            case kAudioStreamPropertyPhysicalFormat:
                return copyValue(room, used, out, sizeof format, &format);
            case kAudioStreamPropertyAvailableVirtualFormats:
            case kAudioStreamPropertyAvailablePhysicalFormats:
                VALUE(AudioStreamRangedDescription, format, { Rate, Rate });
        }
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus getSize(Driver d, Object id, pid_t pid, const Address *a,
                        UInt32 qsize, const void *q, UInt32 *size) {
    return property(id, a, qsize, q, 0, size, NULL);
}

static Boolean has(Driver d, Object id, pid_t pid, const Address *a) {
    UInt32 size;
    return getSize(d, id, pid, a, 0, NULL, &size) == noErr;
}

static OSStatus get(Driver d, Object id, pid_t pid, const Address *a, UInt32 qsize, const void *q,
                    UInt32 room, UInt32 *used, void *out) {
    if (out) return property(id, a, qsize, q, room, used, out);
    if (room) return kAudioHardwareIllegalOperationError;
    OSStatus status = getSize(d, id, pid, a, qsize, q, used);
    return status || !*used ? status : kAudioHardwareBadPropertySizeError;
}

static OSStatus settable(Driver d, Object id, pid_t pid, const Address *a, Boolean *yes) {
    if (!yes) return kAudioHardwareIllegalOperationError;
    UInt32 size;
    OSStatus status = getSize(d, id, pid, a, 0, NULL, &size);
    *yes = !status && (a->mSelector == Feed || a->mSelector == kAudioStreamPropertyIsActive);
    return status;
}

static OSStatus set(Driver d, Object id, pid_t pid, const Address *a,
                    UInt32 qsize, const void *q, UInt32 size, const void *value) {
    Boolean writable;
    OSStatus status = settable(d, id, pid, a, &writable);
    if (status) return status;
    if (!writable || !value || qsize) return kAudioHardwareIllegalOperationError;
    if (a->mSelector == Feed) {
        CFDataRef data;
        if (size != sizeof data) return kAudioHardwareBadPropertySizeError;
        memcpy(&data, value, sizeof data);
        return command(pid, data);
    }
    UInt32 enabled;
    if (size != sizeof enabled) return kAudioHardwareBadPropertySizeError;
    memcpy(&enabled, value, sizeof enabled);
    enter();
    bool changed = active != (enabled != 0);
    active = enabled != 0;
    if (changed) flush();
    leave();
    if (changed) host->PropertiesChanged(host, Stream, 1, a);
    return noErr;
}

static OSStatus initialize(Driver d, AudioServerPlugInHostRef h) {
    mach_timebase_info_data_t timebase;
    if (!h || mach_timebase_info(&timebase) != KERN_SUCCESS) return kAudioHardwareUnspecifiedError;
    host = h;
    double hz = 1e9 * timebase.denom / timebase.numer;
    ticksPerFrame = hz / Rate;
    leaseTicks = (UInt64)(hz * 3);
    staleTicks = (UInt64)(hz / 4);
    epoch = mach_absolute_time();
    return noErr;
}

static OSStatus startIO(Driver d, Object id, UInt32 clientID) {
    if (id != Device) return kAudioHardwareBadDeviceError;
    enter();
    if (!readers) {
        epoch = mach_absolute_time();
        flush();
    }
    ++readers;
    leave();
    return noErr;
}

static OSStatus stopIO(Driver d, Object id, UInt32 clientID) {
    if (id != Device) return kAudioHardwareBadDeviceError;
    enter();
    OSStatus status = noErr;
    if (!readers) status = kAudioHardwareNotRunningError;
    else if (!--readers) flush();
    leave();
    return status;
}

static OSStatus timestamp(Driver d, Object id, UInt32 clientID,
                          Float64 *sample, UInt64 *time, UInt64 *seed) {
    if (id != Device) return kAudioHardwareBadDeviceError;
    if (!sample || !time || !seed) return kAudioHardwareIllegalOperationError;
    // Compute from the anchor each time to avoid accumulating fractional tick drift.
    UInt64 start = epoch;
    UInt64 periods = (UInt64)((mach_absolute_time() - start) / (Period * ticksPerFrame));
    *sample = (Float64)periods * Period;
    *time = start + (UInt64)(*sample * ticksPerFrame);
    *seed = start;
    return noErr;
}

static OSStatus willDo(Driver d, Object id, UInt32 clientID, UInt32 op, Boolean *yes, Boolean *inPlace) {
    if (id != Device) return kAudioHardwareBadDeviceError;
    if (yes) *yes = op == kAudioServerPlugInIOOperationReadInput;
    if (inPlace) *inPlace = true;
    return noErr;
}

static OSStatus boundary(Driver d, Object id, UInt32 clientID, UInt32 op, UInt32 frames, Cycle info) {
    return id == Device ? noErr : kAudioHardwareBadDeviceError;
}

static OSStatus perform(Driver d, Object id, Object stream, UInt32 clientID, UInt32 op,
                        UInt32 frames, Cycle info, void *mainBuffer, void *secondary) {
    if (id != Device) return kAudioHardwareBadDeviceError;
    if (stream != Stream) return kAudioHardwareBadStreamError;
    if (op != kAudioServerPlugInIOOperationReadInput) return kAudioHardwareUnsupportedOperationError;
    if (!mainBuffer) return kAudioHardwareIllegalOperationError;
    readInput(mainBuffer, frames);
    return noErr;
}

static OSStatus create(Driver d, CFDictionaryRef desc, const AudioServerPlugInClientInfo *client, Object *id) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus destroy(Driver d, Object id) {
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus clientChange(Driver d, Object id, const AudioServerPlugInClientInfo *client) {
    return id == Device ? noErr : kAudioHardwareBadDeviceError;
}

static OSStatus configuration(Driver d, Object id, UInt64 action, void *info) {
    return id == Device ? noErr : kAudioHardwareBadDeviceError;
}

// Static singleton with process lifetime.
static AudioServerPlugInDriverInterface interface;
static AudioServerPlugInDriverInterface *instance = &interface;
static atomic_uint references;

static ULONG addRef(void *d) {
    return atomic_fetch_add(&references, 1) + 1;
}

static ULONG releaseRef(void *d) {
    unsigned count = references;
    while (count && !atomic_compare_exchange_weak(&references, &count, count - 1)) {}
    return count ? count - 1 : 0;
}

static HRESULT query(void *d, REFIID iid, LPVOID *result) {
    if (!result) return E_POINTER;
    *result = NULL;
    CFUUIDRef uuid = CFUUIDCreateFromUUIDBytes(NULL, iid);
    bool ok = CFEqual(uuid, IUnknownUUID) || CFEqual(uuid, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(uuid);
    if (!ok) return E_NOINTERFACE;
    addRef(d);
    *result = &instance;
    return S_OK;
}

static AudioServerPlugInDriverInterface interface = {
    .QueryInterface = query, .AddRef = addRef, .Release = releaseRef,
    .Initialize = initialize, .CreateDevice = create, .DestroyDevice = destroy,
    .AddDeviceClient = clientChange, .RemoveDeviceClient = clientChange,
    .PerformDeviceConfigurationChange = configuration, .AbortDeviceConfigurationChange = configuration,
    .HasProperty = has, .IsPropertySettable = settable, .GetPropertyDataSize = getSize,
    .GetPropertyData = get, .SetPropertyData = set,
    .StartIO = startIO, .StopIO = stopIO, .GetZeroTimeStamp = timestamp,
    .WillDoIOOperation = willDo, .BeginIOOperation = boundary,
    .DoIOOperation = perform, .EndIOOperation = boundary
};

__attribute__((visibility("default")))
void *FastPortFactory(CFAllocatorRef allocator, CFUUIDRef type) {
    if (!type || !CFEqual(type, kAudioServerPlugInTypeUUID)) return NULL;
    addRef(&instance);
    return &instance;
}
