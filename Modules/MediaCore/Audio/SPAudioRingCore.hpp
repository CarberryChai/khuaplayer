#pragma once

#include <mach/mach_time.h>
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <condition_variable>
#include <mutex>
#include <vector>

#include "SPAudioChannelMap.hpp"
#include "SPAudioPeak.hpp"
#include "SPTimeStretch.hpp"

namespace sp {

inline int64_t audioHostUs(uint64_t ticks) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    return (int64_t)(ticks * tb.numer / tb.denom / 1000);
}

struct AudioRingCore {
    static constexpr int kSampleRate = 48000;
    static constexpr int kMaxChannels = kSPAudioMaxChannels;
    static constexpr int kRingFrames = 24000;
    static constexpr int kHistFrames = 48000 * 3;
    // Ramp gain changes over 20 ms. The zero-lookahead limiter attacks immediately
    // and releases toward unity over at most 100 ms.
    static constexpr int kGainRampFrames = kSampleRate * 20 / 1000;
    static constexpr float kLimiterCeiling = 1.0f;
    static constexpr float kLimiterReleaseStep = 1.0f / (kSampleRate * 0.100f);

    struct Ring {
        float *buf = nullptr;
        std::atomic<int64_t> readIdx{0};
        std::atomic<int64_t> writeIdx{0};
    };

    struct RateSegment {
        int64_t outStart;
        int64_t inStart;
        double rate;
    };

    Ring ring;
    std::atomic<int64_t> playedFrames{0};
    std::atomic<bool> running{false};
    std::atomic<bool> startRequested{false};
    std::atomic<bool> desiredRunning{false};
    std::atomic<bool> writeAbort{false};
    std::atomic<bool> dead{false};
    std::atomic<int32_t> epoch{0};
    std::atomic<int64_t> discardUpTo{-1};
    std::atomic<bool> ready{false};

    std::mutex spaceMtx;
    std::condition_variable spaceCv;
    std::mutex publishMtx;

    double rate = 1.0;
    float *rateScratch = nullptr;
    float resamplePos = 0.0f;
    SPTimeStretcher *stretch = nullptr;
    bool stretchActive = false;

    float *hist = nullptr;
    int64_t histTotal = 0;
    std::vector<RateSegment> segments;

    std::atomic<bool> switchPending{false};
    std::atomic<uint32_t> switchSeq{0};
    std::atomic<uint32_t> switchAppliedSeq{0};
    std::atomic<int64_t> switchPlayedFrame{-1};
    double switchRate = 1.0;
    std::atomic<int32_t> lastRenderFrames{0};
    bool regenerating = false;
    int32_t lastSeenEpoch = 0;

    std::atomic<float> targetGain{1.0f};
    float gainCurrent = 0.0f; // Fade in the first start as well.
    float gainTargetSnapshot = 1.0f;
    float gainStep = 1.0f / kGainRampFrames;
    int32_t gainRampRemaining = kGainRampFrames;
    float limiterGain = 1.0f;
    int32_t dspEpoch = 0;
    std::atomic<uint32_t> dspStartGeneration{0};
    uint32_t dspStartSeen = 0;

    std::atomic<uint32_t> clkSeq{0};
    std::atomic<int64_t> clkHostUs{0};
    std::atomic<int64_t> clkFramesStart{0};
    std::atomic<int32_t> clkFramesReal{0};
    std::atomic<int64_t> clkReadIdx{0};

    std::atomic<int> channels{2};
    int writerCh = 0;

    AudioRingCore() {
        ring.buf = (float *)std::calloc((size_t)kRingFrames * kMaxChannels, sizeof(float));
    }

    ~AudioRingCore() {
        releaseSessionScratch();
        std::free(ring.buf);
        ring.buf = nullptr;
    }

    AudioRingCore(const AudioRingCore &) = delete;
    AudioRingCore &operator=(const AudioRingCore &) = delete;

    void releaseSessionScratch() {
        std::free(rateScratch);
        rateScratch = nullptr;
        std::free(hist);
        hist = nullptr;
        delete stretch;
        stretch = nullptr;
        stretchActive = false;
        histTotal = 0;
        resamplePos = 0.0f;
        regenerating = false;
        writerCh = 0;
    }

