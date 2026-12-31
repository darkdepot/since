#pragma once
#include <CoreAudio/CoreAudio.h>
#include <stdint.h>

typedef struct ProbeRing ProbeRing;
typedef struct {
    uint64_t hostTime, overruns;
    const float *samples;
    uint32_t frames;
    double rateScalar, sampleTime;
    bool hasSampleTime;
    double durationNS;
    uint64_t endUS;
} ProbePacket;

// One device IOProc and one file writer per ring. Unread packets share
// capacityFrames of sample storage; each packet holds at most maxFrames.
ProbeRing *ProbeRingCreate(uint32_t channels, uint32_t maxFrames, uint32_t capacityFrames);
void ProbeRingDestroy(ProbeRing *ring);
bool ProbeRingPeek(ProbeRing *ring, ProbePacket *packet);
void ProbeRingPop(ProbeRing *ring);
// Set before starting the IOProc to track the exclusive end of received audio.
void ProbeRingSetRates(ProbeRing *ring, double nominal, double actual);
uint64_t ProbeRingLatestEndUS(ProbeRing *ring);
uint64_t ProbeRingDelivered(ProbeRing *r);
uint64_t ProbeRingCallbacks(ProbeRing *ring);
uint64_t ProbeRingEmpty(ProbeRing *ring);
uint64_t ProbeRingOverruns(ProbeRing *ring);
uint64_t ProbeRingInvalidPackets(ProbeRing *ring);
void ProbeRingCopyInput(ProbeRing *ring, const AudioBufferList *input, const AudioTimeStamp *inputTime);
OSStatus ProbeAttachIO(AudioDeviceID device, ProbeRing *ring, AudioDeviceIOProcID *io);
