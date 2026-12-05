#include "SPAudioOutput.h"
#import <AudioToolbox/AudioToolbox.h>
#import <AudioUnit/AudioUnit.h>
#import <CoreAudio/CoreAudio.h>
#include <mach/mach_time.h>
#include <mutex>
#include <vector>
#include "SPRuntimeGates.hpp"
#include "SPAudioRingCore.hpp"

@interface SPAudioOutput () {
    AudioUnit _unit;
    sp::AudioRingCore _core;
    std::mutex _layoutMtx;
    sp::AudioOutputLayout _negotiated;
    sp::AudioOutputLayout _applied;
    bool _negotiatedOnce;
    bool _appliedOnce;
    bool _layoutPending;
    AudioDeviceID _boundDevice;
    bool _listenerInstalled;
    AudioObjectPropertyListenerBlock _devListener;
    bool _mapInstalled;
    bool _unitBroken;
}
@end

@implementation SPAudioOutput

- (instancetype)init {
    self = [super init];
    if (self) {
        _unit = NULL;
        _negotiatedOnce = false;
        _appliedOnce = false;
        _layoutPending = false;
        _boundDevice = kAudioObjectUnknown;
        _listenerInstalled = false;
        _devListener = nil;
        _mapInstalled = false;
        _unitBroken = false;
        sp::initStereo(&_negotiated, 0);
        sp::initStereo(&_applied, 0);
    }
    return self;
}

- (void)dealloc {
    [self stop];
    [self removeDeviceListener];
    if (_unit) {
        AudioUnitUninitialize(_unit);
        AudioComponentInstanceDispose(_unit);
    }
    _core.releaseSessionScratch();
}

// Ownership handoff, not a concurrent trim: core callers hold the lifecycle
// lock, have joined the sole PCM writer, and have cancelled AudioUnit playback.
// The ring/clock/rate request authority and prewarmed unit deliberately survive.
- (void)releaseSessionScratch {
    // setup may briefly finish a previously accepted start after stop returns,
    // then immediately undo it on seeing desiredRunning=false. Its render path
    // never reads these writer-only buffers; do not assert that transient state.
    NSAssert(!_core.desiredRunning.load(), @"Session scratch requires a stop request");
    _core.releaseSessionScratch();
}

static bool spPitchShiftResampler(void) {
    static const bool on = spAutomation() && getenv("SP_AUDIO_PITCHSHIFT") != nullptr;
    return on;
}

#pragma mark - Audio device discovery

static AudioDeviceID spDefaultOutputDevice(void) {
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDefaultOutputDevice,
                                     kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain };
    AudioDeviceID dev = kAudioObjectUnknown;
    UInt32 sz = sizeof(dev);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &sz, &dev) != noErr) {
        return kAudioObjectUnknown;
    }
    return dev;
}

static UInt32 spDeviceOutputChannels(AudioDeviceID dev) {
    AudioObjectPropertyAddress a = { kAudioDevicePropertyStreamConfiguration,
                                     kAudioObjectPropertyScopeOutput,
                                     kAudioObjectPropertyElementMain };
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, NULL, &sz) != noErr || sz < sizeof(AudioBufferList)) return 0;
    std::vector<uint8_t> raw(sz);
    AudioBufferList *abl = (AudioBufferList *)raw.data();
    if (AudioObjectGetPropertyData(dev, &a, 0, NULL, &sz, abl) != noErr) return 0;
    UInt32 n = 0;
    for (UInt32 i = 0; i < abl->mNumberBuffers; i++) n += abl->mBuffers[i].mNumberChannels;
    return n;
}

