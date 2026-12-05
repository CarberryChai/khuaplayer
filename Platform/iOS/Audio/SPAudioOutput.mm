#import "SPAudioOutput.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AudioUnit/AudioUnit.h>
#include <mach/mach_time.h>
#include <mutex>
#include "SPAudioRingCore.hpp"
#include "SPRuntimeGates.hpp"

@interface SPAudioOutput () {
    AudioUnit _unit;
    sp::AudioRingCore _core;
    std::mutex _layoutMtx;
    sp::AudioOutputLayout _negotiated;
    sp::AudioOutputLayout _applied;
    bool _negotiatedOnce;
    bool _appliedOnce;
    bool _layoutPending;
    bool _unitBroken;
    id _interruptionObserver;
    id _routeChangeObserver;
}
@end

static bool spPitchShiftResampler(void) {
    static const bool on = spAutomation() && getenv("SP_AUDIO_PITCHSHIFT") != nullptr;
    return on;
}

@implementation SPAudioOutput

- (instancetype)init {
    self = [super init];
    if (self) {
        _unit = NULL;
        _negotiatedOnce = false;
        _appliedOnce = false;
        _layoutPending = false;
        _unitBroken = false;
        sp::initStereo(&_negotiated, 2);
        sp::initStereo(&_applied, 2);
    }
    return self;
}

- (void)dealloc {
    [self stop];
    [self removeSessionObservers];
    if (_unit) {
        AudioUnitUninitialize(_unit);
        AudioComponentInstanceDispose(_unit);
        _unit = NULL;
    }
    _core.releaseSessionScratch();
}

- (void)releaseSessionScratch {
    NSAssert(!_core.desiredRunning.load(), @"Session scratch requires a stop request");
    _core.releaseSessionScratch();
}

#pragma mark - Audio session & layout

- (void)negotiateLayoutLocked {
    AVAudioSession *session = AVAudioSession.sharedInstance;
    const NSInteger maxCh = MAX((NSInteger)2, session.maximumOutputNumberOfChannels);
    sp::AudioOutputLayout L;
    sp::initStereo(&L, (int)maxCh);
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
    return AudioUnitSetProperty(_unit, kAudioUnitProperty_StreamFormat,
                                kAudioUnitScope_Input, 0, &asbd, sizeof(asbd)) == noErr;
}

- (void)installSessionObservers {
    if (_interruptionObserver || _routeChangeObserver) return;
    __weak SPAudioOutput *weakSelf = self;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    _interruptionObserver = [nc addObserverForName:AVAudioSessionInterruptionNotification
                                            object:AVAudioSession.sharedInstance
                                             queue:NSOperationQueue.mainQueue
                                        usingBlock:^(NSNotification *note) {
        [weakSelf handleSessionInterruption:note];
    }];
    _routeChangeObserver = [nc addObserverForName:AVAudioSessionRouteChangeNotification
                                           object:AVAudioSession.sharedInstance
                                            queue:NSOperationQueue.mainQueue
                                       usingBlock:^(NSNotification *note) {
        [weakSelf handleRouteChange:note];
    }];
}

- (void)removeSessionObservers {
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    if (_interruptionObserver) {
        [nc removeObserver:_interruptionObserver];
        _interruptionObserver = nil;
    }
    if (_routeChangeObserver) {
        [nc removeObserver:_routeChangeObserver];
        _routeChangeObserver = nil;
    }
}

- (void)handleSessionInterruption:(NSNotification *)note {
    NSNumber *typeVal = note.userInfo[AVAudioSessionInterruptionTypeKey];
    if (!typeVal) return;
    const AVAudioSessionInterruptionType type =
        (AVAudioSessionInterruptionType)typeVal.unsignedIntegerValue;
    if (type == AVAudioSessionInterruptionTypeBegan) {
        if (_core.ready.load() && _unit && _core.running.load()) {
            AudioOutputUnitStop(_unit);
            _core.running.store(false);
        }
    } else if (type == AVAudioSessionInterruptionTypeEnded) {
        NSNumber *optVal = note.userInfo[AVAudioSessionInterruptionOptionKey];
        const BOOL shouldResume =
            optVal && ((optVal.unsignedIntegerValue & AVAudioSessionInterruptionOptionShouldResume) != 0);
        if (shouldResume && _core.desiredRunning.load() && _core.ready.load() && _unit && !_core.running.load()) {
            NSError *err = nil;
            [AVAudioSession.sharedInstance setActive:YES error:&err];
            _core.dspStartGeneration.fetch_add(1, std::memory_order_release);
            if (AudioOutputUnitStart(_unit) == noErr) {
                _core.running.store(true);
            }
        }
    }
}