    void resetInvalidateSettingChannels(int newChannels) {
        {
            std::lock_guard<std::mutex> lk(publishMtx);
            epoch.fetch_add(1);
            writeAbort.store(false);
            discardUpTo.store(ring.writeIdx.load(std::memory_order_acquire),
                              std::memory_order_release);
            segments.clear();
            switchPending.store(false);
            switchAppliedSeq.store(switchSeq.load());
            switchPlayedFrame.store(-1);
            if (newChannels > 0) channels.store(newChannels, std::memory_order_release);
        }
        spaceCv.notify_all();
    }

    void requestRate(double newRateReq) {
        const double newRate = (newRateReq > 0.05 && newRateReq <= 5.0) ? newRateReq : 1.0;
        {
            std::lock_guard<std::mutex> lk(publishMtx);
            switchRate = newRate;
            switchSeq.fetch_add(1, std::memory_order_acq_rel);
            switchPending.store(true, std::memory_order_release);
        }
        spaceCv.notify_all();
    }

    bool rateSwitchPending() const {
        return switchAppliedSeq.load(std::memory_order_acquire) !=
               switchSeq.load(std::memory_order_acquire);
    }

    int64_t rateSwitchPlayedFrame() const {
        return switchPlayedFrame.load(std::memory_order_acquire);
    }

    void abortWrites() {
        writeAbort.store(true);
        spaceCv.notify_all();
    }

    void markSetupFailed() {
        dead.store(true);
        spaceCv.notify_all();
    }

    void setVolume(float volume) {
        if (!std::isfinite(volume)) return;
        if (volume < 0.0f) volume = 0.0f;
        if (volume > 5.0f) volume = 5.0f;
        targetGain.store(volume, std::memory_order_release);
    }

    int64_t clockFrames() const {
        for (int i = 0; i < 8; i++) {
            uint32_t s1 = clkSeq.load(std::memory_order_acquire);
            if (s1 & 1) continue;
            int64_t hostUs = clkHostUs.load(std::memory_order_relaxed);
            int64_t start = clkFramesStart.load(std::memory_order_relaxed);
            int32_t real = clkFramesReal.load(std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_acquire);
            if (clkSeq.load(std::memory_order_relaxed) != s1) continue;
            if (hostUs <= 0) break;
            int64_t adv = (audioHostUs(mach_absolute_time()) - hostUs) * kSampleRate / 1000000;
            if (adv < 0) adv = 0;
            if (adv > real) adv = real;
            return start + adv;
        }
        return playedFrames.load();
    }

    void snapshotReadIdx(int64_t *outReadIdx, int64_t *outPlayed) const {
        for (int i = 0; i < 8; i++) {
            uint32_t s1 = clkSeq.load(std::memory_order_acquire);
            if (s1 & 1) continue;
            int64_t r = clkReadIdx.load(std::memory_order_relaxed);
            int64_t p = clkFramesStart.load(std::memory_order_relaxed) +
                        clkFramesReal.load(std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_acquire);
            if (clkSeq.load(std::memory_order_relaxed) != s1) continue;
            *outReadIdx = r;
            *outPlayed = p;
            return;
        }
        *outReadIdx = ring.readIdx.load(std::memory_order_acquire);
        *outPlayed = playedFrames.load(std::memory_order_relaxed);
    }

    int64_t bufferedFrames() const {
        int64_t r = ring.readIdx.load(std::memory_order_acquire);
        int64_t disc = discardUpTo.load(std::memory_order_acquire);
        if (disc > r) r = disc;
        int64_t d = ring.writeIdx.load(std::memory_order_acquire) - r;
        return d > 0 ? d : 0;
    }