static std::vector<uint32_t> spDeviceOutputLabels(AudioDeviceID dev, UInt32 channels) {
    std::vector<uint32_t> labels(channels, (uint32_t)kAudioChannelLabel_Unknown);
    AudioObjectPropertyAddress a = { kAudioDevicePropertyPreferredChannelLayout,
                                     kAudioObjectPropertyScopeOutput,
                                     kAudioObjectPropertyElementMain };
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(dev, &a, 0, NULL, &sz) != noErr || sz < sizeof(AudioChannelLayout)) {
        return labels;
    }
    std::vector<uint8_t> raw(sz);
    AudioChannelLayout *acl = (AudioChannelLayout *)raw.data();
    if (AudioObjectGetPropertyData(dev, &a, 0, NULL, &sz, acl) != noErr) return labels;
    auto fromDescriptions = [&](const AudioChannelLayout *l) {
        UInt32 n = l->mNumberChannelDescriptions;
        if (n > channels) n = channels;
        for (UInt32 i = 0; i < n; i++) labels[i] = l->mChannelDescriptions[i].mChannelLabel;
    };
    if (acl->mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelDescriptions) {
        fromDescriptions(acl);
    } else if (acl->mChannelLayoutTag == kAudioChannelLayoutTag_UseChannelBitmap) {
        UInt32 idx = 0;
        for (UInt32 b = 0; b < 18 && idx < channels; b++) {
            if (acl->mChannelBitmap & (1u << b)) labels[idx++] = b + 1;
        }
    } else {
        AudioChannelLayoutTag tag = acl->mChannelLayoutTag;
        UInt32 esz = 0;
        if (AudioFormatGetPropertyInfo(kAudioFormatProperty_ChannelLayoutForTag,
                                       sizeof(tag), &tag, &esz) == noErr && esz >= sizeof(AudioChannelLayout)) {
            std::vector<uint8_t> eraw(esz);
            AudioChannelLayout *el = (AudioChannelLayout *)eraw.data();
            if (AudioFormatGetProperty(kAudioFormatProperty_ChannelLayoutForTag,
                                       sizeof(tag), &tag, &esz, el) == noErr) {
                fromDescriptions(el);
            }
        }
    }
    return labels;
}

static AudioDeviceID spFindOutputDeviceByName(const char *needle) {
    if (!needle || !*needle) return kAudioObjectUnknown;
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDevices,
                                     kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain };
    UInt32 sz = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, NULL, &sz) != noErr || !sz) {
        return kAudioObjectUnknown;
    }
    std::vector<AudioDeviceID> devs(sz / sizeof(AudioDeviceID));
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &sz, devs.data()) != noErr) {
        return kAudioObjectUnknown;
    }
    for (AudioDeviceID d : devs) {
        if (spDeviceOutputChannels(d) == 0) continue;
        for (AudioObjectPropertySelector sel : { (AudioObjectPropertySelector)kAudioObjectPropertyName,
                                                 (AudioObjectPropertySelector)kAudioDevicePropertyDeviceUID }) {
            AudioObjectPropertyAddress na = { sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
            CFStringRef str = NULL;
            UInt32 ssz = sizeof(str);
            if (AudioObjectGetPropertyData(d, &na, 0, NULL, &ssz, &str) != noErr || !str) continue;
            NSString *ns = CFBridgingRelease(str);
            if ([ns rangeOfString:[NSString stringWithUTF8String:needle]].location != NSNotFound) return d;
        }
    }
    return kAudioObjectUnknown;
}

#pragma mark - Setup

- (void)negotiateLayoutLocked {
    if (!_negotiatedOnce) {
#if SP_INTERNAL_BUILD && !SP_APP_STORE
        const char *devName = spAutomation() ? getenv("SP_AUDIO_DEVICE") : nullptr;
        if (devName) _boundDevice = spFindOutputDeviceByName(devName);
#endif
    }
    AudioDeviceID dev = _boundDevice != kAudioObjectUnknown ? _boundDevice : spDefaultOutputDevice();
    sp::AudioOutputLayout L;
    sp::initStereo(&L, 0);
    if (dev != kAudioObjectUnknown) {
        const UInt32 devCh = spDeviceOutputChannels(dev);
        const char *forced = nullptr;
#if SP_INTERNAL_BUILD && !SP_APP_STORE
        forced = spAutomation() ? getenv("SP_AUDIO_LAYOUT") : nullptr;
#endif
        if (forced) {
            sp::resolvePositionalLayout(forced, (int)devCh, &L);
        } else if (devCh >= 6) {
            std::vector<uint32_t> labels = spDeviceOutputLabels(dev, devCh);
            sp::resolveOutputLayout(labels.data(), (int)labels.size(), &L);
        } else {
            sp::initStereo(&L, (int)devCh);
        }
    }
    _negotiated = L;
    _negotiatedOnce = true;
    if (!_appliedOnce) {
        _core.channels.store(L.channels, std::memory_order_release);
        _layoutPending = false;
    } else {
        _layoutPending = (L != _applied) || _unitBroken;
    }
}

- (BOOL)configureUnitFormat:(const sp::AudioOutputLayout &)L {
    AudioStreamBasicDescription asbd = {};
    asbd.mSampleRate = sp::AudioRingCore::kSampleRate;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    asbd.mChannelsPerFrame = (UInt32)L.channels;
    asbd.mBitsPerChannel = 32;
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = (UInt32)L.channels * sizeof(float);
    asbd.mBytesPerPacket = asbd.mBytesPerFrame;
    if (AudioUnitSetProperty(_unit, kAudioUnitProperty_StreamFormat,
                             kAudioUnitScope_Input, 0, &asbd, sizeof(asbd)) != noErr) {
        return NO;
    }
    return [self installChannelMap:L];
}

