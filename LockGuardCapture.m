#import "LockGuardCapture.h"
#import "LockGuardConfig.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Photos/Photos.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#include <sys/stat.h>

@interface LockGuardCapture () <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, strong) dispatch_queue_t captureQueue;
@property (nonatomic, strong) dispatch_queue_t sampleBufferQueue;
@property (nonatomic, strong) dispatch_queue_t photosSaveQueue;
@property (nonatomic, strong) AVCaptureSession *session;
@property (nonatomic, strong) AVCaptureVideoDataOutput *videoOutput;
@property (atomic, assign, readwrite) BOOL isCapturing;
@property (atomic, assign, readwrite) BOOL isRecordingVideo;
@property (atomic, assign) BOOL acceptingFrames;

// Photo burst state
@property (nonatomic, copy) NSString *activeReasonTag;
@property (nonatomic, assign) NSInteger targetCount;
@property (atomic, assign) NSInteger capturedCount;
@property (nonatomic, assign) NSInteger warmupFrames;
@property (nonatomic, assign) NSTimeInterval intervalSeconds;
@property (nonatomic, assign) BOOL activeAllowPermissionPrompt;
@property (nonatomic, assign) BOOL hasRetriedCurrentBurst;
@property (nonatomic, assign) CFTimeInterval lastCaptureTime;
@property (nonatomic, copy) NSString *lastErrorDetail;
@property (nonatomic, copy) LockGuardCaptureCompletion activeCompletion;
@property (nonatomic, strong) dispatch_source_t timeoutTimer;

// Silent H.264 video state
@property (nonatomic, strong) AVAssetWriter *assetWriter;
@property (nonatomic, strong) AVAssetWriterInput *writerInput;
@property (nonatomic, copy) NSString *videoOutputPath;
@property (nonatomic, assign) NSInteger targetVideoDurationSec;
@property (nonatomic, assign) BOOL writerSessionStarted;
@property (nonatomic, assign) CFTimeInterval videoStartMediaTime;
@property (nonatomic, assign) NSInteger appendedVideoFrames;
@property (nonatomic, assign) BOOL videoInterrupted;
@property (nonatomic, copy) LockGuardVideoCompletion activeVideoCompletion;
@end

@implementation LockGuardCapture

+ (instancetype)sharedCapture {
    static LockGuardCapture *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _captureQueue = dispatch_queue_create("com.axs.lockguard.capture", DISPATCH_QUEUE_SERIAL);
        _sampleBufferQueue = dispatch_queue_create("com.axs.lockguard.frames", DISPATCH_QUEUE_SERIAL);
        _photosSaveQueue = dispatch_queue_create("com.axs.lockguard.photos", DISPATCH_QUEUE_SERIAL);

        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleSessionRuntimeError:)
                                                     name:AVCaptureSessionRuntimeErrorNotification
                                                   object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleSessionWasInterrupted:)
                                                     name:AVCaptureSessionWasInterruptedNotification
                                                   object:nil];
    }
    return self;
}

- (void)notifyCaptureActiveChanged:(BOOL)active {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:kLockGuardCaptureActiveChangedNotification
                                                            object:self
                                                          userInfo:@{@"active": @(active)}];
    });
}

- (BOOL)ensureCameraPermissionAllowPrompt:(BOOL)allowPrompt errorOut:(NSString **)errorOut {
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (status == AVAuthorizationStatusAuthorized) {
        return YES;
    }
    if (status == AVAuthorizationStatusDenied) {
        if (errorOut) *errorOut = @"相机权限已被拒绝，请在设置中允许";
        return NO;
    }
    if (status == AVAuthorizationStatusRestricted) {
        if (errorOut) *errorOut = @"相机权限受系统限制";
        return NO;
    }
    if (!allowPrompt) {
        if (errorOut) *errorOut = @"相机尚未授权，请先在设置中点一次测试抓拍";
        return NO;
    }
    __block BOOL granted = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL grantedAccess) {
        granted = grantedAccess;
        dispatch_semaphore_signal(sem);
    }];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)));
    if (!granted && errorOut) {
        *errorOut = @"未授予相机权限";
    }
    return granted;
}

- (AVCaptureDevice *)findFrontCameraDevice {
    AVCaptureDevice *dev = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera
                                                              mediaType:AVMediaTypeVideo
                                                               position:AVCaptureDevicePositionFront];
    if (dev) {
        return dev;
    }
    AVCaptureDeviceDiscoverySession *discovery =
        [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:@[AVCaptureDeviceTypeBuiltInWideAngleCamera]
                                                               mediaType:AVMediaTypeVideo
                                                                position:AVCaptureDevicePositionFront];
    if (discovery.devices.firstObject) {
        return discovery.devices.firstObject;
    }
    return [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
}