    // Real-time audio callback entry point: lock-free, allocation-free.
    void renderInterleaved(float *out, uint32_t frames, int ch, uint64_t hostTicks) {
        lastRenderFrames.store((int32_t)frames, std::memory_order_relaxed);
        int64_t readIdx = ring.readIdx.load(std::memory_order_acquire);
        int64_t writeIdx = ring.writeIdx.load(std::memory_order_acquire);

        int64_t disc = discardUpTo.load(std::memory_order_acquire);
        if (disc > readIdx) {
            readIdx = disc > writeIdx ? writeIdx : disc;
            ring.readIdx.store(readIdx, std::memory_order_release);
        }
        int32_t available = (int32_t)(writeIdx - readIdx);
        int32_t n = (available > (int32_t)frames) ? (int32_t)frames : available;
        if (n < 0) n = 0;

        if (n > 0) {
            int32_t start = (int32_t)(readIdx % kRingFrames);
            int32_t first = (n < kRingFrames - start) ? n : (kRingFrames - start);
            std::memcpy(out, &ring.buf[(size_t)start * ch], (size_t)first * ch * sizeof(float));
            if (n > first) {
                std::memcpy(out + (size_t)first * ch, ring.buf, (size_t)(n - first) * ch * sizeof(float));
            }
        }
        if (n < (int32_t)frames) {
            std::memset(out + (size_t)n * ch, 0, (size_t)(frames - n) * ch * sizeof(float));
        }

        int32_t curDspEpoch = epoch.load(std::memory_order_acquire);
        uint32_t curDspStart = dspStartGeneration.load(std::memory_order_acquire);
        float requestedGain = targetGain.load(std::memory_order_relaxed);
        if (curDspEpoch != dspEpoch || curDspStart != dspStartSeen) {
            dspEpoch = curDspEpoch;
            dspStartSeen = curDspStart;
            gainCurrent = 0.0f;
            limiterGain = 1.0f;
            gainTargetSnapshot = requestedGain;
            gainRampRemaining = kGainRampFrames;
            gainStep = requestedGain / kGainRampFrames;
        } else if (requestedGain != gainTargetSnapshot) {
            gainTargetSnapshot = requestedGain;
            gainRampRemaining = kGainRampFrames;
            gainStep = (requestedGain - gainCurrent) / kGainRampFrames;
        }

        bool unityBypass = gainRampRemaining == 0 &&
                           gainCurrent == 1.0f &&
                           limiterGain == 1.0f;
        if (unityBypass) {
            const size_t total = (size_t)frames * ch;
            unityBypass = audioBlockWithinCeiling(out, total, kLimiterCeiling);
        }
        if (!unityBypass) {
            if (gainRampRemaining == 0 && gainCurrent == 0.0f && limiterGain == 1.0f) {
                std::memset(out, 0, (size_t)frames * ch * sizeof(float));
            } else {
                for (uint32_t i = 0; i < frames; i++) {
                    if ((int32_t)i < n && gainRampRemaining > 0) {
                        gainCurrent += gainStep;
                        if (--gainRampRemaining == 0) {
                            gainCurrent = gainTargetSnapshot;
                        }
                    }

                    float gain = gainCurrent;
                    float *fr = out + (size_t)i * ch;

                    float peak = 0.0f;
                    for (int c = 0; c < ch; c++) {
                        float v = fr[c] * gain;
                        if (!std::isfinite(v)) v = 0.0f;
                        fr[c] = v;
                        peak = std::fmax(peak, std::fabs(v));
                    }
                    float required = 1.0f;
                    if (peak > kLimiterCeiling) required = kLimiterCeiling / peak;
                    if (required < limiterGain) {
                        limiterGain = required;
                    } else if (limiterGain < required) {
                        limiterGain += kLimiterReleaseStep;
                        if (limiterGain > required) limiterGain = required;
                    }
                    const float lg = limiterGain;
                    for (int c = 0; c < ch; c++) fr[c] *= lg;
                }
            }
        }
        ring.readIdx.store(readIdx + n, std::memory_order_release);

        {
            int64_t pre = playedFrames.load(std::memory_order_relaxed);
            uint32_t s = clkSeq.load(std::memory_order_relaxed);
            clkSeq.store(s + 1, std::memory_order_relaxed);
            std::atomic_thread_fence(std::memory_order_release);
            clkHostUs.store(audioHostUs(hostTicks), std::memory_order_relaxed);
            clkFramesStart.store(pre, std::memory_order_relaxed);
            clkFramesReal.store(n, std::memory_order_relaxed);
            clkReadIdx.store(readIdx + n, std::memory_order_relaxed);
            clkSeq.store(s + 2, std::memory_order_release);
        }

        playedFrames.fetch_add(n, std::memory_order_relaxed);
    }