- (BOOL)installChannelMap:(const sp::AudioOutputLayout &)L {
    if (L.deviceChannels <= 0) return YES;
    if (!L.useMap && !_mapInstalled) return YES;
    int n = L.deviceChannels < sp::kSPAudioMaxDeviceChannels ? L.deviceChannels
                                                             : sp::kSPAudioMaxDeviceChannels;
    std::vector<SInt32> map((size_t)n, -1);
    if (L.useMap) {
        for (int i = 0; i < n; i++) map[(size_t)i] = L.map[(size_t)i];
    } else {
        for (int i = 0; i < n && i < 2; i++) map[(size_t)i] = i;
    }
    OSStatus st = AudioUnitSetProperty(_unit, kAudioOutputUnitProperty_ChannelMap,
                                       kAudioUnitScope_Output, 0, map.data(),
                                       (UInt32)(map.size() * sizeof(SInt32)));
    if (st != noErr) {
        if (spDebug()) NSLog(@"[Audio] 声道映射表设置失败 %d（布局 %s，设备 %d 路）", (int)st, L.name(), L.deviceChannels);
        return !L.useMap;
    }
    _mapInstalled = true;
    return YES;
}

- (void)installDeviceListener {
    if (_listenerInstalled || _boundDevice != kAudioObjectUnknown) return;
    __weak SPAudioOutput *weakSelf = self;
    _devListener = ^(UInt32 n, const AudioObjectPropertyAddress *addrs) {
        (void)n; (void)addrs;
        [weakSelf handleDefaultDeviceChanged];
    };
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDefaultOutputDevice,
                                     kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain };
    if (AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &a,
                                            dispatch_get_main_queue(), _devListener) == noErr) {
        _listenerInstalled = true;
    } else {
        _devListener = nil;
    }
}

- (void)removeDeviceListener {
    if (!_listenerInstalled) return;
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDefaultOutputDevice,
                                     kAudioObjectPropertyScopeGlobal,
                                     kAudioObjectPropertyElementMain };
    AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &a,
                                           dispatch_get_main_queue(), _devListener);
    _listenerInstalled = false;
    _devListener = nil;
}

- (void)handleDefaultDeviceChanged {
    bool pending = false, reapply = false;
    sp::AudioOutputLayout applied;
    {
        std::lock_guard<std::mutex> lk(_layoutMtx);
        [self negotiateLayoutLocked];
        pending = _layoutPending;
        reapply = !pending && _appliedOnce && _applied.useMap;
        applied = _applied;
    }
    if (spDebug()) {
        NSLog(@"[Audio] 默认输出设备变化：协商=%s（%d 路设备）%@", _negotiated.name(),
              _negotiated.deviceChannels, pending ? @"→ 待重配" : @"→ 布局不变");
    }
    if (pending) {
        void (^h)(void) = self.outputLayoutChangeHandler;
        if (h) h();
        else [self applyPendingOutputLayout];
    } else if (reapply && _core.ready.load() && _unit) {
        [self installChannelMap:applied];
    }
}

