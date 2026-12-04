#include "CEyeAudio.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#include <sched.h>

struct EyeAudioRing {
    uint32_t slots, maxFrames;
    float *samples;
    EyeAudioPacket *packets;
    _Atomic(uint64_t) readIndex, writeIndex, droppedFrames;
    _Atomic(bool) closed;
    _Atomic(uint32_t) writers;
};

EyeAudioRing *EyeAudioRingCreate(uint32_t slots, uint32_t maxFrames) {
    if (slots < 2 || slots > 4096 || maxFrames == 0 || maxFrames > 65536) return NULL;
    EyeAudioRing *r = calloc(1, sizeof(*r));
    if (!r) return NULL;
    atomic_init(&r->readIndex, 0); atomic_init(&r->writeIndex, 0);
    atomic_init(&r->droppedFrames, 0); atomic_init(&r->closed, false);
    atomic_init(&r->writers, 0);
    if (!atomic_is_lock_free(&r->readIndex) || !atomic_is_lock_free(&r->closed)) {
        free(r); return NULL;
    }
    r->slots = slots; r->maxFrames = maxFrames;
    r->samples = calloc((size_t)slots * maxFrames, sizeof(float));
    r->packets = calloc(slots, sizeof(EyeAudioPacket));
    if (!r->samples || !r->packets) { EyeAudioRingDestroy(r); return NULL; }
    // Pre-touch every page on the control thread, before admitting hardware IO.
    volatile unsigned char *pages = (volatile unsigned char *)r->samples;
    for (size_t i = 0; i < (size_t)slots * maxFrames * sizeof(float); i += 4096) pages[i] = 0;
    return r;
}

void EyeAudioRingDestroy(EyeAudioRing *r) {
    if (!r) return;
    free(r->samples); free(r->packets); free(r);
}
void EyeAudioRingClose(EyeAudioRing *r) {
    atomic_store(&r->closed, true);
    // Control thread only: settle a copy already admitted at the close edge.
    while (atomic_load(&r->writers)) sched_yield();
}
uint64_t EyeAudioRingDroppedFrames(EyeAudioRing *r) {
    return atomic_load_explicit(&r->droppedFrames, memory_order_relaxed);
}

static void writePacket(EyeAudioRing *r, const AudioBufferList *input, const AudioTimeStamp *time) {
    if (atomic_load(&r->closed)) return;
    uint32_t frames = UINT32_MAX, channels = 0;
    // Validated Float32 PCM only. A malformed buffer is rejected, never overread.
    for (uint32_t b = 0; b < input->mNumberBuffers; ++b) {
        const AudioBuffer *buffer = &input->mBuffers[b];
        if (!buffer->mData || !buffer->mNumberChannels) continue;
        uint32_t n = buffer->mDataByteSize / sizeof(float) / buffer->mNumberChannels;
        if (n < frames) frames = n;
        channels += buffer->mNumberChannels;
    }
    if (!channels || !frames || frames == UINT32_MAX) return;
    uint64_t write = atomic_load_explicit(&r->writeIndex, memory_order_relaxed);
    uint64_t read = atomic_load_explicit(&r->readIndex, memory_order_acquire);
    if (frames > r->maxFrames || write - read >= r->slots) {
        atomic_fetch_add_explicit(&r->droppedFrames, frames, memory_order_relaxed);
        return;
    }
    uint32_t slot = (uint32_t)(write % r->slots);
    float *out = r->samples + (size_t)slot * r->maxFrames;
    memset(out, 0, frames * sizeof(float));
    for (uint32_t b = 0; b < input->mNumberBuffers; ++b) {
        const AudioBuffer *buffer = &input->mBuffers[b];
        if (!buffer->mData || !buffer->mNumberChannels) continue;
        const float *in = buffer->mData;
        for (uint32_t f = 0; f < frames; ++f)
            for (uint32_t c = 0; c < buffer->mNumberChannels; ++c)
                out[f] += in[(size_t)f * buffer->mNumberChannels + c] / channels;
    }
    r->packets[slot] = (EyeAudioPacket){ frames, time->mSampleTime, time->mHostTime,
        time->mFlags, atomic_load_explicit(&r->droppedFrames, memory_order_relaxed) };
    atomic_store_explicit(&r->writeIndex, write + 1, memory_order_release);
}

void EyeAudioRingWrite(EyeAudioRing *r, const AudioBufferList *input, const AudioTimeStamp *time) {
    atomic_fetch_add(&r->writers, 1);
    writePacket(r, input, time);
    atomic_fetch_sub(&r->writers, 1);
}

bool EyeAudioRingRead(EyeAudioRing *r, float *samples, uint32_t capacity, EyeAudioPacket *packet) {
    uint64_t read = atomic_load_explicit(&r->readIndex, memory_order_relaxed);
    uint64_t write = atomic_load_explicit(&r->writeIndex, memory_order_acquire);
    if (read == write) return false;
    uint32_t slot = (uint32_t)(read % r->slots);
    *packet = r->packets[slot];
    if (packet->frames > capacity) return false;
    memcpy(samples, r->samples + (size_t)slot * r->maxFrames, packet->frames * sizeof(float));
    atomic_store_explicit(&r->readIndex, read + 1, memory_order_release);
    return true;
}

OSStatus EyeAudioSystemIOProc(AudioObjectID device, const AudioTimeStamp *now,
    const AudioBufferList *input, const AudioTimeStamp *inputTime,
    AudioBufferList *output, const AudioTimeStamp *outputTime, void *context) {
    EyeAudioRingWrite(context, input, inputTime);
    return noErr;
}

void EyeAudioQueueInputProc(void *context, AudioQueueRef queue, AudioQueueBufferRef buffer,
    const AudioTimeStamp *time, UInt32 packets, const AudioStreamPacketDescription *descriptions) {
    EyeAudioRing *r = context;
    AudioBufferList list = { .mNumberBuffers = 1,
        .mBuffers = {{ .mNumberChannels = 1, .mDataByteSize = buffer->mAudioDataByteSize,
                      .mData = buffer->mAudioData }} };
    EyeAudioRingWrite(r, &list, time);
    if (!atomic_load_explicit(&r->closed, memory_order_acquire))
        AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
}

OSStatus EyeAudioQueueCreate(EyeAudioRing *ring, double sampleRate, CFStringRef deviceUID, AudioQueueRef *queue) {
    AudioStreamBasicDescription format = {
        .mSampleRate = sampleRate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
        .mBytesPerPacket = 4, .mFramesPerPacket = 1, .mBytesPerFrame = 4,
        .mChannelsPerFrame = 1, .mBitsPerChannel = 32
    };
    OSStatus status = AudioQueueNewInput(&format, EyeAudioQueueInputProc, ring, NULL, NULL, 0, queue);
    if (status != noErr) return status;
    status = AudioQueueSetProperty(*queue, kAudioQueueProperty_CurrentDevice, &deviceUID, sizeof(deviceUID));
    if (status != noErr) return status;
    for (unsigned i = 0; i < 8; ++i) {
        AudioQueueBufferRef buffer = NULL;
        status = AudioQueueAllocateBuffer(*queue, 2048 * sizeof(float), &buffer);
        if (status != noErr) return status;
        status = AudioQueueEnqueueBuffer(*queue, buffer, 0, NULL);
        if (status != noErr) return status;
    }
    return noErr;
}
OSStatus EyeAudioSystemRegisterIO(AudioObjectID device, EyeAudioRing *ring, AudioDeviceIOProcID *ioProc) {
    return AudioDeviceCreateIOProcID(device, EyeAudioSystemIOProc, ring, ioProc);
}