    int adoptWriterChannels(int ch) {
        if (writerCh == ch) return ch;
        std::free(hist);
        hist = nullptr;
        std::free(rateScratch);
        rateScratch = nullptr;
        delete stretch;
        stretch = nullptr;
        stretchActive = false;
        histTotal = 0;
        resamplePos = 0.0f;
        writerCh = ch;
        return ch;
    }

    int writerChannels() {
        return writerCh ? writerCh : adoptWriterChannels(channels.load(std::memory_order_acquire));
    }

    void noteSegmentForRateIfNeededAtInput(int64_t packetInStart) {
        std::lock_guard<std::mutex> lk(publishMtx);
        if (!segments.empty() && segments.back().rate == rate) return;
        int64_t pending = (stretchActive && stretch) ? stretch->pendingInputFrames() : 0;
        segments.push_back({ring.writeIdx.load(std::memory_order_relaxed),
                            packetInStart - pending, rate});
        while (segments.size() > 64) segments.erase(segments.begin());
    }

    bool writeRaw(const float *data, int count, int32_t expectedEpoch) {
        int written = 0;
        const int ch = writerChannels();
        if (ch != channels.load(std::memory_order_acquire)) return false;
        while (written < count) {
            if (dead.load() || writeAbort.load() || epoch.load() != expectedEpoch) return false;
            if (switchPending.load(std::memory_order_acquire)) return false;
            int64_t w = ring.writeIdx.load(std::memory_order_relaxed);
            int64_t r = ring.readIdx.load(std::memory_order_acquire);

            int64_t disc = discardUpTo.load(std::memory_order_acquire);
            if (disc > r && !running.load(std::memory_order_acquire)) r = disc;
            int64_t occ = w - r;
            if (occ < 0) occ = 0;
            if (occ > kRingFrames) occ = kRingFrames;
            int32_t space = kRingFrames - 1 - (int32_t)occ;
            if (space <= 0) {
                int32_t need = count - written;
                if (need > kRingFrames / 2) need = kRingFrames / 2;
                int64_t waitMs = need / 48 + 1;
                if (waitMs < 10) waitMs = 10;
                if (waitMs > 250) waitMs = 250;
                std::unique_lock<std::mutex> lock(spaceMtx);
                spaceCv.wait_for(lock, std::chrono::milliseconds(waitMs));
                continue;
            }
            int32_t n = count - written;
            if (n > space) n = space;

            int32_t start = (int32_t)(w % kRingFrames);
            int32_t first = (n < kRingFrames - start) ? n : (kRingFrames - start);
            std::memcpy(&ring.buf[(size_t)start * ch], data + (size_t)written * ch, (size_t)first * ch * sizeof(float));
            if (n > first) {
                std::memcpy(ring.buf, data + (size_t)(written + first) * ch, (size_t)(n - first) * ch * sizeof(float));
            }

            {
                std::lock_guard<std::mutex> lk(publishMtx);
                if (epoch.load() != expectedEpoch) return false;
                if (ch != channels.load(std::memory_order_relaxed)) return false;
                if (switchPending.load(std::memory_order_acquire)) return false;
                ring.writeIdx.store(w + n, std::memory_order_release);
            }
            written += n;
        }
        return true;
    }