- (BOOL)setup {
    (void)sp::audioHostUs(0);
    sp::AudioOutputLayout layout;
    {
        std::lock_guard<std::mutex> lk(_layoutMtx);
        if (!_negotiatedOnce) [self negotiateLayoutLocked];
        layout = _negotiated;
    }
    AudioComponentDescription desc = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = _boundDevice != kAudioObjectUnknown ? kAudioUnitSubType_HALOutput
                                                                 : kAudioUnitSubType_DefaultOutput,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
    };
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp) return NO;
    if (AudioComponentInstanceNew(comp, &_unit) != noErr) { _unit = NULL; return NO; }

    auto fail = [self]() -> BOOL {
        AudioComponentInstanceDispose(self->_unit);
        self->_unit = NULL;
        return NO;
    };
    if (_boundDevice != kAudioObjectUnknown) {
        if (AudioUnitSetProperty(_unit, kAudioOutputUnitProperty_CurrentDevice,
                                 kAudioUnitScope_Global, 0, &_boundDevice, sizeof(_boundDevice)) != noErr) {
            return fail();
        }
    }

    if (![self configureUnitFormat:layout]) {
        sp::initStereo(&layout, layout.deviceChannels);
        if (![self configureUnitFormat:layout]) return fail();
    }

    AURenderCallbackStruct cb = { renderCallback, (__bridge void *)self };
    if (AudioUnitSetProperty(_unit, kAudioUnitProperty_SetRenderCallback,
                             kAudioUnitScope_Global, 0, &cb, sizeof(cb)) != noErr) {
        return fail();
    }
    if (AudioUnitInitialize(_unit) != noErr) return fail();
    // Apply all user volume in the render callback and keep the HAL at unity.
    if (AudioUnitSetParameter(_unit, kHALOutputParam_Volume,
                              kAudioUnitScope_Global, 0, 1.0f, 0) != noErr) {
        AudioUnitUninitialize(_unit);
        return fail();
    }
    bool pendingAfterSetup = false;
    {
        std::lock_guard<std::mutex> lk(_layoutMtx);
        if (layout.channels != _core.channels.load(std::memory_order_acquire)) {
            _core.resetInvalidateSettingChannels(layout.channels);
        }
        _applied = layout;
        _appliedOnce = true;
        [self negotiateLayoutLocked];
        pendingAfterSetup = _layoutPending;
    }
    if (spDebug()) {
        NSLog(@"[Audio] 输出布局：%s（%d 路 → 设备 %d 路%@）", layout.name(), layout.channels,
              layout.deviceChannels, _boundDevice != kAudioObjectUnknown ? @"，SP_AUDIO_DEVICE 绑定" : @"");
    }
    _core.ready.store(true);

    if (_core.startRequested.exchange(false)) {
        if (!_core.running.load()) {
            _core.dspStartGeneration.fetch_add(1, std::memory_order_release);
            if (AudioOutputUnitStart(_unit) == noErr) {
                _core.running.store(true);
            }
        }
        if (!_core.desiredRunning.load() && _core.running.load()) {
            AudioOutputUnitStop(_unit);
            _core.running.store(false);
        }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        [self installDeviceListener];
        if (pendingAfterSetup) [self handleDefaultDeviceChanged];
    });
    return YES;
}

#pragma mark - Output channel layout

- (uint64_t)outputChannelMask {
    std::lock_guard<std::mutex> lk(_layoutMtx);
    if (!_negotiatedOnce) [self negotiateLayoutLocked];
    return _appliedOnce ? _applied.mask : _negotiated.mask;
}

- (int)outputChannels {
    return _core.channels.load(std::memory_order_acquire);
}

- (BOOL)outputLayoutChangePending {
    std::lock_guard<std::mutex> lk(_layoutMtx);
    return _layoutPending;
}

- (NSString *)outputLayoutDescription {
    std::lock_guard<std::mutex> lk(_layoutMtx);
    const sp::AudioOutputLayout &L = _appliedOnce ? _applied : _negotiated;
    return [NSString stringWithFormat:@"%s/%d", L.name(), L.deviceChannels];
}

- (NSString *)outputLayoutName {
    std::lock_guard<std::mutex> lk(_layoutMtx);
    const sp::AudioOutputLayout &L = _appliedOnce ? _applied : _negotiated;
    return [NSString stringWithUTF8String:L.name()];
}

- (BOOL)applyPendingOutputLayout {
    sp::AudioOutputLayout L;
    {
        std::lock_guard<std::mutex> lk(_layoutMtx);
        if (!_layoutPending) return NO;
        L = _negotiated;
    }
    const bool haveUnit = _core.ready.load() && _unit;
    if (haveUnit) {
        AudioOutputUnitStop(_unit);
        _core.running.store(false);
        AudioUnitUninitialize(_unit);
        if (![self configureUnitFormat:L]) {
            sp::initStereo(&L, L.deviceChannels);
            (void)[self configureUnitFormat:L];
        }
        bool inited = AudioUnitInitialize(_unit) == noErr;
        if (!inited) {
            sp::initStereo(&L, L.deviceChannels);
            (void)[self configureUnitFormat:L];
            inited = AudioUnitInitialize(_unit) == noErr;
        }
        {
            std::lock_guard<std::mutex> lk(_layoutMtx);
            _unitBroken = !inited;
        }
        if (inited) {
            _core.dead.store(false);
        } else {
            NSLog(@"[Audio] 输出布局重配后 AudioUnitInitialize 失败，音频降级为静音（下次设备事件再试）");
            _core.dead.store(true);
        }
    }

    _core.resetInvalidateSettingChannels(L.channels);
    {
        std::lock_guard<std::mutex> lk(_layoutMtx);
        _applied = L;
        _appliedOnce = true;
        _layoutPending = (L != _negotiated) || _unitBroken;
    }
    if (spDebug()) {
        NSLog(@"[Audio] 输出布局已重配：%s（%d 路 → 设备 %d 路）", L.name(), L.channels, L.deviceChannels);
    }
    if (haveUnit && !_core.dead.load() && _core.desiredRunning.load() && !_core.running.load()) {
        _core.dspStartGeneration.fetch_add(1, std::memory_order_release);
        if (AudioOutputUnitStart(_unit) == noErr) _core.running.store(true);
    }
    return YES;
}