#pragma mark - Photo Burst Capture

- (void)captureBurstForReason:(NSString *)reasonTag
                        count:(NSInteger)photoCount
                   intervalMs:(NSInteger)intervalMs
                 initialDelay:(NSTimeInterval)initialDelay
        allowPermissionPrompt:(BOOL)allowPermissionPrompt
                   completion:(LockGuardCaptureCompletion)completion {
    NSInteger clampedCount = MAX(1, MIN(5, photoCount));
    NSTimeInterval intervalSec = MAX(0.3, MIN(3.0, (double)intervalMs / 1000.0));
    NSString *safeReason = (reasonTag.length > 0) ? reasonTag : @"Event";

    dispatch_block_t startBlock = ^{
        dispatch_async(self.captureQueue, ^{
            if (self.isCapturing) {
                if (completion) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        completion(0, self.isRecordingVideo ? @"正在静默录像中，跳过拍照" : @"正在抓拍中，请稍候");
                    });
                }
                return;
            }
            self.hasRetriedCurrentBurst = NO;
            self.lastErrorDetail = nil;
            [self beginSessionWithReason:safeReason
                                   count:clampedCount
                             intervalSec:intervalSec
                   allowPermissionPrompt:allowPermissionPrompt
                              completion:completion];
        });
    };

    if (initialDelay > 0.01) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(initialDelay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(),
                       startBlock);
    } else {
        startBlock();
    }
}

#pragma mark - Silent 720p H.264 Video Recording (Preempts Photo Burst)

- (void)recordSilentVideoToPath:(NSString *)outputPath
                    durationSec:(NSInteger)durationSec
                      reasonTag:(NSString *)reasonTag
          allowPermissionPrompt:(BOOL)allowPermissionPrompt
                     completion:(LockGuardVideoCompletion)completion {
    if (outputPath.length == 0) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, 0.0, @"无效的录像输出路径");
            });
        }
        return;
    }
    NSInteger clampedDuration = MAX(5, MIN(60, durationSec));
    NSString *safeReason = (reasonTag.length > 0) ? reasonTag : @"PasscodeUnlock";

    dispatch_async(self.captureQueue, ^{
        if (self.isRecordingVideo) {
            if (completion) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(NO, 0.0, @"已在录制静默视频");
                });
            }
            return;
        }

        // Preempt an active photo burst so suspicious-passcode video is never dropped
        if (self.isCapturing && !self.isRecordingVideo) {
            [self finishCaptureSession];
            [NSThread sleepForTimeInterval:0.15];
        }

        [self beginVideoSessionToPath:outputPath
                          durationSec:clampedDuration
                            reasonTag:safeReason
                allowPermissionPrompt:allowPermissionPrompt
                           completion:completion];
    });
}

- (void)stopVideoRecordingIfActive {
    dispatch_async(self.captureQueue, ^{
        if (self.isCapturing && self.isRecordingVideo) {
            self.videoInterrupted = YES;
            [self finishVideoSessionWithReason:@"会话结束，已保存"];
        }
    });
}

- (void)handleSessionWasInterrupted:(NSNotification *)note {
    if (!self.session || note.object != self.session) {
        return;
    }
    NSNumber *reasonNum = note.userInfo[AVCaptureSessionInterruptionReasonKey];
    NSInteger reasonCode = reasonNum ? [reasonNum integerValue] : -1;
    dispatch_async(self.captureQueue, ^{
        if (!self.isCapturing) {
            return;
        }
        if (self.isRecordingVideo) {
            self.videoInterrupted = YES;
            [self finishVideoSessionWithReason:[NSString stringWithFormat:@"被系统中断(reason=%ld)，已封口保存", (long)reasonCode]];
            return;
        }
        if (self.lastErrorDetail.length == 0) {
            self.lastErrorDetail = [NSString stringWithFormat:@"相机会话被系统中断(reason=%ld)", (long)reasonCode];
        }
    });
}