    bool emitInput(const float *data, int count, int32_t expectedEpoch, bool pitchShift) {
        const int ch = writerChannels();
        if (rate == 1.0) {
            if (stretchActive) {
                bool ok = true;
                stretch->flushRaw([&](const float *out, int n) {
                    ok = ok && writeRaw(out, n, expectedEpoch);
                    return ok;
                });
                stretchActive = false;
                if (!ok) return false;
            }
            bool ok = writeRaw(data, count, expectedEpoch);
            if (stretch) stretch->primeTail(data, count);
            return ok;
        }
        if (!pitchShift) {
            if (!stretch) stretch = new SPTimeStretcher(ch, kSampleRate);
            stretch->setRate(rate);
            stretchActive = true;
            bool ok = true;
            stretch->process(data, count, [&](const float *out, int n) {
                ok = writeRaw(out, n, expectedEpoch);
                return ok;
            });
            return ok;
        }

        int outCount = (int)ceilf((count - resamplePos) / (float)rate);
        if (outCount <= 0) {
            resamplePos -= (float)count;
            return true;
        }
        const int chunk = 4096;
        if (!rateScratch) {
            rateScratch = (float *)std::malloc((size_t)chunk * ch * sizeof(float));
            if (!rateScratch) return false;
        }
        float *tmp = rateScratch;
        int produced = 0;
        while (produced < outCount) {
            int n = (outCount - produced > chunk) ? chunk : outCount - produced;
            float *out = tmp;
            for (int i = 0; i < n; i++) {
                float pos = resamplePos + (produced + i) * (float)rate;
                int p0 = (int)pos;
                int p1 = p0 + 1;
                float frac = pos - p0;
                if (p1 >= count) p1 = count - 1;
                if (p1 < 0) p1 = 0;
                if (p0 < 0) p0 = 0;
                if (p0 >= count) p0 = count - 1;
                for (int c = 0; c < ch; c++) {
                    float v0 = data[(size_t)p0 * ch + c];
                    float v1 = data[(size_t)p1 * ch + c];
                    out[(size_t)i * ch + c] = v0 + (v1 - v0) * frac;
                }
            }
            if (!writeRaw(tmp, n, expectedEpoch)) return false;
            produced += n;
        }
        resamplePos = resamplePos + outCount * (float)rate - count;
        return true;
    }

    void applyPendingRateSwitchWithEpoch(int32_t expectedEpoch, bool pitchShift) {
        while (switchPending.exchange(false, std::memory_order_acq_rel)) {
            double newRate;
            uint32_t seq;
            int64_t inPos = -1, outPos = 0, r = 0;
            {
                std::lock_guard<std::mutex> lk(publishMtx);
                if (epoch.load() != expectedEpoch) {
                    if (switchAppliedSeq.load(std::memory_order_acquire) !=
                        switchSeq.load(std::memory_order_acquire)) {
                        switchPending.store(true, std::memory_order_release);
                    }
                    return;
                }
                newRate = switchRate;
                seq = switchSeq.load(std::memory_order_acquire);
                const int64_t w = ring.writeIdx.load(std::memory_order_acquire);

                int64_t clkR = 0, clkPlayed = 0;
                snapshotReadIdx(&clkR, &clkPlayed);
                const int64_t disc = discardUpTo.load(std::memory_order_acquire);
                int64_t base = std::max(clkR, disc);
                if (base > w) base = w;

                r = std::max(ring.readIdx.load(std::memory_order_acquire), base);
                if (r > w) r = w;
                int64_t margin = 0;
                if (running.load(std::memory_order_acquire)) {
                    int32_t blk = lastRenderFrames.load(std::memory_order_relaxed);
                    if (blk <= 0) blk = 1024;
                    margin = 2 * (int64_t)blk + 256;
                }
                outPos = r + margin;
                if (outPos > w) outPos = w;

                if (outPos < w) ring.writeIdx.store(outPos, std::memory_order_release);
                for (size_t i = segments.size(); i > 0; i--) {
                    const RateSegment &seg = segments[i - 1];
                    if (seg.outStart <= outPos) {
                        inPos = seg.inStart + (int64_t)llround((double)(outPos - seg.outStart) * seg.rate);
                        break;
                    }
                }
                while (!segments.empty() && segments.back().outStart >= outPos && outPos < w) {
                    segments.pop_back();
                }

                switchPlayedFrame.store(clkPlayed + (outPos - base), std::memory_order_release);
                switchAppliedSeq.store(seq, std::memory_order_release);
            }
            rate = newRate;
            resamplePos = 0.0f;
            if (stretch) stretch->reset();
            stretchActive = false;
            if (inPos < 0) {
                noteSegmentForRateIfNeededAtInput(histTotal);
                continue;
            }
            const int64_t oldest = std::max<int64_t>(0, histTotal - kHistFrames);
            if (inPos < oldest) inPos = oldest;
            if (inPos > histTotal) inPos = histTotal;

            const int ch = writerChannels();
            if (newRate != 1.0 && !pitchShift) {
                if (!stretch) stretch = new SPTimeStretcher(ch, kSampleRate);
                if (inPos > oldest && hist) {
                    const int ov = stretch->overlapFrames();
                    int64_t from = std::max<int64_t>(oldest, inPos - ov);
                    int64_t n = inPos - from;
                    int64_t pos = from % kHistFrames;
                    int64_t first = std::min<int64_t>(n, kHistFrames - pos);
                    stretch->primeTail(hist + pos * ch, (int)first);
                    if (n > first) stretch->primeTail(hist, (int)(n - first));
                }
            }
            {
                std::lock_guard<std::mutex> lk(publishMtx);
                if (epoch.load() != expectedEpoch) return;
                segments.push_back({outPos, inPos, rate});
            }
            regenerating = true;
            bool ok = hist != nullptr;
            for (int64_t pos = inPos; pos < histTotal && ok; ) {
                int64_t off = pos % kHistFrames;
                int n = (int)std::min<int64_t>({(int64_t)4096, histTotal - pos, kHistFrames - off});
                ok = emitInput(hist + off * ch, n, expectedEpoch, pitchShift);
                pos += n;
                if (switchPending.load(std::memory_order_acquire)) break;
            }
            regenerating = false;
        }
    }