#pragma mark - Real-time rendering

static OSStatus renderCallback(void *inRefCon,
                               AudioUnitRenderActionFlags *ioActionFlags,
                               const AudioTimeStamp *inTimeStamp,
                               UInt32 inBusNumber,
                               UInt32 inNumberFrames,
                               AudioBufferList *ioData) {
    (void)ioActionFlags;
    (void)inBusNumber;
    SPAudioOutput *self = (__bridge SPAudioOutput *)inRefCon;
    UInt32 frames = inNumberFrames;
    const int ch = self->_core.channels.load(std::memory_order_relaxed);

    if (ioData->mNumberBuffers < 1 || !ioData->mBuffers[0].mData ||
        ioData->mBuffers[0].mDataByteSize < frames * (UInt32)ch * sizeof(float)) {
        for (UInt32 b = 0; b < ioData->mNumberBuffers; b++) {
            if (ioData->mBuffers[b].mData) memset(ioData->mBuffers[b].mData, 0, ioData->mBuffers[b].mDataByteSize);
        }
        return noErr;
    }
    float *out = (float *)ioData->mBuffers[0].mData;
    uint64_t host = (inTimeStamp->mFlags & kAudioTimeStampHostTimeValid)
                        ? inTimeStamp->mHostTime : mach_absolute_time();
    self->_core.renderInterleaved(out, frames, ch, host);
    return noErr;
}

#pragma mark - Controls

- (void)start {
    if (_core.dead.load()) return;
    _core.desiredRunning.store(true);
    _core.startRequested.store(true);
    if (!_core.ready.load()) return;
    if (_core.startRequested.exchange(false)) {
        if (_core.running.load()) return;
        // Publish before Start because the render callback may enter immediately.
        _core.dspStartGeneration.fetch_add(1, std::memory_order_release);
        if (AudioOutputUnitStart(_unit) == noErr) {
            _core.running.store(true);
        }
    }
}

- (void)stop {
    _core.desiredRunning.store(false);
    _core.startRequested.store(false);
    if (_core.ready.load() && _unit) {
        AudioOutputUnitStop(_unit);
    }
    _core.running.store(false);
    _core.spaceCv.notify_all();
}

- (void)reset { _core.resetInvalidateSettingChannels(0); }
- (void)requestRate:(double)rate { _core.requestRate(rate); }
- (BOOL)rateSwitchPending { return _core.rateSwitchPending(); }
- (int64_t)rateSwitchPlayedFrame { return _core.rateSwitchPlayedFrame(); }
- (void)servicePendingRateSwitchWithEpoch:(int32_t)epoch {
    _core.servicePendingRateSwitchWithEpoch(epoch, spPitchShiftResampler());
}
- (void)abortWrites { _core.abortWrites(); }
- (void)markSetupFailed { _core.markSetupFailed(); }
- (int64_t)clockFrames { return _core.clockFrames(); }
- (int64_t)bufferedFrames { return _core.bufferedFrames(); }
- (BOOL)isRunning { return _core.running.load(); }
- (void)setVolume:(float)volume { _core.setVolume(volume); }

#pragma mark - Blocking decoder writes

- (int32_t)currentEpoch { return _core.epoch.load(); }

- (void)writePCM:(const float *)data frames:(int)count rate:(double)rate {
    [self writePCM:data frames:count channels:2 rate:rate expectedEpoch:_core.epoch.load()];
}

- (BOOL)writePCM:(const float *)data frames:(int)count rate:(double)rate expectedEpoch:(int32_t)expected {
    return [self writePCM:data frames:count channels:2 rate:rate expectedEpoch:expected];
}

- (BOOL)writePCM:(const float *)data frames:(int)count channels:(int)channels
            rate:(double)rate expectedEpoch:(int32_t)expected {
    return _core.writePCM(data, count, channels, rate, expected, spPitchShiftResampler());
}

- (void)drainStretchAtEOFWithEpoch:(int32_t)epoch {
    _core.drainStretchAtEOFWithEpoch(epoch);
}

@end