- (void)handleSessionRuntimeError:(NSNotification *)note {
    if (!self.session || note.object != self.session) {
        return;
    }
    NSError *err = note.userInfo[AVCaptureSessionErrorKey];
    NSString *errMsg = err ? [NSString stringWithFormat:@"会话错误(%ld)", (long)err.code] : @"相机会话中断";

    dispatch_async(self.captureQueue, ^{
        if (!self.isCapturing) {
            return;
        }
        if (self.isRecordingVideo) {
            self.videoInterrupted = YES;
            [self finishVideoSessionWithReason:[NSString stringWithFormat:@"%@，已封口保存", errMsg]];
            return;
        }
        self.lastErrorDetail = errMsg;
        if (self.capturedCount == 0 && !self.hasRetriedCurrentBurst) {
            self.hasRetriedCurrentBurst = YES;
            NSString *reason = self.activeReasonTag;
            NSInteger count = self.targetCount;
            NSTimeInterval interval = self.intervalSeconds;
            BOOL allowPrompt = self.activeAllowPermissionPrompt;
            LockGuardCaptureCompletion comp = self.activeCompletion;

            [self teardownSessionOnly];
            self.isCapturing = NO;
            [self notifyCaptureActiveChanged:NO];

            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.55 * NSEC_PER_SEC)),
                           self.captureQueue, ^{
                if (!self.isCapturing) {
                    [self beginSessionWithReason:reason
                                           count:count
                                     intervalSec:interval
                           allowPermissionPrompt:allowPrompt
                                      completion:comp];
                }
            });
        } else {
            [self finishCaptureSession];
        }
    });
}

- (AVCaptureSession *)buildConfiguredFrontCameraSessionForVideo:(BOOL)forVideo errorOut:(NSString **)errorOut {
    AVCaptureDevice *frontCam = [self findFrontCameraDevice];
    if (!frontCam) {
        if (errorOut) *errorOut = @"未找到前置摄像头";
        return nil;
    }

    @try {
        if ([frontCam lockForConfiguration:nil]) {
            if ([frontCam isExposureModeSupported:AVCaptureExposureModeContinuousAutoExposure]) {
                frontCam.exposureMode = AVCaptureExposureModeContinuousAutoExposure;
            }
            if ([frontCam isWhiteBalanceModeSupported:AVCaptureWhiteBalanceModeContinuousAutoWhiteBalance]) {
                frontCam.whiteBalanceMode = AVCaptureWhiteBalanceModeContinuousAutoWhiteBalance;
            }
            [frontCam unlockForConfiguration];
        }
    } @catch (NSException *exception) {
    }

    NSError *inputError = nil;
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:frontCam error:&inputError];
    if (!input || inputError) {
        if (errorOut) {
            *errorOut = inputError
                ? [NSString stringWithFormat:@"创建相机输入失败(%ld)", (long)inputError.code]
                : @"无法打开前置摄像头";
        }
        return nil;
    }

    // Never touch application audio session (iOS 17 SpringBoard stability invariant)
    AVCaptureSession *session = [[AVCaptureSession alloc] init];
    session.usesApplicationAudioSession = NO;
    session.automaticallyConfiguresApplicationAudioSession = NO;
    [session beginConfiguration];
    if ([session canSetSessionPreset:AVCaptureSessionPreset1280x720]) {
        session.sessionPreset = AVCaptureSessionPreset1280x720;
    } else if ([session canSetSessionPreset:AVCaptureSessionPreset640x480]) {
        session.sessionPreset = AVCaptureSessionPreset640x480;
    } else if (!forVideo && [session canSetSessionPreset:AVCaptureSessionPresetPhoto]) {
        session.sessionPreset = AVCaptureSessionPresetPhoto;
    }

    if (![session canAddInput:input]) {
        [session commitConfiguration];
        if (errorOut) *errorOut = @"会话拒绝添加相机输入";
        return nil;
    }
    [session addInput:input];

    AVCaptureVideoDataOutput *output = [[AVCaptureVideoDataOutput alloc] init];
    output.alwaysDiscardsLateVideoFrames = YES;
    if (forVideo) {
        output.videoSettings = @{
            (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        };
    } else {
        output.videoSettings = @{
            (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA)
        };
    }
    [output setSampleBufferDelegate:self queue:self.sampleBufferQueue];

    if (![session canAddOutput:output]) {
        [session commitConfiguration];
        if (errorOut) *errorOut = @"会话拒绝添加画面输出";
        return nil;
    }
    [session addOutput:output];

    AVCaptureConnection *conn = [output connectionWithMediaType:AVMediaTypeVideo];
    if (conn) {
        if ([conn isVideoOrientationSupported]) {
            conn.videoOrientation = AVCaptureVideoOrientationPortrait;
        }
        if ([conn isVideoMirroringSupported]) {
            conn.videoMirrored = YES;
        }
    }

    [session commitConfiguration];
    self.videoOutput = output;
    self.session = session;
    return session;
}

