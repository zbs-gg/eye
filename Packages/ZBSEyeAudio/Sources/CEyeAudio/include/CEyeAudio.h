#pragma once
#include <CoreAudio/CoreAudio.h>
#include <AudioToolbox/AudioToolbox.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct EyeAudioRing EyeAudioRing;
typedef struct {
    uint32_t frames;
    double sampleTime;
    uint64_t hostTime;
    uint32_t timestampFlags;
    uint64_t droppedFrames;
} EyeAudioPacket;

// One serialized hardware producer, one worker consumer. Allocation/destruction
// and format configuration are control-plane operations, never callback work.
EyeAudioRing *EyeAudioRingCreate(uint32_t slots, uint32_t maxFrames);
void EyeAudioRingDestroy(EyeAudioRing *ring);
void EyeAudioRingClose(EyeAudioRing *ring);
bool EyeAudioRingRead(EyeAudioRing *ring, float *samples, uint32_t capacity, EyeAudioPacket *packet);
uint64_t EyeAudioRingDroppedFrames(EyeAudioRing *ring);
void EyeAudioRingWrite(EyeAudioRing *ring, const AudioBufferList *input, const AudioTimeStamp *time);
OSStatus EyeAudioSystemIOProc(AudioObjectID device, const AudioTimeStamp *now,
    const AudioBufferList *input, const AudioTimeStamp *inputTime,
    AudioBufferList *output, const AudioTimeStamp *outputTime, void *context);
void EyeAudioQueueInputProc(void *context, AudioQueueRef queue, AudioQueueBufferRef buffer,
    const AudioTimeStamp *time, UInt32 packets, const AudioStreamPacketDescription *descriptions);
OSStatus EyeAudioQueueCreate(EyeAudioRing *ring, double sampleRate, CFStringRef deviceUID, AudioQueueRef *queue);
OSStatus EyeAudioSystemRegisterIO(AudioObjectID device, EyeAudioRing *ring, AudioDeviceIOProcID *ioProc);
