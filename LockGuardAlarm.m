#import "LockGuardAlarm.h"
#import "LockGuardCapture.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <math.h>
#include <stdint.h>
#include <libkern/OSByteOrder.h>

@interface LockGuardAlarm ()
@property (nonatomic, assign, readwrite) BOOL isAlarming;
@property (nonatomic, strong) AVAudioPlayer *player;
@property (nonatomic, strong) NSTimer *volumeEnforceTimer;
@property (nonatomic, strong) NSTimer *vibrateTimer;
@property (nonatomic, strong) NSTimer *torchDelayTimer;
@property (nonatomic, strong) NSTimer *torchStrobeTimer;
@property (nonatomic, strong) NSTimer *autoStopTimer;
@property (nonatomic, assign) BOOL torchOn;
@property (nonatomic, assign) BOOL hasSavedVolume;
@property (nonatomic, assign) float savedVolume;
@property (nonatomic, copy) NSString *savedCategory;
@end

@implementation LockGuardAlarm

+ (instancetype)sharedAlarm {
    static LockGuardAlarm *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

#pragma mark - In-Memory Siren WAV Generator (Zero Binary Assets)

- (NSData *)synthesizeSirenWAVData {
    const uint32_t sampleRate = 44100;
    const uint16_t numChannels = 1;
    const uint16_t bitsPerSample = 16;
    const double durationSec = 1.2;
    const uint32_t numSamples = (uint32_t)(sampleRate * durationSec);
    const uint32_t dataSize = numSamples * numChannels * (bitsPerSample / 8);
    const uint32_t riffSize = 36 + dataSize;

    NSMutableData *wav = [NSMutableData dataWithCapacity:(44 + dataSize)];

    [wav appendBytes:"RIFF" length:4];
    uint32_t leRiff = OSSwapHostToLittleInt32(riffSize);
    [wav appendBytes:&leRiff length:4];
    [wav appendBytes:"WAVE" length:4];

    [wav appendBytes:"fmt " length:4];
    uint32_t leFmtSize = OSSwapHostToLittleInt32(16);
    uint16_t leAudioFormat = OSSwapHostToLittleInt16(1);
    uint16_t leChannels = OSSwapHostToLittleInt16(numChannels);
    uint32_t leSampleRate = OSSwapHostToLittleInt32(sampleRate);
    uint32_t leByteRate = OSSwapHostToLittleInt32(sampleRate * numChannels * (bitsPerSample / 8));
    uint16_t leBlockAlign = OSSwapHostToLittleInt16(numChannels * (bitsPerSample / 8));
    uint16_t leBits = OSSwapHostToLittleInt16(bitsPerSample);

    [wav appendBytes:&leFmtSize length:4];
    [wav appendBytes:&leAudioFormat length:2];
    [wav appendBytes:&leChannels length:2];
    [wav appendBytes:&leSampleRate length:4];
    [wav appendBytes:&leByteRate length:4];
    [wav appendBytes:&leBlockAlign length:2];
    [wav appendBytes:&leBits length:2];

    [wav appendBytes:"data" length:4];
    uint32_t leDataSize = OSSwapHostToLittleInt32(dataSize);
    [wav appendBytes:&leDataSize length:4];

    double phase = 0.0;
    const double twoPi = 2.0 * M_PI;
    int16_t *pcm = (int16_t *)malloc(dataSize);
    if (!pcm) {
        return nil;
    }

    for (uint32_t i = 0; i < numSamples; i++) {
        double t = (double)i / (double)sampleRate;
        double progress = t / durationSec;
        double triangle = (progress < 0.5) ? (progress * 2.0) : ((1.0 - progress) * 2.0);
        double freq = 900.0 + triangle * 1050.0;
        phase += twoPi * freq / (double)sampleRate;
        if (phase > twoPi) {
            phase -= twoPi;
        }
        double sample = 0.72 * sin(phase) + 0.24 * sin(phase * 2.0);
        if (sample > 1.0) sample = 1.0;
        if (sample < -1.0) sample = -1.0;
        pcm[i] = (int16_t)OSSwapHostToLittleInt16((uint16_t)(int16_t)(sample * 31500.0));
    }

    [wav appendBytes:pcm length:dataSize];
    free(pcm);
    return wav;
}

#pragma mark - Dynamic AVSystemController Volume Control

- (id)systemController {
    Class cls = objc_getClass("AVSystemController");
    if (!cls) return nil;
    SEL sharedSel = NSSelectorFromString(@"sharedAVSystemController");
    if (![cls respondsToSelector:sharedSel]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(cls, sharedSel);
}

- (void)snapshotCurrentVolume {
    if (self.hasSavedVolume) return;
    @try {
        id ctrl = [self systemController];
        if (!ctrl) return;
        SEL getSel = NSSelectorFromString(@"getVolume:forCategory:");
        if ([ctrl respondsToSelector:getSel]) {
            float vol = 0.5f;
            NSString *cat = @"Audio/Video";
            BOOL ok = ((BOOL (*)(id, SEL, float *, NSString *))objc_msgSend)(ctrl, getSel, &vol, cat);
            if (ok) {
                self.savedVolume = vol;
                self.savedCategory = cat;
                self.hasSavedVolume = YES;
            }
        }
    } @catch (NSException *exception) {
    }
}

- (void)forceMaxVolume {
    @try {
        id ctrl = [self systemController];
        if (!ctrl) return;
        SEL setSel = NSSelectorFromString(@"setVolumeTo:forCategory:");
        if ([ctrl respondsToSelector:setSel]) {
            ((BOOL (*)(id, SEL, float, NSString *))objc_msgSend)(ctrl, setSel, 1.0f, @"Audio/Video");
        }
    } @catch (NSException *exception) {
    }
}

- (void)restoreSavedVolume {
    if (!self.hasSavedVolume) return;
    @try {
        id ctrl = [self systemController];
        if (ctrl) {
            SEL setSel = NSSelectorFromString(@"setVolumeTo:forCategory:");
            if ([ctrl respondsToSelector:setSel]) {
                NSString *cat = self.savedCategory ?: @"Audio/Video";
                ((BOOL (*)(id, SEL, float, NSString *))objc_msgSend)(ctrl, setSel, self.savedVolume, cat);
            }
        }
    } @catch (NSException *exception) {
    }
    self.hasSavedVolume = NO;
}

#pragma mark - Torch Strobe (Waits for active camera capture to finish)

- (void)setRearTorchOn:(BOOL)on {
    @try {
        AVCaptureDevice *backCam = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                                                      mediaType:AVMediaTypeVideo
                                                                       position:AVCaptureDevicePositionBack];
        if (!backCam || ![backCam hasTorch]) {
            return;
        }
        if ([backCam lockForConfiguration:nil]) {
            if (on) {
                [backCam setTorchModeOnWithLevel:AVCaptureMaxAvailableTorchLevel error:nil];
            } else {
                backCam.torchMode = AVCaptureTorchModeOff;
            }
            [backCam unlockForConfiguration];
        }
    } @catch (NSException *exception) {
    }
}

- (void)beginTorchStrobe {
    if (!self.isAlarming) {
        return;
    }
    // Zero hardware contention: if front-camera burst capture is still running, retry shortly
    if ([LockGuardCapture sharedCapture].isCapturing) {
        [self.torchDelayTimer invalidate];
        __weak typeof(self) weakSelf = self;
        self.torchDelayTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                               repeats:NO
                                                                 block:^(NSTimer * _Nonnull timer) {
            [weakSelf beginTorchStrobe];
        }];
        return;
    }
    [self.torchStrobeTimer invalidate];
    self.torchOn = NO;
    __weak typeof(self) weakSelf = self;
    self.torchStrobeTimer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                            repeats:YES
                                                              block:^(NSTimer * _Nonnull timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.isAlarming) return;
        strongSelf.torchOn = !strongSelf.torchOn;
        [strongSelf setRearTorchOn:strongSelf.torchOn];
    }];
}