- (void)beginSessionWithReason:(NSString *)reasonTag
                         count:(NSInteger)count
                   intervalSec:(NSTimeInterval)intervalSec
         allowPermissionPrompt:(BOOL)allowPermissionPrompt
                    completion:(LockGuardCaptureCompletion)completion {
    self.isCapturing = YES;
    self.isRecordingVideo = NO;
    self.activeReasonTag = reasonTag;
    self.targetCount = count;
    self.capturedCount = 0;
    self.warmupFrames = 0;
    self.intervalSeconds = intervalSec;
    self.activeAllowPermissionPrompt = allowPermissionPrompt;
    self.lastCaptureTime = 0;
    self.activeCompletion = completion;
    [self notifyCaptureActiveChanged:YES];

    NSString *permError = nil;
    if (![self ensureCameraPermissionAllowPrompt:allowPermissionPrompt errorOut:&permError]) {
        self.lastErrorDetail = permError ?: @"无相机权限";
        [self finishCaptureSession];
        return;
    }

    LockGuardWriteRuntimeCapturingState(YES);

    NSString *sessionError = nil;
    AVCaptureSession *session = [self buildConfiguredFrontCameraSessionForVideo:NO errorOut:&sessionError];
    if (!session) {
        self.lastErrorDetail = sessionError ?: @"创建相机会话失败";
        [self finishCaptureSession];
        return;
    }

    self.acceptingFrames = YES;

    NSTimeInterval maxWait = MAX(8.0, (double)count * intervalSec + 6.0);
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.captureQueue);
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(maxWait * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER,
                              (int64_t)(0.2 * NSEC_PER_SEC));
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        if (weakSelf.capturedCount == 0 && weakSelf.lastErrorDetail.length == 0) {
            weakSelf.lastErrorDetail = @"等待摄像头画面超时";
        }
        [weakSelf finishCaptureSession];
    });
    self.timeoutTimer = timer;
    dispatch_resume(timer);

    [NSThread sleepForTimeInterval:0.12];

    BOOL running = NO;
    for (NSInteger attempt = 0; attempt < 3; attempt++) {
        [session startRunning];
        if (session.isRunning) {
            running = YES;
            break;
        }
        [NSThread sleepForTimeInterval:0.35];
    }
    if (!running) {
        if (self.lastErrorDetail.length == 0) {
            self.lastErrorDetail = @"相机会话启动失败，请执行用户空间重启后重试";
        }
        [self finishCaptureSession];
    }
}

- (void)beginVideoSessionToPath:(NSString *)outputPath
                    durationSec:(NSInteger)durationSec
                      reasonTag:(NSString *)reasonTag
          allowPermissionPrompt:(BOOL)allowPermissionPrompt
                     completion:(LockGuardVideoCompletion)completion {
    self.isCapturing = YES;
    self.isRecordingVideo = YES;
    self.activeReasonTag = reasonTag;
    self.videoOutputPath = outputPath;
    self.targetVideoDurationSec = durationSec;
    self.warmupFrames = 0;
    self.writerSessionStarted = NO;
    self.videoStartMediaTime = 0;
    self.appendedVideoFrames = 0;
    self.videoInterrupted = NO;
    self.activeVideoCompletion = completion;
    self.lastErrorDetail = nil;
    [self notifyCaptureActiveChanged:YES];

    NSString *permError = nil;
    if (![self ensureCameraPermissionAllowPrompt:allowPermissionPrompt errorOut:&permError]) {
        self.lastErrorDetail = permError ?: @"无相机权限";
        [self finishVideoSessionWithReason:self.lastErrorDetail];
        return;
    }

    LockGuardWriteRuntimeCapturingState(YES);

    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:[outputPath stringByDeletingLastPathComponent]
  withIntermediateDirectories:YES
                   attributes:nil
                        error:nil];
    if ([fm fileExistsAtPath:outputPath]) {
        [fm removeItemAtPath:outputPath error:nil];
    }

    NSError *writerErr = nil;
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:outputPath]
                                                     fileType:AVFileTypeMPEG4
                                                        error:&writerErr];
    if (!writer || writerErr) {
        self.lastErrorDetail = writerErr
            ? [NSString stringWithFormat:@"创建录像写入器失败(%ld)", (long)writerErr.code]
            : @"创建录像写入器失败";
        [self finishVideoSessionWithReason:self.lastErrorDetail];
        return;
    }

    NSDictionary *videoSettings = @{
        AVVideoCodecKey: AVVideoCodecTypeH264,
        AVVideoWidthKey: @(720),
        AVVideoHeightKey: @(1280),
        AVVideoCompressionPropertiesKey: @{
            AVVideoAverageBitRateKey: @(1800000),
            AVVideoMaxKeyFrameIntervalKey: @(30),
            AVVideoProfileLevelKey: AVVideoProfileLevelH264MainAutoLevel,
        },
    };
    AVAssetWriterInput *writerInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                         outputSettings:videoSettings];
    writerInput.expectsMediaDataInRealTime = YES;

    if (![writer canAddInput:writerInput]) {
        self.lastErrorDetail = @"录像写入器拒绝添加视频轨";
        [self finishVideoSessionWithReason:self.lastErrorDetail];
        return;
    }
    [writer addInput:writerInput];

    if (![writer startWriting]) {
        self.lastErrorDetail = writer.error
            ? [NSString stringWithFormat:@"启动录像写入失败(%ld)", (long)writer.error.code]
            : @"启动录像写入失败";
        [self finishVideoSessionWithReason:self.lastErrorDetail];
        return;
    }

    self.assetWriter = writer;
    self.writerInput = writerInput;

    NSString *sessionError = nil;
    AVCaptureSession *session = [self buildConfiguredFrontCameraSessionForVideo:YES errorOut:&sessionError];
    if (!session) {
        self.lastErrorDetail = sessionError ?: @"创建录像会话失败";
        [self finishVideoSessionWithReason:self.lastErrorDetail];
        return;
    }

    self.acceptingFrames = YES;

    // Hard timeout slightly above target duration in case frames stall
    NSTimeInterval maxWait = (double)durationSec + 5.0;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.captureQueue);
    dispatch_source_set_timer(timer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(maxWait * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER,
                              (int64_t)(0.2 * NSEC_PER_SEC));
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{
        [weakSelf finishVideoSessionWithReason:nil];
    });
    self.timeoutTimer = timer;
    dispatch_resume(timer);

    [NSThread sleepForTimeInterval:0.12];

    BOOL running = NO;
    for (NSInteger attempt = 0; attempt < 3; attempt++) {
        [session startRunning];
        if (session.isRunning) {
            running = YES;
            break;
        }
        [NSThread sleepForTimeInterval:0.35];
    }
    if (!running) {
        self.lastErrorDetail = @"录像会话启动失败，请确认已完成用户空间重启";
        [self finishVideoSessionWithReason:self.lastErrorDetail];
    }
}