- (void)handleRouteChange:(NSNotification *)note {
    (void)note;
    bool pending = false;
    {
        std::lock_guard<std::mutex> lk(_layoutMtx);
        [self negotiateLayoutLocked];
        pending = _layoutPending;
    }
    if (pending) {
        void (^h)(void) = self.outputLayoutChangeHandler;
        if (h) h();
        else [self applyPendingOutputLayout];
    }
}

#pragma mark - Setup

- (BOOL)setup {
    (void)sp::audioHostUs(0);
    AVAudioSession *session = AVAudioSession.sharedInstance;
    NSError *err = nil;
    [session setCategory:AVAudioSessionCategoryPlayback
                    mode:AVAudioSessionModeMoviePlayback
                 options:0
                   error:&err];
    [session setPreferredSampleRate:sp::AudioRingCore::kSampleRate error:&err];
    [session setActive:YES error:&err];

    sp::AudioOutputLayout layout;
    {
        std::lock_guard<std::mutex> lk(_layoutMtx);
        if (!_negotiatedOnce) [self negotiateLayoutLocked];
        layout = _negotiated;
    }

    AudioComponentDescription desc = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_RemoteIO,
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

    UInt32 enableOutput = 1;
    (void)AudioUnitSetProperty(_unit, kAudioOutputUnitProperty_EnableIO,
                               kAudioUnitScope_Output, 0, &enableOutput, sizeof(enableOutput));

    if (![self configureUnitFormat:layout]) {
        sp::initStereo(&layout, layout.deviceChannels);
        if (![self configureUnitFormat:layout]) return fail();
    }

    AURenderCallbackStruct cb = { renderCallback, (__bridge void *)self };
    if (AudioUnitSetProperty(_unit, kAudioUnitProperty_SetRenderCallback,
                             kAudioUnitScope_Input, 0, &cb, sizeof(cb)) != noErr) {
        return fail();
    }
    if (AudioUnitInitialize(_unit) != noErr) return fail();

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
        [self installSessionObservers];
        if (pendingAfterSetup) [self handleRouteChange:nil];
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
        _core.dead.store(!inited);
    }

    _core.resetInvalidateSettingChannels(L.channels);
    {
        std::lock_guard<std::mutex> lk(_layoutMtx);
        _applied = L;
        _appliedOnce = true;
        _layoutPending = (L != _negotiated) || _unitBroken;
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
    uint64_t host = (inTimeStamp && (inTimeStamp->mFlags & kAudioTimeStampHostTimeValid))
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
        NSError *err = nil;
        [AVAudioSession.sharedInstance setActive:YES error:&err];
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
- (void)abortWrites { _core.abortWrites(); }
- (void)markSetupFailed { _core.markSetupFailed(); }
- (void)requestRate:(double)rate { _core.requestRate(rate); }
- (BOOL)rateSwitchPending { return _core.rateSwitchPending(); }
- (int64_t)rateSwitchPlayedFrame { return _core.rateSwitchPlayedFrame(); }
- (void)servicePendingRateSwitchWithEpoch:(int32_t)epoch {
    _core.servicePendingRateSwitchWithEpoch(epoch, spPitchShiftResampler());
}
- (void)drainStretchAtEOFWithEpoch:(int32_t)epoch {
    _core.drainStretchAtEOFWithEpoch(epoch);
}
- (int64_t)clockFrames { return _core.clockFrames(); }
- (int64_t)bufferedFrames { return _core.bufferedFrames(); }
- (BOOL)isRunning { return _core.running.load(); }
- (void)setVolume:(float)volume { _core.setVolume(volume); }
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

@end