#pragma mark - Public Alarm API

- (void)startAlarmWithMaxDuration:(NSTimeInterval)maxDuration
                       flashTorch:(BOOL)flashTorch
                  torchStartDelay:(NSTimeInterval)torchStartDelay {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.isAlarming) {
            return;
        }
        self.isAlarming = YES;

        [self snapshotCurrentVolume];

        NSError *sessionErr = nil;
        AVAudioSession *audioSession = [AVAudioSession sharedInstance];
        [audioSession setCategory:AVAudioSessionCategoryPlayback
                      withOptions:AVAudioSessionCategoryOptionDuckOthers
                            error:&sessionErr];
        [audioSession setActive:YES error:&sessionErr];

        [self forceMaxVolume];

        NSData *wavData = [self synthesizeSirenWAVData];
        NSError *playerErr = nil;
        AVAudioPlayer *player = [[AVAudioPlayer alloc] initWithData:wavData error:&playerErr];
        if (player && !playerErr) {
            player.numberOfLoops = -1;
            player.volume = 1.0f;
            [player prepareToPlay];
            [player play];
            self.player = player;
        }

        __weak typeof(self) weakSelf = self;
        self.volumeEnforceTimer = [NSTimer scheduledTimerWithTimeInterval:0.45
                                                                  repeats:YES
                                                                    block:^(NSTimer * _Nonnull timer) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.isAlarming) return;
            [strongSelf forceMaxVolume];
            if (strongSelf.player && !strongSelf.player.isPlaying) {
                [[AVAudioSession sharedInstance] setActive:YES error:nil];
                [strongSelf.player play];
            }
        }];

        // Strong physical vibration pulse alongside siren
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
        self.vibrateTimer = [NSTimer scheduledTimerWithTimeInterval:0.9
                                                            repeats:YES
                                                              block:^(NSTimer * _Nonnull timer) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.isAlarming) return;
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
        }];

        if (flashTorch) {
            if (torchStartDelay > 0.05) {
                self.torchDelayTimer = [NSTimer scheduledTimerWithTimeInterval:torchStartDelay
                                                                       repeats:NO
                                                                         block:^(NSTimer * _Nonnull timer) {
                    [weakSelf beginTorchStrobe];
                }];
            } else {
                [self beginTorchStrobe];
            }
        }

        NSTimeInterval clampedMax = MAX(3.0, MIN(300.0, maxDuration));
        self.autoStopTimer = [NSTimer scheduledTimerWithTimeInterval:clampedMax
                                                             repeats:NO
                                                               block:^(NSTimer * _Nonnull timer) {
            [weakSelf stopAlarm];
        }];
    });
}

- (void)testAlarmForDuration:(NSTimeInterval)duration {
    [self startAlarmWithMaxDuration:duration flashTorch:NO torchStartDelay:0.0];
}

- (void)stopAlarm {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.isAlarming) {
            return;
        }
        self.isAlarming = NO;

        [self.volumeEnforceTimer invalidate];
        self.volumeEnforceTimer = nil;

        [self.vibrateTimer invalidate];
        self.vibrateTimer = nil;

        [self.torchDelayTimer invalidate];
        self.torchDelayTimer = nil;

        [self.torchStrobeTimer invalidate];
        self.torchStrobeTimer = nil;

        [self.autoStopTimer invalidate];
        self.autoStopTimer = nil;

        [self setRearTorchOn:NO];
        self.torchOn = NO;

        if (self.player) {
            [self.player stop];
            self.player = nil;
        }

        @try {
            [[AVAudioSession sharedInstance] setActive:NO
                                           withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation
                                                 error:nil];
        } @catch (NSException *exception) {
        }

        [self restoreSavedVolume];
    });
}

@end