#pragma mark - Sample Buffer Delegate (Shared Serial sampleBufferQueue)

- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    if (!self.acceptingFrames) {
        return;
    }

    if (self.isRecordingVideo) {
        [self handleVideoSampleBuffer:sampleBuffer];
        return;
    }

    if (self.warmupFrames < 10) {
        self.warmupFrames++;
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    if (self.capturedCount > 0 && (now - self.lastCaptureTime) < self.intervalSeconds) {
        return;
    }

    CVImageBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixelBuffer) {
        return;
    }

    @autoreleasepool {
        NSData *jpegData = nil;
        CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
        void *baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer);
        size_t width = CVPixelBufferGetWidth(pixelBuffer);
        size_t height = CVPixelBufferGetHeight(pixelBuffer);
        size_t bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer);
        if (baseAddress && width > 0 && height > 0 && bytesPerRow >= width * 4) {
            CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
            CGBitmapInfo bitmapInfo = kCGBitmapByteOrder32Little | kCGImageAlphaNoneSkipFirst;
            CGContextRef ctx = CGBitmapContextCreate(baseAddress, width, height, 8, bytesPerRow, colorSpace, bitmapInfo);
            if (ctx) {
                CGImageRef cgImage = CGBitmapContextCreateImage(ctx);
                if (cgImage) {
                    UIImage *uiImage = [UIImage imageWithCGImage:cgImage];
                    jpegData = UIImageJPEGRepresentation(uiImage, 0.85);
                    CGImageRelease(cgImage);
                }
                CGContextRelease(ctx);
            }
            if (colorSpace) {
                CGColorSpaceRelease(colorSpace);
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);

        if (jpegData.length > 0) {
            self.capturedCount++;
            self.lastCaptureTime = now;
            [self persistJPEGData:jpegData
                        reasonTag:self.activeReasonTag
                            index:self.capturedCount
            allowPermissionPrompt:self.activeAllowPermissionPrompt];
        }
    }

    if (self.capturedCount >= self.targetCount) {
        self.acceptingFrames = NO;
        dispatch_async(self.captureQueue, ^{
            [self finishCaptureSession];
        });
    }
}