    void servicePendingRateSwitchWithEpoch(int32_t expectedEpoch, bool pitchShift) {
        if (dead.load() || !switchPending.load(std::memory_order_acquire)) return;
        if (expectedEpoch != epoch.load()) return;
        if (expectedEpoch != lastSeenEpoch) {
            lastSeenEpoch = expectedEpoch;
            resamplePos = 0.0f;
            if (stretch) stretch->reset();
            stretchActive = false;
            histTotal = 0;
        }
        applyPendingRateSwitchWithEpoch(expectedEpoch, pitchShift);
    }

    void drainStretchAtEOFWithEpoch(int32_t expectedEpoch) {
        if (dead.load() || expectedEpoch != epoch.load() || !stretchActive || !stretch) return;
        stretch->finish([&](const float *out, int n) {
            return writeRaw(out, n, expectedEpoch);
        });
        stretchActive = false;
    }

    bool writePCM(const float *data, int count, int chIn, double reqRate,
                  int32_t expectedEpoch, bool pitchShift) {
        if (count <= 0 || dead.load()) return false;
        if (chIn != channels.load(std::memory_order_acquire)) return false;
        int32_t curEpoch = epoch.load();
        if (curEpoch != expectedEpoch) return false;
        const int ch = adoptWriterChannels(chIn);
        if (curEpoch != lastSeenEpoch) {
            lastSeenEpoch = curEpoch;
            resamplePos = 0.0f;
            if (stretch) stretch->reset();
            stretchActive = false;
            histTotal = 0;
        }
        if (switchPending.load(std::memory_order_acquire)) {
            applyPendingRateSwitchWithEpoch(curEpoch, pitchShift);
            if (epoch.load() != curEpoch) return false;
        }
        const int64_t packetInStart = histTotal;

        if (!hist) {
            hist = (float *)std::calloc((size_t)kHistFrames * ch, sizeof(float));
            if (!hist) return false;
        }
        {
            const float *src = data;
            int keep = count;
            if (keep > kHistFrames) {
                src += (size_t)(keep - kHistFrames) * ch;
                keep = kHistFrames;
            }
            int64_t pos = (histTotal + (count - keep)) % kHistFrames;
            int first = (int)std::min<int64_t>(keep, kHistFrames - pos);
            std::memcpy(hist + pos * ch, src, (size_t)first * ch * sizeof(float));
            if (keep > first) {
                std::memcpy(hist, src + (size_t)first * ch,
                            (size_t)(keep - first) * ch * sizeof(float));
            }
            histTotal += count;
        }

        {
            std::lock_guard<std::mutex> lk(publishMtx);
            if (switchSeq.load(std::memory_order_acquire) != 0) reqRate = switchRate;
        }
        rate = (reqRate > 0.05 && reqRate <= 5.0) ? reqRate : 1.0;
        noteSegmentForRateIfNeededAtInput(packetInStart);
        if (!emitInput(data, count, curEpoch, pitchShift)) {
            applyPendingRateSwitchWithEpoch(curEpoch, pitchShift);
        }
        return true;
    }
};

} // namespace sp
