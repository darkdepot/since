#include "ProbeRing.h"
#include <CoreAudio/HostTime.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct ProbeRing {
    uint32_t channels, maxFrames, capacityFrames, slotCount;
    double nominalRate, actualRate;
    _Atomic uint64_t writeIndex, readIndex, callbacks, empty, overruns, invalid, latestEndUS;
    // Producer-only frame positions. A packet never wraps inside the storage.
    uint64_t writeFrame;
    uint64_t *startFrames;
    ProbePacket *packets;
    float storage[];
};

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "IOProc requires lock-free indexes");

ProbeRing *ProbeRingCreate(uint32_t channels, uint32_t frames, uint32_t capacityFrames) {
    if (channels == 0 || channels > 32 || frames == 0 || frames > 8192 ||
        capacityFrames < frames || capacityFrames > (1u << 21)) return NULL;
    // The sample storage bounds how late the reader may be, down to 64-frame packets.
    uint32_t slots = capacityFrames / 64 > 64 ? capacityFrames / 64 : 64;
    size_t samples = (sizeof(float) * (size_t)capacityFrames * channels + 15) & ~(size_t)15;
    ProbeRing *ring = calloc(1, sizeof(ProbeRing) + samples + (sizeof(uint64_t) + sizeof(ProbePacket)) * slots);
    if (ring) {
        ring->channels = channels;
        ring->maxFrames = frames;
        ring->capacityFrames = capacityFrames;
        ring->slotCount = slots;
        ring->startFrames = (uint64_t *)((char *)ring->storage + samples);
        ring->packets = (ProbePacket *)(ring->startFrames + slots);
    }
    return ring;
}

void ProbeRingDestroy(ProbeRing *ring) { free(ring); }

void ProbeRingCopyInput(ProbeRing *r, const AudioBufferList *input, const AudioTimeStamp *inputTime) {
    atomic_fetch_add_explicit(&r->callbacks, 1, memory_order_relaxed);
    if (!input || !inputTime || !(inputTime->mFlags & kAudioTimeStampHostTimeValid) ||
        input->mNumberBuffers != 1) {
        atomic_fetch_add_explicit(&r->invalid, 1, memory_order_relaxed);
        return;
    }
    const AudioBuffer *buffer = &input->mBuffers[0];
    if (!buffer->mData || !buffer->mDataByteSize) {
        atomic_fetch_add_explicit(&r->empty, 1, memory_order_relaxed);
        return;
    }
    uint32_t stride = r->channels * sizeof(float);
    if (buffer->mNumberChannels != r->channels || buffer->mDataByteSize % stride ||
        buffer->mDataByteSize / stride > r->maxFrames) {
        atomic_fetch_add_explicit(&r->invalid, 1, memory_order_relaxed);
        return;
    }
    uint32_t frames = buffer->mDataByteSize / stride;
    uint64_t write = atomic_load_explicit(&r->writeIndex, memory_order_relaxed);
    uint64_t read = atomic_load_explicit(&r->readIndex, memory_order_acquire);
    uint64_t start = r->writeFrame;
    uint64_t offset = start % r->capacityFrames;
    if (offset + frames > r->capacityFrames) start += r->capacityFrames - offset;
    if (write - read >= r->slotCount ||
        (write != read && start + frames - r->startFrames[read % r->slotCount] > r->capacityFrames)) {
        atomic_fetch_add_explicit(&r->overruns, 1, memory_order_relaxed);
        return;
    }
    size_t slot = write % r->slotCount;
    float *dst = r->storage + (start % r->capacityFrames) * r->channels;
    memcpy(dst, buffer->mData, buffer->mDataByteSize);
    r->startFrames[slot] = start;
    r->writeFrame = start + frames;
    ProbePacket packet = {
        .overruns = atomic_load_explicit(&r->overruns, memory_order_relaxed),
        .hostTime = inputTime->mHostTime, .samples = dst, .frames = frames,
        .rateScalar = (inputTime->mFlags & kAudioTimeStampRateScalarValid) ? inputTime->mRateScalar : 0,
        .sampleTime = inputTime->mSampleTime, .hasSampleTime = (inputTime->mFlags & kAudioTimeStampSampleTimeValid) != 0
    };
    if (r->nominalRate > 0) {
        double rate = isfinite(packet.rateScalar) && packet.rateScalar > 0
            ? r->nominalRate / packet.rateScalar : r->actualRate;
        packet.durationNS = packet.frames * 1e9 / rate;
        if (packet.durationNS >= 1 && packet.durationNS <= 2e9) {
            uint64_t nanos = AudioConvertHostTimeToNanos(packet.hostTime);
            packet.endUS = nanos / 1000 + (uint64_t)((nanos % 1000 + packet.durationNS) / 1000);
            if (packet.endUS > atomic_load_explicit(&r->latestEndUS, memory_order_relaxed))
                atomic_store_explicit(&r->latestEndUS, packet.endUS, memory_order_relaxed);
        }
    }
    r->packets[slot] = packet;
    atomic_store_explicit(&r->writeIndex, write + 1, memory_order_release);
}

bool ProbeRingPeek(ProbeRing *r, ProbePacket *packet) {
    uint64_t read = atomic_load_explicit(&r->readIndex, memory_order_relaxed);
    if (read == atomic_load_explicit(&r->writeIndex, memory_order_acquire)) return false;
    *packet = r->packets[read % r->slotCount];
    return true;
}

void ProbeRingPop(ProbeRing *r) {
    atomic_fetch_add_explicit(&r->readIndex, 1, memory_order_release);
}

void ProbeRingSetRates(ProbeRing *r, double nominal, double actual) {
    r->nominalRate = nominal;
    r->actualRate = actual;
}

uint64_t ProbeRingLatestEndUS(ProbeRing *r) { return atomic_load(&r->latestEndUS); }
uint64_t ProbeRingDelivered(ProbeRing *r) { return atomic_load(&r->writeIndex); }
uint64_t ProbeRingCallbacks(ProbeRing *r) { return atomic_load(&r->callbacks); }
uint64_t ProbeRingEmpty(ProbeRing *r) { return atomic_load(&r->empty); }
uint64_t ProbeRingOverruns(ProbeRing *r) { return atomic_load(&r->overruns); }
uint64_t ProbeRingInvalidPackets(ProbeRing *r) { return atomic_load(&r->invalid); }

static OSStatus ProbeInputProc(AudioDeviceID device, const AudioTimeStamp *now,
                               const AudioBufferList *input, const AudioTimeStamp *inputTime,
                               AudioBufferList *output, const AudioTimeStamp *outputTime, void *context) {
    ProbeRingCopyInput(context, input, inputTime);
    return noErr;
}

OSStatus ProbeAttachIO(AudioDeviceID device, ProbeRing *ring, AudioDeviceIOProcID *io) {
    return AudioDeviceCreateIOProcID(device, ProbeInputProc, ring, io);
}