- (void)handleVideoSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    if (!CMSampleBufferDataIsReady(sampleBuffer)) {
        return;
    }
    if (self.warmupFrames < 4) {
        self.warmupFrames++;
        return;
    }

    AVAssetWriter *writer = self.assetWriter;
    AVAssetWriterInput *input = self.writerInput;
    if (!writer || !input || writer.status != AVAssetWriterStatusWriting) {
        return;
    }

    CFTimeInterval now = CACurrentMediaTime();
    if (!self.writerSessionStarted) {
        CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
        if (CMTIME_IS_VALID(pts)) {
            [writer startSessionAtSourceTime:pts];
            self.writerSessionStarted = YES;
            self.videoStartMediaTime = now;
        } else {
            return;
        }
    }

    if (input.isReadyForMoreMediaData) {
        if ([input appendSampleBuffer:sampleBuffer]) {
            self.appendedVideoFrames++;
        }
    }

    if (self.videoStartMediaTime > 0 && (now - self.videoStartMediaTime) >= (double)self.targetVideoDurationSec) {
        self.acceptingFrames = NO;
        dispatch_async(self.captureQueue, ^{
            [self finishVideoSessionWithReason:nil];
        });
    }
}

#pragma mark - Teardown & Finalization

- (void)teardownSessionOnly {
    self.acceptingFrames = NO;

    if (self.timeoutTimer) {
        dispatch_source_cancel(self.timeoutTimer);
        self.timeoutTimer = nil;
    }

    // Detach delegate BEFORE stopRunning to prevent iOS 17 deadlocks
    if (self.videoOutput) {
        [self.videoOutput setSampleBufferDelegate:nil queue:NULL];
        self.videoOutput = nil;
    }

    if (self.session) {
        if (self.session.isRunning) {
            [self.session stopRunning];
        }
        self.session = nil;
    }

    LockGuardWriteRuntimeCapturingState(NO);
}

- (void)finishCaptureSession {
    if (!self.isCapturing || self.isRecordingVideo) {
        return;
    }
    self.isCapturing = NO;

    [self teardownSessionOnly];
    [self notifyCaptureActiveChanged:NO];

    NSInteger saved = self.capturedCount;
    NSString *errDetail = (saved == 0) ? (self.lastErrorDetail ?: @"未知抓拍错误") : nil;
    LockGuardCaptureCompletion completion = self.activeCompletion;
    self.activeCompletion = nil;
    self.lastErrorDetail = nil;
    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(saved, errDetail);
        });
    }
}

- (void)finishVideoSessionWithReason:(NSString *)overrideReason {
    if (!self.isCapturing || !self.isRecordingVideo) {
        return;
    }
    self.isCapturing = NO;
    self.isRecordingVideo = NO;

    [self teardownSessionOnly];

    // Drain any in-flight sampleBufferQueue callback before touching AVAssetWriter
    dispatch_sync(self.sampleBufferQueue, ^{});

    double elapsed = (self.videoStartMediaTime > 0)
        ? MAX(0.0, CACurrentMediaTime() - self.videoStartMediaTime)
        : 0.0;
    NSInteger frames = self.appendedVideoFrames;
    NSString *outPath = self.videoOutputPath;
    BOOL wasInterrupted = self.videoInterrupted;

    AVAssetWriter *writer = self.assetWriter;
    AVAssetWriterInput *input = self.writerInput;
    self.assetWriter = nil;
    self.writerInput = nil;
    self.videoOutputPath = nil;
    self.writerSessionStarted = NO;
    self.videoStartMediaTime = 0;
    self.appendedVideoFrames = 0;
    self.videoInterrupted = NO;

    BOOL finalizedOK = NO;
    if (writer && frames > 0 && writer.status == AVAssetWriterStatusWriting) {
        @try {
            [input markAsFinished];
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            [writer finishWritingWithCompletionHandler:^{
                dispatch_semaphore_signal(sem);
            }];
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.5 * NSEC_PER_SEC)));
            finalizedOK = (writer.status == AVAssetWriterStatusCompleted);
        } @catch (NSException *exception) {
            finalizedOK = NO;
        }
    } else if (writer) {
        [writer cancelWriting];
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attrs = outPath.length > 0 ? [fm attributesOfItemAtPath:outPath error:nil] : nil;
    unsigned long long fileSize = [attrs fileSize];
    BOOL hasValidFile = (finalizedOK && fileSize > 4096);

    if (hasValidFile) {
        chmod(outPath.fileSystemRepresentation, 0666);
    } else if (outPath.length > 0 && [fm fileExistsAtPath:outPath]) {
        [fm removeItemAtPath:outPath error:nil];
    }

    [self notifyCaptureActiveChanged:NO];

    NSString *statusText = nil;
    if (hasValidFile) {
        NSInteger sec = MAX(1, (NSInteger)llround(elapsed));
        if (wasInterrupted && overrideReason.length > 0) {
            statusText = [NSString stringWithFormat:@"已保存 %ld 秒（%@）", (long)sec, overrideReason];
        } else {
            statusText = [NSString stringWithFormat:@"已录制 %ld 秒", (long)sec];
        }
    } else {
        statusText = overrideReason.length > 0
            ? overrideReason
            : (self.lastErrorDetail.length > 0 ? self.lastErrorDetail : @"未采集到有效视频帧");
    }

    LockGuardVideoCompletion completion = self.activeVideoCompletion;
    self.activeVideoCompletion = nil;
    self.lastErrorDetail = nil;

    if (completion) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(hasValidFile, hasValidFile ? elapsed : 0.0, statusText);
        });
    }
}

