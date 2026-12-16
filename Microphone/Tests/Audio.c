// White-box tests in a separate executable. Seed an owned session in memory,
// leaving the production bundle and its admission policy untouched.
#include "../Driver.c"
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <unistd.h>

static UInt8 packet[HeaderSize + MaxFrames * 2 + 2] = { Audio, 42 };
static Address address = { Feed, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };

static OSStatus sendPacket(pid_t pid, size_t bytes) {
    CFDataRef data = CFDataCreate(NULL, packet, HeaderSize + bytes);
    OSStatus status = set(&instance, Device, pid, &address, 0, NULL, sizeof data, &data);
    CFRelease(data);
    return status;
}

static void claim(void) {
    feed.owner = getpid();
    feed.contact = mach_continuous_time();
    memcpy(feed.token, packet + 1, TokenSize);
}

static void fill(int16_t value) {
    for (int i = 0; i < MaxFrames; ++i) {
        packet[HeaderSize + 2*i] = (UInt8)value;
        packet[HeaderSize + 2*i + 1] = (UInt8)((uint16_t)value >> 8);
    }
    assert(!sendPacket(getpid(), MaxFrames * 2));
}

static void *producer(void *arg) {
    for (int i = 0; i < 1000; ++i) fill(8192);
    return NULL;
}

static OSStatus changed(AudioServerPlugInHostRef h, Object id, UInt32 count, const Address *a) {
    assert(id == Stream && count == 1 && a->mSelector == kAudioStreamPropertyIsActive);
    return noErr;
}

int main(void) {
    AudioServerPlugInHostInterface mock = {.PropertiesChanged = changed};
    assert(!initialize(&instance, &mock));
    pid_t pid = getpid();
    float out[Capacity + 1];
    assert(sendPacket(pid, 2));
    claim();
    fill(20);
    assert(!feed.count); // no reader
    assert(!startIO(&instance, Device, 1));
    assert(sendPacket(pid, 0) && sendPacket(pid, 1) && sendPacket(pid, MaxFrames * 2 + 2));
    assert(sendPacket(pid + 1, 2));
    packet[1]++;
    assert(sendPacket(pid, 2));
    packet[1]--;
    assert(!feed.count);
    UInt8 samples[] = {0, 128, 255, 127, 0, 0, 255, 255, 0, 64};
    memcpy(packet + HeaderSize, samples, sizeof samples);
    assert(!sendPacket(pid, sizeof samples));
    readInput(out, 2);
    assert(out[0] == -1 && out[1] == 32767.0f / 32768);
    readInput(out, 4);
    assert(out[0] == 0 && out[1] == -1.0f / 32768 && out[2] == 0.5f && out[3] == 0);
    fill(1);
    fill(2);
    fill(3);
    readInput(out, Capacity + 1);
    for (int i = 0; i < Capacity; ++i) assert(out[i] == (i < MaxFrames ? 2 : 3) / 32768.0f);
    assert(out[Capacity] == 0);
    fill(8192);
    enter();
    readInput(out, 1);
    assert(out[0] == 0); // contention never blocks
    leave();
    feed.received -= staleTicks + 1;
    readInput(out, 1);
    assert(!feed.count && !out[0]);
    fill(1);
    Address activeKey = {kAudioStreamPropertyIsActive, kAudioObjectPropertyScopeGlobal, 0};
    for (UInt32 i = 0; i <= 1; ++i) {
        assert(!set(&instance, Stream, pid, &activeKey, 0, NULL, sizeof i, &i));
        if (!i) fill(1);
        assert(!feed.count);
    }
    pthread_t thread;
    assert(!pthread_create(&thread, NULL, producer, NULL));
    for (int i = 0; i < 10000; ++i) {
        readInput(out, 127);
        for (int j = 0; j < 127; ++j) assert(out[j] == 0 || out[j] == 0.25f);
    }
    assert(!pthread_join(thread, NULL));
    fill(7);
    assert(!startIO(&instance, Device, 2));
    assert(!stopIO(&instance, Device, 1) && feed.count);
    assert(!stopIO(&instance, Device, 2) && !feed.count);
    assert(!startIO(&instance, Device, 1));
    fill(1);
    packet[0] = KeepAlive;
    assert(!sendPacket(pid, 0));
    packet[0] = Close;
    assert(!sendPacket(pid, 0) && !feed.owner && !feed.count);
    packet[0] = Audio;
    assert(sendPacket(pid, 2));
    claim();
    feed.contact -= leaseTicks + 1;
    assert(sendPacket(pid, 2) && !feed.owner);
    puts("PASS PCM, framing, ownership, expiry, overflow, underflow, contention and flush");
}