#pragma mark - Persistence (Custom Files Picker Dir / Default Files App / Photos Album)

- (NSString *)buildFilenameForReason:(NSString *)reasonTag index:(NSInteger)index {
    static NSDateFormatter *formatter = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [[NSDateFormatter alloc] init];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.dateFormat = @"yyyy-MM-dd_HH-mm-ss";
    });
    NSString *stamp = [formatter stringFromDate:[NSDate date]];
    return [NSString stringWithFormat:@"%@_%@_%ld.jpg", stamp, reasonTag, (long)index];
}

- (void)persistJPEGData:(NSData *)jpegData
              reasonTag:(NSString *)reasonTag
                  index:(NSInteger)index
  allowPermissionPrompt:(BOOL)allowPermissionPrompt {
    LockGuardConfig *cfg = [LockGuardConfig sharedConfig];
    NSString *folderName = cfg.folderName;
    NSString *filename = [self buildFilenameForReason:reasonTag index:index];

    if (cfg.saveDestination == LockGuardSaveDestinationFiles ||
        cfg.saveDestination == LockGuardSaveDestinationBoth) {
        [self writeJPEGToFilesApp:jpegData
                 customFolderPath:cfg.customFolderPath
                       folderName:folderName
                         filename:filename];
    }

    if (cfg.saveDestination == LockGuardSaveDestinationPhotos ||
        cfg.saveDestination == LockGuardSaveDestinationBoth) {
        [self saveJPEGToPhotosOrQueue:jpegData
                            albumName:folderName
                             filename:filename
                allowPermissionPrompt:allowPermissionPrompt];
    }
}

- (void)writeJPEGToFilesApp:(NSData *)jpegData
           customFolderPath:(NSString *)customFolderPath
                 folderName:(NSString *)folderName
                   filename:(NSString *)filename {
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *targetDir = nil;
        if (customFolderPath.length > 0) {
            BOOL created = [fm createDirectoryAtPath:customFolderPath
                         withIntermediateDirectories:YES
                                          attributes:nil
                                               error:nil];
            if (created) {
                targetDir = customFolderPath;
            }
        }
        if (targetDir.length == 0) {
            NSString *root = LockGuardFilesAppRoot();
            targetDir = [root stringByAppendingPathComponent:folderName];
            [fm createDirectoryAtPath:targetDir
          withIntermediateDirectories:YES
                           attributes:nil
                                error:nil];
        }
        NSString *destPath = [targetDir stringByAppendingPathComponent:filename];
        BOOL ok = [jpegData writeToFile:destPath options:NSDataWritingAtomic error:nil];
        if (!ok && customFolderPath.length > 0) {
            NSString *root = LockGuardFilesAppRoot();
            NSString *fallbackDir = [root stringByAppendingPathComponent:folderName];
            [fm createDirectoryAtPath:fallbackDir
          withIntermediateDirectories:YES
                           attributes:nil
                                error:nil];
            [jpegData writeToFile:[fallbackDir stringByAppendingPathComponent:filename]
                         options:NSDataWritingAtomic
                           error:nil];
        }
    } @catch (NSException *exception) {
    }
}

- (NSString *)stagePendingPhoto:(NSData *)jpegData filename:(NSString *)filename {
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:kLockGuardPendingPhotosDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *stagedPath = [kLockGuardPendingPhotosDir stringByAppendingPathComponent:filename];
    [jpegData writeToFile:stagedPath options:NSDataWritingAtomic error:nil];
    return stagedPath;
}

- (void)saveJPEGToPhotosOrQueue:(NSData *)jpegData
                      albumName:(NSString *)albumName
                       filename:(NSString *)filename
          allowPermissionPrompt:(BOOL)allowPermissionPrompt {
    NSString *stagedPath = [self stagePendingPhoto:jpegData filename:filename];
    dispatch_async(self.photosSaveQueue, ^{
        [self saveStagedFileSynchronouslyToPhotos:stagedPath
                                        albumName:albumName
                            allowPermissionPrompt:allowPermissionPrompt];
    });
}

- (void)saveStagedFileSynchronouslyToPhotos:(NSString *)stagedPath
                                  albumName:(NSString *)albumName
                      allowPermissionPrompt:(BOOL)allowPermissionPrompt {
    if (![[NSFileManager defaultManager] fileExistsAtPath:stagedPath]) {
        return;
    }
    NSURL *fileURL = [NSURL fileURLWithPath:stagedPath];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL savedOK = NO;

    [self performPhotosAlbumSaveForFileURL:fileURL
                                 albumName:albumName
                     allowPermissionPrompt:allowPermissionPrompt
                                completion:^(BOOL success) {
        savedOK = success;
        dispatch_semaphore_signal(sem);
    }];

    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)));
    if (savedOK) {
        [[NSFileManager defaultManager] removeItemAtPath:stagedPath error:nil];
    }
}

- (void)performPhotosAlbumSaveForFileURL:(NSURL *)fileURL
                               albumName:(NSString *)albumName
                   allowPermissionPrompt:(BOOL)allowPermissionPrompt
                              completion:(void (^)(BOOL success))completion {
    PHAuthorizationStatus status;
    if (@available(iOS 14.0, *)) {
        status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelAddOnly];
    } else {
        status = [PHPhotoLibrary authorizationStatus];
    }

    void (^doSave)(void) = ^{
        PHAssetCollection *existingAlbum = [self findAlbumNamed:albumName];
        [[PHPhotoLibrary sharedPhotoLibrary] performChanges:^{
            PHAssetChangeRequest *assetReq = [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:fileURL];
            PHObjectPlaceholder *placeholder = assetReq.placeholderForCreatedAsset;
            if (!placeholder) {
                return;
            }
            if (existingAlbum) {
                PHAssetCollectionChangeRequest *albumReq = [PHAssetCollectionChangeRequest changeRequestForAssetCollection:existingAlbum];
                [albumReq addAssets:@[placeholder]];
            } else if (albumName.length > 0) {
                PHAssetCollectionChangeRequest *createAlbumReq = [PHAssetCollectionChangeRequest creationRequestForAssetCollectionWithTitle:albumName];
                [createAlbumReq addAssets:@[placeholder]];
            }
        } completionHandler:^(BOOL success, NSError * _Nullable error) {
            if (completion) {
                completion(success && error == nil);
            }
        }];
    };

    if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
        doSave();
    } else if (status == PHAuthorizationStatusNotDetermined && allowPermissionPrompt) {
        if (@available(iOS 14.0, *)) {
            [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelAddOnly handler:^(PHAuthorizationStatus newStatus) {
                if (newStatus == PHAuthorizationStatusAuthorized || newStatus == PHAuthorizationStatusLimited) {
                    doSave();
                } else if (completion) {
                    completion(NO);
                }
            }];
        } else {
            [PHPhotoLibrary requestAuthorization:^(PHAuthorizationStatus newStatus) {
                if (newStatus == PHAuthorizationStatusAuthorized) {
                    doSave();
                } else if (completion) {
                    completion(NO);
                }
            }];
        }
    } else {
        if (completion) {
            completion(NO);
        }
    }
}

- (PHAssetCollection *)findAlbumNamed:(NSString *)albumName {
    if (albumName.length == 0) {
        return nil;
    }
    PHFetchOptions *options = [[PHFetchOptions alloc] init];
    options.predicate = [NSPredicate predicateWithFormat:@"title = %@", albumName];
    PHFetchResult<PHAssetCollection *> *collections = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum
                                                                                               subtype:PHAssetCollectionSubtypeAlbumRegular
                                                                                               options:options];
    return collections.firstObject;
}

- (void)flushPendingPhotosIfNeeded {
    dispatch_async(self.photosSaveQueue, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray<NSString *> *files = [[fm contentsOfDirectoryAtPath:kLockGuardPendingPhotosDir error:nil]
                                      sortedArrayUsingSelector:@selector(compare:)];
        if (files.count == 0) {
            return;
        }
        NSString *albumName = [LockGuardConfig sharedConfig].folderName;
        for (NSString *name in files) {
            if (![name.lowercaseString hasSuffix:@".jpg"]) {
                continue;
            }
            NSString *fullPath = [kLockGuardPendingPhotosDir stringByAppendingPathComponent:name];
            [self saveStagedFileSynchronouslyToPhotos:fullPath
                                            albumName:albumName
                                allowPermissionPrompt:YES];
        }
    });
}

- (NSInteger)pendingPhotosCount {
    NSArray<NSString *> *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:kLockGuardPendingPhotosDir error:nil];
    NSInteger count = 0;
    for (NSString *name in files) {
        if ([name.lowercaseString hasSuffix:@".jpg"]) {
            count++;
        }
    }
    return count;
}

@end
