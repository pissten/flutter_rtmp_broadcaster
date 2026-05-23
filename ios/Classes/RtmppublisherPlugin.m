#import "RtmppublisherPlugin.h"
#if __has_include("rtmp_broadcaster/rtmp_broadcaster-Swift.h")
#import <rtmp_broadcaster/rtmp_broadcaster-Swift.h>
#else
#import "rtmp_broadcaster-Swift.h"
#endif

#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <CoreMotion/CoreMotion.h>
#import <libkern/OSAtomic.h>
#import <Flutter/Flutter.h>
#import <mach/mach_time.h>
#import <stdatomic.h>

static inline void RigattaTrace(NSString *message) {
    NSThread *thread = [NSThread isMainThread] ? [NSThread mainThread] : [NSThread currentThread];
    NSString *threadName = thread.name.length > 0 ? thread.name : ([NSThread isMainThread] ? @"main" : @"bg");
    fprintf(stderr, "[RIGATTA-TRACE] %s [thread=%s]\n", message.UTF8String, threadName.UTF8String);
    fflush(stderr);
}

#pragma mark - Rigatta Watchdog (flight recorder)

static dispatch_queue_t  gRigWatchdogQ = nil;
static dispatch_source_t gRigWatchdogTimer = nil;
static dispatch_queue_t  gRigPluginQ = nil;
static _Atomic int64_t   gRigMainPing  = 0;
static _Atomic int64_t   gRigPluginPing = 0;
static _Atomic uint32_t  gRigVideoFrames = 0;
static _Atomic uint32_t  gRigAudioFrames = 0;
static _Atomic uint32_t  gRigPushVideoEnter = 0;
static _Atomic uint32_t  gRigPushVideoExit  = 0;
static _Atomic uint32_t  gRigPushAudioEnter = 0;
static _Atomic uint32_t  gRigPushAudioExit  = 0;
static _Atomic uint32_t  gRigTickCount = 0;

static double RigSecondsSince(int64_t t0) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) { mach_timebase_info(&tb); }
    int64_t now = mach_absolute_time();
    int64_t diff = now - t0;
    if (diff < 0) diff = 0;
    return (double)diff * (double)tb.numer / (double)tb.denom / 1.0e9;
}

static void RigSchedulePingMain(void);
static void RigSchedulePingPlugin(void);

static void RigSchedulePingMain(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        atomic_store(&gRigMainPing, (int64_t)mach_absolute_time());
        if (gRigWatchdogTimer == nil) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       gRigWatchdogQ, ^{
            if (gRigWatchdogTimer == nil) return;
            RigSchedulePingMain();
        });
    });
}

static void RigSchedulePingPlugin(void) {
    if (gRigPluginQ == nil) return;
    dispatch_async(gRigPluginQ, ^{
        atomic_store(&gRigPluginPing, (int64_t)mach_absolute_time());
        if (gRigWatchdogTimer == nil) return;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       gRigWatchdogQ, ^{
            if (gRigWatchdogTimer == nil) return;
            RigSchedulePingPlugin();
        });
    });
}

void RigattaWatchdogStart(dispatch_queue_t pluginQueue) {
    if (gRigWatchdogTimer != nil) return;
    gRigPluginQ = pluginQueue;
    gRigWatchdogQ = dispatch_queue_create("com.rigatta.watchdog", DISPATCH_QUEUE_SERIAL);

    int64_t now = (int64_t)mach_absolute_time();
    atomic_store(&gRigMainPing, now);
    atomic_store(&gRigPluginPing, now);
    atomic_store(&gRigVideoFrames, 0);
    atomic_store(&gRigAudioFrames, 0);
    atomic_store(&gRigPushVideoEnter, 0);
    atomic_store(&gRigPushVideoExit, 0);
    atomic_store(&gRigPushAudioEnter, 0);
    atomic_store(&gRigPushAudioExit, 0);
    atomic_store(&gRigTickCount, 0);

    gRigWatchdogTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gRigWatchdogQ);
    dispatch_source_set_timer(gRigWatchdogTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                              (uint64_t)(0.5 * NSEC_PER_SEC),
                              (uint64_t)(50 * NSEC_PER_MSEC));
    dispatch_source_set_event_handler(gRigWatchdogTimer, ^{
        uint32_t tick = atomic_fetch_add(&gRigTickCount, 1) + 1;
        double mainAge   = RigSecondsSince(atomic_load(&gRigMainPing));
        double pluginAge = RigSecondsSince(atomic_load(&gRigPluginPing));
        uint32_t vf  = atomic_load(&gRigVideoFrames);
        uint32_t af  = atomic_load(&gRigAudioFrames);
        uint32_t pve = atomic_load(&gRigPushVideoEnter);
        uint32_t pvx = atomic_load(&gRigPushVideoExit);
        uint32_t pae = atomic_load(&gRigPushAudioEnter);
        uint32_t pax = atomic_load(&gRigPushAudioExit);
        const char *mainLbl   = (mainAge   > 1.5) ? "BLOCKED" : "alive";
        const char *pluginLbl = (pluginAge > 1.5) ? "BLOCKED" : "alive";
        fprintf(stderr,
                "[RIGATTA-HB t=%us] main=%s(%.2fs) plugin-q=%s(%.2fs) "
                "video=%u audio=%u pushV(in=%u out=%u stuck=%d) pushA(in=%u out=%u stuck=%d)\n",
                tick / 2, mainLbl, mainAge, pluginLbl, pluginAge,
                vf, af, pve, pvx, (int)(pve - pvx), pae, pax, (int)(pae - pax));
        fflush(stderr);
    });
    dispatch_resume(gRigWatchdogTimer);

    RigSchedulePingMain();
    RigSchedulePingPlugin();

    fprintf(stderr, "[RIGATTA-HB] watchdog installed\n");
    fflush(stderr);
}

void RigattaWatchdogStop(void) {
    if (gRigWatchdogTimer != nil) {
        dispatch_source_cancel(gRigWatchdogTimer);
        gRigWatchdogTimer = nil;
    }
    gRigWatchdogQ = nil;
    gRigPluginQ = nil;
    fprintf(stderr, "[RIGATTA-HB] watchdog uninstalled\n");
    fflush(stderr);
}

void RigattaWatchdogTickVideoFrame(void) { atomic_fetch_add(&gRigVideoFrames, 1); }
void RigattaWatchdogTickAudioFrame(void) { atomic_fetch_add(&gRigAudioFrames, 1); }
void RigattaWatchdogTickPushVideoEnter(void) { atomic_fetch_add(&gRigPushVideoEnter, 1); }
void RigattaWatchdogTickPushVideoExit(void)  { atomic_fetch_add(&gRigPushVideoExit, 1); }
void RigattaWatchdogTickPushAudioEnter(void) { atomic_fetch_add(&gRigPushAudioEnter, 1); }
void RigattaWatchdogTickPushAudioExit(void)  { atomic_fetch_add(&gRigPushAudioExit, 1); }

static FlutterError *getFlutterError(NSError *error) {
    return [FlutterError errorWithCode:[NSString stringWithFormat:@"Error %d", (int)error.code]
                               message:error.localizedDescription
                               details:error.domain];
}


@interface FLTSavePhotoDelegate : NSObject <AVCapturePhotoCaptureDelegate>
@property(readonly, nonatomic) NSString *path;
@property(readonly, nonatomic) FlutterResult result;
@property(readonly, nonatomic) CMMotionManager *motionManager;
@property(readonly, nonatomic) AVCaptureDevicePosition cameraPosition;

- initWithPath:(NSString *)filename
        result:(FlutterResult)result
 motionManager:(CMMotionManager *)motionManager
cameraPosition:(AVCaptureDevicePosition)cameraPosition;
@end

@interface FLTImageStreamHandler : NSObject <FlutterStreamHandler>
@property FlutterEventSink eventSink;
@end

@implementation FLTImageStreamHandler

- (FlutterError *_Nullable)onCancelWithArguments:(id _Nullable)arguments {
    _eventSink = nil;
    return nil;
}

- (FlutterError *_Nullable)onListenWithArguments:(id _Nullable)arguments
                                       eventSink:(nonnull FlutterEventSink)events {
    _eventSink = events;
    return nil;
}
@end

// Used to keep the delegate alive until
// didFinishProcessingPhotoSampleBuffer.
@implementation FLTSavePhotoDelegate {
    FLTSavePhotoDelegate *selfReference;
}

- initWithPath:(NSString *)path
        result:(FlutterResult)result
 motionManager:(CMMotionManager *)motionManager
cameraPosition:(AVCaptureDevicePosition)cameraPosition {
    self = [super init];
    NSAssert(self, @"super init cannot be nil");
    _path = path;
    _result = result;
    _motionManager = motionManager;
    _cameraPosition = cameraPosition;
    selfReference = self;
    return self;
}

- (void)captureOutput:(AVCapturePhotoOutput *)output
didFinishProcessingPhotoSampleBuffer:(CMSampleBufferRef)photoSampleBuffer
previewPhotoSampleBuffer:(CMSampleBufferRef)previewPhotoSampleBuffer
     resolvedSettings:(AVCaptureResolvedPhotoSettings *)resolvedSettings
      bracketSettings:(AVCaptureBracketedStillImageSettings *)bracketSettings
                error:(NSError *)error {
    selfReference = nil;
    if (error) {
        _result(getFlutterError(error));
        return;
    }
    NSData *data = [AVCapturePhotoOutput
                    JPEGPhotoDataRepresentationForJPEGSampleBuffer:photoSampleBuffer
                    previewPhotoSampleBuffer:previewPhotoSampleBuffer];
    UIImage *image = [UIImage imageWithCGImage:[UIImage imageWithData:data].CGImage
                                         scale:1.0
                                   orientation:[self getImageRotation]];
    // TODO(sigurdm): Consider writing file asynchronously.
    bool success = [UIImageJPEGRepresentation(image, 1.0) writeToFile:_path atomically:YES];
    if (!success) {
        _result([FlutterError errorWithCode:@"IOError" message:@"Unable to write file" details:nil]);
        return;
    }
    _result(nil);
}

- (UIImageOrientation)getImageRotation {
    float const threshold = 45.0;
    BOOL (^isNearValue)(float value1, float value2) = ^BOOL(float value1, float value2) {
        return fabsf(value1 - value2) < threshold;
    };
    BOOL (^isNearValueABS)(float value1, float value2) = ^BOOL(float value1, float value2) {
        return isNearValue(fabsf(value1), fabsf(value2));
    };
    float yxAtan = (atan2(_motionManager.accelerometerData.acceleration.y,
                          _motionManager.accelerometerData.acceleration.x)) *
    180 / M_PI;
    NSLog(@"getImageRotation: '%f'", yxAtan);
    if (isNearValue(-90.0, yxAtan)) {
        return UIImageOrientationRight;
    } else if (isNearValueABS(180.0, yxAtan)) {
        return _cameraPosition == AVCaptureDevicePositionBack ? UIImageOrientationUp
        : UIImageOrientationDown;
    } else if (isNearValueABS(0.0, yxAtan)) {
    } else if (isNearValue(90.0, yxAtan)) {
        return UIImageOrientationLeft;
    }
    // If none of the above, then the device is likely facing straight down or straight up -- just
    // pick something arbitrary
    // TODO: Maybe use the UIInterfaceOrientation if in these scenarios
    return UIImageOrientationUp;
}
@end

// Mirrors ResolutionPreset in camera.dart
typedef enum {
    veryLow,
    low,
    medium,
    high,
    veryHigh,
    ultraHigh,
    max,
} ResolutionPreset;

static ResolutionPreset getResolutionPresetForString(NSString *preset) {
    if ([preset isEqualToString:@"veryLow"]) {
        return veryLow;
    } else if ([preset isEqualToString:@"low"]) {
        return low;
    } else if ([preset isEqualToString:@"medium"]) {
        return medium;
    } else if ([preset isEqualToString:@"high"]) {
        return high;
    } else if ([preset isEqualToString:@"veryHigh"]) {
        return veryHigh;
    } else if ([preset isEqualToString:@"ultraHigh"]) {
        return ultraHigh;
    } else if ([preset isEqualToString:@"max"]) {
        return max;
    } else {
        NSError *error = [NSError errorWithDomain:NSCocoaErrorDomain
                                             code:NSURLErrorUnknown
                                         userInfo:@{
                                             NSLocalizedDescriptionKey : [NSString
                                                                          stringWithFormat:@"Unknown resolution preset %@", preset]
                                         }];
        @throw error;
    }
}

@interface FLTCam : NSObject <FlutterTexture,
AVCaptureVideoDataOutputSampleBufferDelegate,
AVCaptureAudioDataOutputSampleBufferDelegate,
FlutterStreamHandler>
@property(readonly, nonatomic) int64_t textureId;
@property(nonatomic, copy) void (^onFrameAvailable)();
@property BOOL enableAudio;
@property(nonatomic) FlutterEventChannel *eventChannel;
@property(nonatomic) FLTImageStreamHandler *imageStreamHandler;
@property(nonatomic) FlutterEventSink eventSink;
@property(readonly, nonatomic) AVCaptureSession *captureSession;
@property(readonly, nonatomic) AVCaptureDevice *captureDevice;
@property(readonly, nonatomic) AVCapturePhotoOutput *capturePhotoOutput;
@property(readonly, nonatomic) AVCaptureVideoDataOutput *captureVideoOutput;
@property(readonly, nonatomic) AVCaptureInput *captureVideoInput;
@property(readonly) CVPixelBufferRef volatile latestPixelBuffer;
@property(readonly, nonatomic) CGSize previewSize;
@property(readonly, nonatomic) CGSize captureSize;
@property(readonly, nonatomic) CGSize streamingSize;
@property(strong, nonatomic) AVAssetWriter *videoWriter;
@property(strong, nonatomic) AVAssetWriterInput *videoWriterInput;
@property(strong, nonatomic) AVAssetWriterInput *audioWriterInput;
@property(strong, nonatomic) AVAssetWriterInputPixelBufferAdaptor *assetWriterPixelBufferAdaptor;
@property(strong, nonatomic) AVCaptureVideoDataOutput *videoOutput;
@property(strong, nonatomic) AVCaptureAudioDataOutput *audioOutput;
@property(strong, nonatomic) FlutterRTMPStreaming *rtmpStream;
@property(assign, nonatomic) BOOL isRecording;


@property(assign, nonatomic) BOOL isRecordingPaused;
@property(assign, nonatomic) BOOL isStreaming;
@property(assign, nonatomic) BOOL isStreamingPaused;
@property(assign, nonatomic) BOOL videoIsDisconnected;
@property(assign, nonatomic) BOOL audioIsDisconnected;
@property(assign, nonatomic) BOOL isAudioSetup;
@property(assign, nonatomic) BOOL isStreamingImages;
@property(assign, nonatomic) ResolutionPreset resolutionPreset;
@property(assign, nonatomic) ResolutionPreset streamingPreset;
@property(assign, nonatomic) CMTime lastVideoSampleTime;
@property(assign, nonatomic) CMTime lastAudioSampleTime;
@property(assign, nonatomic) CMTime videoTimeOffset;
@property(assign, nonatomic) CMTime audioTimeOffset;
@property(nonatomic) CMMotionManager *motionManager;
@property AVAssetWriterInputPixelBufferAdaptor *videoAdaptor;
- (instancetype)initWithCameraName:(NSString *)cameraName
                  resolutionPreset:(NSString *)resolutionPreset
                   streamingPreset:(NSString *)streamingPreset
                       enableAudio:(BOOL)enableAudio
                     dispatchQueue:(dispatch_queue_t)dispatchQueue
                             error:(NSError **)error;

- (void)start;
- (void)stop;
- (void)startVideoRecordingAtPath:(NSString *)path result:(FlutterResult)result;
- (void)startVideoStreamingAtUrl:(NSString *)url bitrate:(NSNumber *)bitrate result:(FlutterResult)result;
- (void)startVideoRecordingAndStreamingAtUrl:(NSString *)url bitrate:(NSNumber *)bitrate filePath:(NSString *)filePath result:(FlutterResult)result;
- (void)startImageStreamWithMessenger:(NSObject<FlutterBinaryMessenger> *)messenger;
- (void)stopImageStream;
- (void)captureToFile:(NSString *)filename result:(FlutterResult)result;
- (void)switchCamera:(FlutterResult)result;
@end

@implementation FLTCam {
    dispatch_queue_t _dispatchQueue;
}
// Format used for video and image streaming.
FourCharCode const videoFormat = kCVPixelFormatType_32BGRA;

- (void)emitEvent:(NSDictionary *)event {
    FlutterEventSink sink = _eventSink;
    if (!sink) {
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        sink(event);
    });
}

- (void)emitErrorWithCode:(NSString *)code description:(NSString *)description {
    [self emitEvent:@{
        @"event" : @"error",
        @"errorCode" : code ?: @"UNKNOWN",
        @"errorDescription" : description ?: @"Unknown error"
    }];
}

- (instancetype)initWithCameraName:(NSString *)cameraName
                  resolutionPreset:(NSString *)resolutionPreset
                   streamingPreset:(NSString *)streamingPreset
                       enableAudio:(BOOL)enableAudio
                     dispatchQueue:(dispatch_queue_t)dispatchQueue
                             error:(NSError **)error {
    self = [super init];
    NSAssert(self, @"super init cannot be nil");
    @try {
        _resolutionPreset = getResolutionPresetForString(resolutionPreset);
    } @catch (NSError *e) {
        *error = e;
    }
    @try {
        _streamingPreset = getResolutionPresetForString(streamingPreset);
    } @catch (NSError *e) {
        *error = e;
    }
    _enableAudio = enableAudio;
    _dispatchQueue = dispatchQueue;
    _captureSession = [[AVCaptureSession alloc] init];
    
    _captureDevice = [AVCaptureDevice deviceWithUniqueID:cameraName];
    NSError *localError = nil;
    _captureVideoInput = [AVCaptureDeviceInput deviceInputWithDevice:_captureDevice
                                                               error:&localError];
    if (localError) {
        *error = localError;
        return nil;
    }
    
    _captureVideoOutput = [AVCaptureVideoDataOutput new];
    _captureVideoOutput.videoSettings =
    @{(NSString *)kCVPixelBufferPixelFormatTypeKey : @(videoFormat)};
    [_captureVideoOutput setAlwaysDiscardsLateVideoFrames:YES];
    // Keep capture callbacks off main thread to avoid UI lockups under load.
    [_captureVideoOutput setSampleBufferDelegate:self queue:_dispatchQueue];
    
    AVCaptureConnection *connection =
    [AVCaptureConnection connectionWithInputPorts:_captureVideoInput.ports
                                           output:_captureVideoOutput];
    if ([_captureDevice position] == AVCaptureDevicePositionFront) {
        connection.videoMirrored = YES;
    }
    connection.videoOrientation = AVCaptureVideoOrientationPortrait;
    [_captureSession addInputWithNoConnections:_captureVideoInput];
    [_captureSession addOutputWithNoConnections:_captureVideoOutput];
    [_captureSession addConnection:connection];
    _capturePhotoOutput = [AVCapturePhotoOutput new];
    [_capturePhotoOutput setHighResolutionCaptureEnabled:YES];
    [_captureSession addOutput:_capturePhotoOutput];
    _motionManager = [[CMMotionManager alloc] init];
    [_motionManager startAccelerometerUpdates];
    
    [self setCaptureSessionPreset:_resolutionPreset];
    _captureSize = _previewSize;
    return self;
}

- (void)start {
    [_captureSession startRunning];
}

- (void)stop {
    [_captureSession stopRunning];
}

- (void)switchCamera:(FlutterResult)result {
    AVCaptureDevicePosition position = _captureDevice.position;
    AVCaptureDevicePosition targetPosition = (position == AVCaptureDevicePositionBack) ? AVCaptureDevicePositionFront : AVCaptureDevicePositionBack;
    
    AVCaptureDevice *newDevice = nil;
    AVCaptureDeviceDiscoverySession *discoverySession = [AVCaptureDeviceDiscoverySession
                                                         discoverySessionWithDeviceTypes:@[ AVCaptureDeviceTypeBuiltInWideAngleCamera ]
                                                         mediaType:AVMediaTypeVideo
                                                         position:targetPosition];
    for (AVCaptureDevice *device in discoverySession.devices) {
        if (device.position == targetPosition) {
            newDevice = device;
            break;
        }
    }
    
    if (newDevice) {
        NSError *error = nil;
        AVCaptureDeviceInput *newInput = [AVCaptureDeviceInput deviceInputWithDevice:newDevice error:&error];
        if (error) {
            result(getFlutterError(error));
            return;
        }
        
        [_captureSession beginConfiguration];
        
        for (AVCaptureConnection *connection in [_captureVideoOutput connections]) {
            [_captureSession removeConnection:connection];
        }
        
        [_captureSession removeInput:_captureVideoInput];
        
        if ([_captureSession canAddInput:newInput]) {
            [_captureSession addInputWithNoConnections:newInput];
            _captureVideoInput = newInput;
            _captureDevice = newDevice;
            
            AVCaptureConnection *newConnection = [AVCaptureConnection connectionWithInputPorts:_captureVideoInput.ports output:_captureVideoOutput];
            newConnection.videoOrientation = AVCaptureVideoOrientationPortrait;
            if (targetPosition == AVCaptureDevicePositionFront) {
                newConnection.videoMirrored = YES;
            }
            
            if ([_captureSession canAddConnection:newConnection]) {
                [_captureSession addConnection:newConnection];
            }
        } else {
            [_captureSession addInputWithNoConnections:_captureVideoInput];
            AVCaptureConnection *oldConnection = [AVCaptureConnection connectionWithInputPorts:_captureVideoInput.ports output:_captureVideoOutput];
            oldConnection.videoOrientation = AVCaptureVideoOrientationPortrait;
            if (position == AVCaptureDevicePositionFront) {
                oldConnection.videoMirrored = YES;
            }
            [_captureSession addConnection:oldConnection];
            
            result([FlutterError errorWithCode:@"Error" message:@"Could not add new camera input" details:nil]);
            [_captureSession commitConfiguration];
            return;
        }
        
        [_captureSession commitConfiguration];
        result(nil);
    } else {
        result([FlutterError errorWithCode:@"Error" message:@"No other camera found" details:nil]);
    }
}

- (void)captureToFile:(NSString *)path result:(FlutterResult)result {
    AVCapturePhotoSettings *settings = [AVCapturePhotoSettings photoSettings];
    if (_resolutionPreset == max) {
        [settings setHighResolutionPhotoEnabled:YES];
    }
    [_capturePhotoOutput
     capturePhotoWithSettings:settings
     delegate:[[FLTSavePhotoDelegate alloc] initWithPath:path
                                                  result:result
                                           motionManager:_motionManager
                                          cameraPosition:_captureDevice.position]];
}

- (void)setCaptureSessionPreset:(ResolutionPreset)resolutionPreset {
    switch (resolutionPreset) {
        case max:
            if ([_captureSession canSetSessionPreset:AVCaptureSessionPresetHigh]) {
                _captureSession.sessionPreset = AVCaptureSessionPresetHigh;
                _previewSize =
                CGSizeMake(_captureDevice.activeFormat.highResolutionStillImageDimensions.width,
                           _captureDevice.activeFormat.highResolutionStillImageDimensions.height);
                break;
            }
        case ultraHigh:
            if ([_captureSession canSetSessionPreset:AVCaptureSessionPreset3840x2160]) {
                _captureSession.sessionPreset = AVCaptureSessionPreset3840x2160;
                _previewSize = CGSizeMake(3840, 2160);
                break;
            }
        case veryHigh:
            if ([_captureSession canSetSessionPreset:AVCaptureSessionPreset1920x1080]) {
                _captureSession.sessionPreset = AVCaptureSessionPreset1920x1080;
                _previewSize = CGSizeMake(1920, 1080);
                break;
            }
        case high:
            if ([_captureSession canSetSessionPreset:AVCaptureSessionPreset1280x720]) {
                _captureSession.sessionPreset = AVCaptureSessionPreset1280x720;
                _previewSize = CGSizeMake(1280, 720);
                break;
            }
        case medium:
            if ([_captureSession canSetSessionPreset:AVCaptureSessionPreset640x480]) {
                _captureSession.sessionPreset = AVCaptureSessionPreset640x480;
                _previewSize = CGSizeMake(640, 480);
                break;
            }
        case low:
            if ([_captureSession canSetSessionPreset:AVCaptureSessionPreset352x288]) {
                _captureSession.sessionPreset = AVCaptureSessionPreset352x288;
                _previewSize = CGSizeMake(352, 288);
                break;
            }
        default:
            if ([_captureSession canSetSessionPreset:AVCaptureSessionPresetLow]) {
                _captureSession.sessionPreset = AVCaptureSessionPresetLow;
                _previewSize = CGSizeMake(352, 288);
            } else {
                NSError *error =
                [NSError errorWithDomain:NSCocoaErrorDomain
                                    code:NSURLErrorUnknown
                                userInfo:@{
                                    NSLocalizedDescriptionKey :
                                        @"No capture session available for current capture session."
                                }];
                @throw error;
            }
    }
}

- (CGSize)rigattaCaptureDimensionsFromDevice {
    CMFormatDescriptionRef desc = _captureDevice.activeFormat.formatDescription;
    if (!desc) {
        return _streamingSize;
    }
    CMVideoDimensions dim = CMVideoFormatDescriptionGetDimensions(desc);
    CGFloat w = (CGFloat)dim.width;
    CGFloat h = (CGFloat)dim.height;
    for (AVCaptureConnection *conn in _captureVideoOutput.connections) {
        if (conn.isVideoOrientationSupported &&
            conn.videoOrientation == AVCaptureVideoOrientationPortrait &&
            w > h) {
            return CGSizeMake(h, w);
        }
    }
    return CGSizeMake(w, h);
}

- (void)setStreamingSessionPreset:(ResolutionPreset)resolutionPreset {
    // Encoder size must match AVCapture output — apply session preset, not only _streamingSize.
    if (_captureSession.isRunning) {
        [_captureSession beginConfiguration];
    }
    switch (resolutionPreset) {
        case max:
            if ([_captureSession canSetSessionPreset:AVCaptureSessionPresetHigh]) {
                _captureSession.sessionPreset = AVCaptureSessionPresetHigh;
                _streamingSize =
                CGSizeMake(_captureDevice.activeFormat.highResolutionStillImageDimensions.width,
                           _captureDevice.activeFormat.highResolutionStillImageDimensions.height);
                break;
            }
        case ultraHigh:
            if ([_captureSession canSetSessionPreset:AVCaptureSessionPreset3840x2160]) {
                _captureSession.sessionPreset = AVCaptureSessionPreset3840x2160;
                _streamingSize = CGSizeMake(3840, 2160);
                break;
            }
        case veryHigh:
            if ([_captureSession canSetSessionPreset:AVCaptureSessionPreset1920x1080]) {
                _captureSession.sessionPreset = AVCaptureSessionPreset1920x1080;
                _streamingSize = CGSizeMake(1920, 1080);
                break;
            }
        case high:
            if ([_captureSession canSetSessionPreset:AVCaptureSessionPreset1280x720]) {
                _captureSession.sessionPreset = AVCaptureSessionPreset1280x720;
                _streamingSize = CGSizeMake(1280, 720);
                break;
            }
        case medium:
            if ([_captureSession canSetSessionPreset:AVCaptureSessionPreset640x480]) {
                _captureSession.sessionPreset = AVCaptureSessionPreset640x480;
                _streamingSize = CGSizeMake(640, 480);
                break;
            }
        case low:
            if ([_captureSession canSetSessionPreset:AVCaptureSessionPreset352x288]) {
                _captureSession.sessionPreset = AVCaptureSessionPreset352x288;
                _streamingSize = CGSizeMake(352, 288);
                break;
            }
        default:
            if ([_captureSession canSetSessionPreset:AVCaptureSessionPresetLow]) {
                _captureSession.sessionPreset = AVCaptureSessionPresetLow;
                _streamingSize = CGSizeMake(352, 288);
            } else {
                NSError *error =
                [NSError errorWithDomain:NSCocoaErrorDomain
                                    code:NSURLErrorUnknown
                                userInfo:@{
                                    NSLocalizedDescriptionKey :
                                        @"No capture session available for current capture session."
                                }];
                @throw error;
            }
    }
    if (_captureSession.isRunning) {
        [_captureSession commitConfiguration];
    }
}


- (void)captureOutput:(AVCaptureOutput *)output
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
       fromConnection:(AVCaptureConnection *)connection {
    if (output == _captureVideoOutput) {
        CVPixelBufferRef newBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
        CFRetain(newBuffer);
        CVPixelBufferRef old = _latestPixelBuffer;
        while (!OSAtomicCompareAndSwapPtrBarrier(old, newBuffer, (void **)&_latestPixelBuffer)) {
            old = _latestPixelBuffer;
        }
        if (old != nil) {
            CFRelease(old);
        }
        if (_onFrameAvailable) {
            _onFrameAvailable();
        }
    }
    if (!CMSampleBufferDataIsReady(sampleBuffer)) {
        _eventSink(@{
            @"event" : @"error",
            @"errorDescription" : @"sample buffer is not ready. Skipping sample"
                   });
        return;
    }
    if (_isStreamingImages) {
        if (_imageStreamHandler.eventSink) {
            CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
            CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
            
            size_t imageWidth = CVPixelBufferGetWidth(pixelBuffer);
            size_t imageHeight = CVPixelBufferGetHeight(pixelBuffer);
            
            NSMutableArray *planes = [NSMutableArray array];
            
            const Boolean isPlanar = CVPixelBufferIsPlanar(pixelBuffer);
            size_t planeCount;
            if (isPlanar) {
                planeCount = CVPixelBufferGetPlaneCount(pixelBuffer);
            } else {
                planeCount = 1;
            }
            
            for (int i = 0; i < planeCount; i++) {
                void *planeAddress;
                size_t bytesPerRow;
                size_t height;
                size_t width;
                
                if (isPlanar) {
                    planeAddress = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, i);
                    bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, i);
                    height = CVPixelBufferGetHeightOfPlane(pixelBuffer, i);
                    width = CVPixelBufferGetWidthOfPlane(pixelBuffer, i);
                } else {
                    planeAddress = CVPixelBufferGetBaseAddress(pixelBuffer);
                    bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer);
                    height = CVPixelBufferGetHeight(pixelBuffer);
                    width = CVPixelBufferGetWidth(pixelBuffer);
                }
                
                NSNumber *length = @(bytesPerRow * height);
                NSData *bytes = [NSData dataWithBytes:planeAddress length:length.unsignedIntegerValue];
                
                NSMutableDictionary *planeBuffer = [NSMutableDictionary dictionary];
                planeBuffer[@"bytesPerRow"] = @(bytesPerRow);
                planeBuffer[@"width"] = @(width);
                planeBuffer[@"height"] = @(height);
                planeBuffer[@"bytes"] = [FlutterStandardTypedData typedDataWithBytes:bytes];
                
                [planes addObject:planeBuffer];
            }
            
            NSMutableDictionary *imageBuffer = [NSMutableDictionary dictionary];
            imageBuffer[@"width"] = [NSNumber numberWithUnsignedLong:imageWidth];
            imageBuffer[@"height"] = [NSNumber numberWithUnsignedLong:imageHeight];
            imageBuffer[@"format"] = @(videoFormat);
            imageBuffer[@"planes"] = planes;
            
            _imageStreamHandler.eventSink(imageBuffer);
            
            CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
        }
    }
    if (_isStreaming && !_isStreamingPaused) {
        CFRetain(sampleBuffer);
        if (output == _captureVideoOutput) {
            static BOOL loggedVideo = NO;
            if (!loggedVideo) {
                CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
                size_t pw = pb ? CVPixelBufferGetWidth(pb) : 0;
                size_t ph = pb ? CVPixelBufferGetHeight(pb) : 0;
                NSLog(@"[RIGATTA] First VIDEO frame → rtmp %zux%zu unsent=%ld",
                      pw, ph, (long)[_rtmpStream unsentFrameCount]);
                loggedVideo = YES;
            }
            RigattaWatchdogTickVideoFrame();
            [_rtmpStream addVideoDataWithBuffer:sampleBuffer ];
        } else {
            static BOOL loggedAudio = NO;
            if (!loggedAudio) {
                NSLog(@"[RIGATTA] First AUDIO frame sent to rtmpStream");
                loggedAudio = YES;
            }
            RigattaWatchdogTickAudioFrame();
            [_rtmpStream addAudioDataWithBuffer:sampleBuffer ];
        }
        CFRelease(sampleBuffer);
    }
    if (_isRecording && !_isRecordingPaused) {
        if (_videoWriter.status == AVAssetWriterStatusFailed) {
            _eventSink(@{
                @"event" : @"error",
                @"errorDescription" : [NSString stringWithFormat:@"%@", _videoWriter.error]
                       });
            return;
        }
        
        CFRetain(sampleBuffer);
        CMTime currentSampleTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
        
        if (_videoWriter.status != AVAssetWriterStatusWriting) {
            [_videoWriter startWriting];
            [_videoWriter startSessionAtSourceTime:currentSampleTime];
            // [self newAudioSample:sampleBuffer];
        }
        
        if (output == _captureVideoOutput) {
            if (_videoIsDisconnected) {
                _videoIsDisconnected = NO;
                
                if (_videoTimeOffset.value == 0) {
                    _videoTimeOffset = CMTimeSubtract(currentSampleTime, _lastVideoSampleTime);
                } else {
                    CMTime offset = CMTimeSubtract(currentSampleTime, _lastVideoSampleTime);
                    _videoTimeOffset = CMTimeAdd(_videoTimeOffset, offset);
                }
                
                return;
            }
            
            _lastVideoSampleTime = currentSampleTime;
            
            CVPixelBufferRef nextBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
            CMTime nextSampleTime = CMTimeSubtract(_lastVideoSampleTime, _videoTimeOffset);
            [_videoAdaptor appendPixelBuffer:nextBuffer withPresentationTime:nextSampleTime];
        } else {
            CMTime dur = CMSampleBufferGetDuration(sampleBuffer);
            
            if (dur.value > 0) {
                currentSampleTime = CMTimeAdd(currentSampleTime, dur);
            }
            
            if (_audioIsDisconnected) {
                _audioIsDisconnected = NO;
                
                if (_audioTimeOffset.value == 0) {
                    _audioTimeOffset = CMTimeSubtract(currentSampleTime, _lastAudioSampleTime);
                } else {
                    CMTime offset = CMTimeSubtract(currentSampleTime, _lastAudioSampleTime);
                    _audioTimeOffset = CMTimeAdd(_audioTimeOffset, offset);
                }
                
                return;
            }
            
            _lastAudioSampleTime = currentSampleTime;
            
            if (_audioTimeOffset.value != 0) {
                CFRelease(sampleBuffer);
                sampleBuffer = [self adjustTime:sampleBuffer by:_audioTimeOffset];
            }
            
            [self newAudioSample:sampleBuffer];
        }
        
        CFRelease(sampleBuffer);
    }
}

- (CMSampleBufferRef)adjustTime:(CMSampleBufferRef)sample by:(CMTime)offset {
    CMItemCount count;
    CMSampleBufferGetSampleTimingInfoArray(sample, 0, nil, &count);
    CMSampleTimingInfo *pInfo = malloc(sizeof(CMSampleTimingInfo) * count);
    CMSampleBufferGetSampleTimingInfoArray(sample, count, pInfo, &count);
    for (CMItemCount i = 0; i < count; i++) {
        pInfo[i].decodeTimeStamp = CMTimeSubtract(pInfo[i].decodeTimeStamp, offset);
        pInfo[i].presentationTimeStamp = CMTimeSubtract(pInfo[i].presentationTimeStamp, offset);
    }
    CMSampleBufferRef sout;
    CMSampleBufferCreateCopyWithNewTiming(nil, sample, count, pInfo, &sout);
    free(pInfo);
    return sout;
}

- (void)newVideoSample:(CMSampleBufferRef)sampleBuffer {
    if (_videoWriter.status != AVAssetWriterStatusWriting) {
        if (_videoWriter.status == AVAssetWriterStatusFailed) {
            _eventSink(@{
                @"event" : @"error",
                @"errorDescription" : [NSString stringWithFormat:@"%@", _videoWriter.error]
                       });
        }
        return;
    }
    if (_videoWriterInput.readyForMoreMediaData) {
        if (![_videoWriterInput appendSampleBuffer:sampleBuffer]) {
            _eventSink(@{
                @"event" : @"error",
                @"errorDescription" :
                    [NSString stringWithFormat:@"%@", @"Unable to write to video input"]
                       });
        }
    }
}

- (void)newAudioSample:(CMSampleBufferRef)sampleBuffer {
    if (_videoWriter.status != AVAssetWriterStatusWriting) {
        if (_videoWriter.status == AVAssetWriterStatusFailed) {
            _eventSink(@{
                @"event" : @"error",
                @"errorDescription" : [NSString stringWithFormat:@"%@", _videoWriter.error]
                       });
        }
        return;
    }
    if (_audioWriterInput.readyForMoreMediaData) {
        if (![_audioWriterInput appendSampleBuffer:sampleBuffer]) {
            _eventSink(@{
                @"event" : @"error",
                @"errorDescription" :
                    [NSString stringWithFormat:@"%@", @"Unable to write to audio input"]
                       });
        }
    }
}

- (void)close {
    [_captureSession stopRunning];
    for (AVCaptureInput *input in [_captureSession inputs]) {
        [_captureSession removeInput:input];
    }
    for (AVCaptureOutput *output in [_captureSession outputs]) {
        [_captureSession removeOutput:output];
    }
}

- (void)dealloc {
    if (_latestPixelBuffer) {
        CFRelease(_latestPixelBuffer);
    }
    [_motionManager stopAccelerometerUpdates];
}

- (CVPixelBufferRef)copyPixelBuffer {
    CVPixelBufferRef pixelBuffer = _latestPixelBuffer;
    while (!OSAtomicCompareAndSwapPtrBarrier(pixelBuffer, nil, (void **)&_latestPixelBuffer)) {
        pixelBuffer = _latestPixelBuffer;
    }
    
    return pixelBuffer;
}

- (FlutterError *_Nullable)onCancelWithArguments:(id _Nullable)arguments {
    _eventSink = nil;
    // need to unregister stream handler when disposing the camera
    [_eventChannel setStreamHandler:nil];
    return nil;
}

- (FlutterError *_Nullable)onListenWithArguments:(id _Nullable)arguments
                                       eventSink:(nonnull FlutterEventSink)events {
    _eventSink = events;
    return nil;
}

- (void)startVideoRecordingAtPath:(NSString *)path result:(FlutterResult)result {
    if (!_isRecording) {
        if (![self setupWriterForPath:path]) {
            _eventSink(@{@"event" : @"error", @"errorDescription" : @"Setup Writer Failed"});
            return;
        }
        _isRecording = YES;
        _isRecordingPaused = NO;
        _videoTimeOffset = CMTimeMake(0, 1);
        _audioTimeOffset = CMTimeMake(0, 1);
        _videoIsDisconnected = NO;
        _audioIsDisconnected = NO;
        result(nil);
    } else {
        _eventSink(@{@"event" : @"error", @"errorDescription" : @"Video is already recording!"});
    }
}

- (void)pauseVideoRecording {
    _isRecordingPaused = YES;
    _videoIsDisconnected = YES;
    _audioIsDisconnected = YES;
}

- (void)resumeVideoRecording {
    _isRecordingPaused = NO;
}

- (void)pauseVideoStreaming {
    _isStreamingPaused = YES;
    [_rtmpStream pauseVideoStreaming];
}

- (void)resumeVideoStreaming {
    _isStreamingPaused = NO;
    [_rtmpStream resumeVideoStreaming];
}

- (NSDictionary*)getStreamStatistics {
    return [_rtmpStream getStreamStatistics];
}



- (void)startVideoStreamingAtUrl:(NSString *)url bitrate:(NSNumber *)bitrate result:(FlutterResult)result {
    RigattaTrace([NSString stringWithFormat:@"checkpoint 1 startVideoStreamingAtUrl url=%@ bitrate=%@ size=%.0fx%.0f", url, bitrate, _streamingSize.width, _streamingSize.height]);
    if (_isStreaming) {
        [self emitErrorWithCode:@"ALREADY_STREAMING" description:@"Video is already streaming!"];
        return;
    }
    if (bitrate == nil || [bitrate isEqualToNumber:@0]) {
        bitrate = [NSNumber numberWithInt:160 * 1000];
    }
    // Return to Flutter immediately — ALL heavy work (AVCaptureSession + RTMP) runs async
    result(nil);
    _isStreaming = YES;
    _isStreamingPaused = NO;
    _videoTimeOffset = CMTimeMake(0, 1);
    _audioTimeOffset = CMTimeMake(0, 1);
    _videoIsDisconnected = NO;
    _audioIsDisconnected = NO;
    NSNumber *bitrateCapture = bitrate;
    NSString *urlCapture = url;
    ResolutionPreset presetCapture = _streamingPreset;
    dispatch_async(_dispatchQueue, ^{
        RigattaTrace(@"checkpoint 2 setupWriterForUrl async start");
        BOOL writerOK = [self setupWriterForUrl:urlCapture];
        RigattaTrace([NSString stringWithFormat:@"checkpoint 3 setupWriterForUrl result=%@", writerOK ? @"YES" : @"NO"]);
        if (!writerOK) {
            [self emitErrorWithCode:@"SETUP_WRITER_FAILED" description:@"Setup Writer Failed"];
            self->_isStreaming = NO;
            return;
        }
        if (self->_rtmpStream == nil) {
            self->_rtmpStream = [[FlutterRTMPStreaming alloc] initWithSink:self->_eventSink];
            RigattaTrace(@"checkpoint 4 FlutterRTMPStreaming created");
        }
        [self setStreamingSessionPreset:presetCapture];
        CGSize sizeCapture = [self rigattaCaptureDimensionsFromDevice];
        if (sizeCapture.width <= 0 || sizeCapture.height <= 0) {
            [self emitErrorWithCode:@"INVALID_STREAM_SIZE"
                        description:[NSString stringWithFormat:@"Invalid streaming size %.0fx%.0f", sizeCapture.width, sizeCapture.height]];
            self->_isStreaming = NO;
            return;
        }
        RigattaTrace([NSString stringWithFormat:@"checkpoint 5 openWithUrl width=%.0f height=%.0f bitrate=%d", sizeCapture.width, sizeCapture.height, bitrateCapture.intValue]);
        RigattaWatchdogStart(self->_dispatchQueue);
        [self->_rtmpStream openWithUrl:urlCapture width:sizeCapture.width height:sizeCapture.height bitrate:bitrateCapture.integerValue];
        RigattaTrace(@"checkpoint 6 openWithUrl returned");
    });
}


- (void)startVideoRecordingAndStreamingAtUrl:(NSString *)url bitrate:(NSNumber *)bitrate filePath:(NSString *)filePath result:(FlutterResult)result {
    if (!_isStreaming && !_isRecording) {
        if (![self setupWriterForUrl:url ]) {
            _eventSink(@{@"event" : @"error", @"errorDescription" : @"Setup Writer Failed"});
            return;
        }
        if (![self setupWriterForPath:filePath ]) {
            _eventSink(@{@"event" : @"error", @"errorDescription" : @"Setup Writer Failed"});
            return;
        }
        
        _rtmpStream = [[FlutterRTMPStreaming alloc] initWithSink:_eventSink];
        if (bitrate == nil || bitrate == 0) {
            bitrate = [NSNumber numberWithInt:160 * 1000];
        }

        [self setStreamingSessionPreset:_streamingPreset];

        // Print width and height
        NSLog(@"width: %f", _streamingSize.width);
        NSLog(@"height: %f", _streamingSize.height);

        [_rtmpStream openWithUrl:url width: _streamingSize.width height: _streamingSize.height bitrate: bitrate.integerValue];
        _isStreaming = YES;
        _isStreamingPaused = NO;
        _videoTimeOffset = CMTimeMake(0, 1);
        _audioTimeOffset = CMTimeMake(0, 1);
        _isRecording = YES;
        _isRecordingPaused = NO;
        _videoIsDisconnected = NO;
        _audioIsDisconnected = NO;
        result(nil);
    } else {
        _eventSink(@{@"event" : @"error", @"errorDescription" : @"Video is already recording!"});
    }
}

- (void)stopVideoRecordingOrStreamingWithResult:(FlutterResult)result {
    if (!_isStreaming && !_isRecording) {
        NSError *error =
        [NSError errorWithDomain:NSCocoaErrorDomain
                            code:NSURLErrorResourceUnavailable
                        userInfo:@{NSLocalizedDescriptionKey : @"Video is not recording!"}];
        result(getFlutterError(error));
    } else {
        if (_isRecording) {
            _isRecording = NO;
            if (_videoWriter.status != AVAssetWriterStatusUnknown) {
                [_videoWriter finishWritingWithCompletionHandler:^{
                    if (self->_videoWriter.status == AVAssetWriterStatusCompleted) {
                    } else {
                        self->_eventSink(@{
                            @"event" : @"error",
                            @"errorDescription" : @"AVAssetWriter could not finish writing!"
                                         });
                    }
                }];
            }
        }
        
        if (_isStreaming) {
            _isStreaming = NO;
            RigattaWatchdogStop();
            [_rtmpStream close];
        }
        result(nil);
    }
}

- (void)stopVideoStreamingWithResult:(FlutterResult)result {
    if (!_isStreaming) {
        NSError *error =
        [NSError errorWithDomain:NSCocoaErrorDomain
                            code:NSURLErrorResourceUnavailable
                        userInfo:@{NSLocalizedDescriptionKey : @"Video is not streaming!"}];
        result(getFlutterError(error));
    } else {
        if (_isStreaming) {
            _isStreaming = NO;
            RigattaWatchdogStop();
            [_rtmpStream close];
        }
        result(nil);
    }
}

- (void)stopVideoRecordingWithResult:(FlutterResult)result {
    if (!_isRecording) {
        NSError *error =
        [NSError errorWithDomain:NSCocoaErrorDomain
                            code:NSURLErrorResourceUnavailable
                        userInfo:@{NSLocalizedDescriptionKey : @"Video is not recording!"}];
        result(getFlutterError(error));
    } else {
        _isRecording = NO;
        if (_videoWriter.status != AVAssetWriterStatusUnknown) {
            [_videoWriter finishWritingWithCompletionHandler:^{
                if (self->_videoWriter.status == AVAssetWriterStatusCompleted) {
                } else {
                    self->_eventSink(@{
                        @"event" : @"error",
                        @"errorDescription" : @"AVAssetWriter could not finish writing!"
                                     });
                }
            }];
        }
    }
}

- (void)startImageStreamWithMessenger:(NSObject<FlutterBinaryMessenger> *)messenger {
    if (!_isStreamingImages) {
        FlutterEventChannel *eventChannel =
        [FlutterEventChannel eventChannelWithName:@"plugins.flutter.io/rtmp_publisher/imageStream"
                                  binaryMessenger:messenger];
        
        _imageStreamHandler = [[FLTImageStreamHandler alloc] init];
        [eventChannel setStreamHandler:_imageStreamHandler];
        
        _isStreamingImages = YES;
    } else {
        _eventSink(
                   @{@"event" : @"error", @"errorDescription" : @"Images from camera are already streaming!"});
    }
}

- (void)stopImageStream {
    if (_isStreamingImages) {
        _isStreamingImages = NO;
        _imageStreamHandler = nil;
    } else {
        _eventSink(
                   @{@"event" : @"error", @"errorDescription" : @"Images from camera are not streaming!"});
    }
}

- (BOOL)setupWriterForUrl:(NSString *)path {
    RigattaTrace([NSString stringWithFormat:@"checkpoint W1 setupWriterForUrl enableAudio=%@ isAudioSetup=%@", _enableAudio ? @"YES" : @"NO", _isAudioSetup ? @"YES" : @"NO"]);
    NSError *error = nil;
    NSURL *outputURL;
    if (path != nil) {
        outputURL = [NSURL URLWithString:path];
    } else {
        [self emitErrorWithCode:@"INVALID_URL" description:@"RTMP URL is nil"];
        return NO;
    }
    if (outputURL == nil) {
        [self emitErrorWithCode:@"INVALID_URL_PARSE" description:@"Unable to parse RTMP URL"];
        return NO;
    }
    if (_enableAudio && !_isAudioSetup) {
        RigattaTrace(@"checkpoint W2 audio setup required");
        [self setUpCaptureSessionForAudio];
    }
    
    // Add the audio input
    if (_enableAudio) {
        RigattaTrace(@"checkpoint W3 binding audio delegate");
        [_audioOutput setSampleBufferDelegate:self queue:_dispatchQueue];
    }
    
    RigattaTrace(@"checkpoint W4 binding video delegate");
    [_captureVideoOutput setSampleBufferDelegate:self queue:_dispatchQueue];
    
    return YES;
}

- (BOOL)setupWriterForPath:(NSString *)path {
    NSError *error = nil;
    NSURL *outputURL;
    if (path != nil) {
        outputURL = [NSURL fileURLWithPath:path];
    } else {
        return NO;
    }
    if (_enableAudio && !_isAudioSetup) {
        [self setUpCaptureSessionForAudio];
    }
    _videoWriter = [[AVAssetWriter alloc] initWithURL:outputURL
                                             fileType:AVFileTypeQuickTimeMovie
                                                error:&error];
    NSParameterAssert(_videoWriter);
    if (error) {
        _eventSink(@{@"event" : @"error", @"errorDescription" : error.description});
        return NO;
    }
    NSDictionary *videoSettings = [NSDictionary
                                   dictionaryWithObjectsAndKeys:AVVideoCodecH264, AVVideoCodecKey,
                                   [NSNumber numberWithInt:_previewSize.height], AVVideoWidthKey,
                                   [NSNumber numberWithInt:_previewSize.width], AVVideoHeightKey,
                                   nil];
    _videoWriterInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                           outputSettings:videoSettings];
    
    _videoAdaptor = [AVAssetWriterInputPixelBufferAdaptor
                     assetWriterInputPixelBufferAdaptorWithAssetWriterInput:_videoWriterInput
                     sourcePixelBufferAttributes:@{
                         (NSString *)kCVPixelBufferPixelFormatTypeKey : @(videoFormat)
                     }];
    
    NSParameterAssert(_videoWriterInput);
    _videoWriterInput.expectsMediaDataInRealTime = YES;
    
    // Add the audio input
    if (_enableAudio) {
        AudioChannelLayout acl;
        bzero(&acl, sizeof(acl));
        acl.mChannelLayoutTag = kAudioChannelLayoutTag_Mono;
        NSDictionary *audioOutputSettings = nil;
        // Both type of audio inputs causes output video file to be corrupted.
        audioOutputSettings = [NSDictionary
                               dictionaryWithObjectsAndKeys:[NSNumber numberWithInt:kAudioFormatMPEG4AAC], AVFormatIDKey,
                               [NSNumber numberWithFloat:44100.0], AVSampleRateKey,
                               [NSNumber numberWithInt:1], AVNumberOfChannelsKey,
                               [NSData dataWithBytes:&acl length:sizeof(acl)],
                               AVChannelLayoutKey, nil];
        _audioWriterInput = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                                               outputSettings:audioOutputSettings];
        _audioWriterInput.expectsMediaDataInRealTime = YES;
        
        [_videoWriter addInput:_audioWriterInput];
        [_audioOutput setSampleBufferDelegate:self queue:_dispatchQueue];
    }
    
    [_videoWriter addInput:_videoWriterInput];
    [_captureVideoOutput setSampleBufferDelegate:self queue:_dispatchQueue];
    
    return YES;
}

- (void)setUpCaptureSessionForAudio {
    RigattaTrace(@"checkpoint A1 setUpCaptureSessionForAudio entered");
    NSError *error = nil;
    AVCaptureDevice *audioDevice = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio];
    if (audioDevice == nil) {
        [self emitErrorWithCode:@"NO_AUDIO_DEVICE" description:@"No audio capture device available"];
        return;
    }
    AVCaptureDeviceInput *audioInput = [AVCaptureDeviceInput deviceInputWithDevice:audioDevice
                                                                             error:&error];
    if (error) {
        [self emitErrorWithCode:@"AUDIO_INPUT_ERROR" description:error.description];
        return;
    }
    _audioOutput = [[AVCaptureAudioDataOutput alloc] init];
    
    RigattaTrace(@"checkpoint A2 begin audio captureSession config");
    [_captureSession beginConfiguration];
    if ([_captureSession canAddInput:audioInput]) {
        [_captureSession addInput:audioInput];
        if ([_captureSession canAddOutput:_audioOutput]) {
            [_captureSession addOutput:_audioOutput];
            _isAudioSetup = YES;
            RigattaTrace(@"checkpoint A3 audio input/output added");
        } else {
            [self emitErrorWithCode:@"AUDIO_OUTPUT_ATTACH_FAILED"
                        description:@"Unable to add Audio input/output to session capture"];
            _isAudioSetup = NO;
        }
    } else {
        [self emitErrorWithCode:@"AUDIO_INPUT_ATTACH_FAILED"
                    description:@"Unable to add audio input to capture session"];
        _isAudioSetup = NO;
    }
    [_captureSession commitConfiguration];
    RigattaTrace(@"checkpoint A4 commit audio captureSession config");
}
@end

@interface RtmppublisherPlugin ()
@property(readonly, nonatomic) NSObject<FlutterTextureRegistry> *registry;
@property(readonly, nonatomic) NSObject<FlutterBinaryMessenger> *messenger;
@property(readonly, nonatomic) FLTCam *camera;
@end

@implementation RtmppublisherPlugin {
    dispatch_queue_t _dispatchQueue;
}
+ (void)registerWithRegistrar:(NSObject<FlutterPluginRegistrar> *)registrar {
    NSLog(@"RTMP: RtmppublisherPlugin registerWithRegistrar called");
    FlutterMethodChannel *channel =
    [FlutterMethodChannel methodChannelWithName:@"plugins.flutter.io/rtmp_publisher"
                                binaryMessenger:[registrar messenger]];
    RtmppublisherPlugin *instance = [[RtmppublisherPlugin alloc] initWithRegistry:[registrar textures]
                                                                        messenger:[registrar messenger]];
    [registrar addMethodCallDelegate:instance channel:channel];

    FlutterEventChannel *lfliveEvents = [FlutterEventChannel
        eventChannelWithName:@"plugins.flutter.io/rtmp_publisher/lfliveEvents"
             binaryMessenger:[registrar messenger]];
    [lfliveEvents setStreamHandler:[RigattaLFLiveNative shared]];

    [registrar registerViewFactory:[[RigattaLFLivePreviewFactory alloc] init]
                                withId:@"rigatta-lflive-preview"];

    NSLog(@"RTMP: RtmppublisherPlugin registerWithRegistrar completed (LFLive native preview registered)");
}

- (instancetype)initWithRegistry:(NSObject<FlutterTextureRegistry> *)registry
                       messenger:(NSObject<FlutterBinaryMessenger> *)messenger {
    self = [super init];
    NSAssert(self, @"super init cannot be nil");
    _registry = registry;
    _messenger = messenger;
    return self;
}

- (void)handleMethodCall:(FlutterMethodCall *)call result:(FlutterResult)result {
    if (_dispatchQueue == nil) {
        _dispatchQueue = dispatch_queue_create("com.app.rtmp_broadcaster.dispatchqueue", DISPATCH_QUEUE_SERIAL);
    }
    [self handleMethodCallAsync:call result:result];
}

- (void)handleMethodCallAsync:(FlutterMethodCall *)call result:(FlutterResult)result {
    if ([@"availableCameras" isEqualToString:call.method]) {
        AVCaptureDeviceDiscoverySession *discoverySession = [AVCaptureDeviceDiscoverySession
                                                             discoverySessionWithDeviceTypes:@[ AVCaptureDeviceTypeBuiltInWideAngleCamera ]
                                                             mediaType:AVMediaTypeVideo
                                                             position:AVCaptureDevicePositionUnspecified];
        NSArray<AVCaptureDevice *> *devices = discoverySession.devices;
        NSMutableArray<NSDictionary<NSString *, NSObject *> *> *reply =
        [[NSMutableArray alloc] initWithCapacity:devices.count];
        for (AVCaptureDevice *device in devices) {
            NSString *lensFacing;
            switch ([device position]) {
                case AVCaptureDevicePositionBack:
                    lensFacing = @"back";
                    break;
                case AVCaptureDevicePositionFront:
                    lensFacing = @"front";
                    break;
                case AVCaptureDevicePositionUnspecified:
                    lensFacing = @"external";
                    break;
            }
            [reply addObject:@{
                @"name" : [device uniqueID],
                @"lensFacing" : lensFacing,
                @"sensorOrientation" : @90,
            }];
        }
        result(reply);
    } else if ([@"initializeLFLive" isEqualToString:call.method]) {
        NSNumber *enableAudio = call.arguments[@"enableAudio"];
        NSNumber *useBackCamera = call.arguments[@"useBackCamera"];
        [[RigattaLFLiveNative shared] initializeWithEnableAudio:[enableAudio boolValue]
                                                  useBackCamera:[useBackCamera boolValue]];
        result(nil);
    } else if ([@"disposeLFLive" isEqualToString:call.method]) {
        [[RigattaLFLiveNative shared] dispose];
        result(nil);
    } else if ([@"startLFLiveStreaming" isEqualToString:call.method]) {
        [[RigattaLFLiveNative shared] startStreamingWithUrl:call.arguments[@"url"]
                                                    bitrate:[call.arguments[@"bitrate"] intValue]];
        result(nil);
    } else if ([@"stopLFLiveStreaming" isEqualToString:call.method]) {
        [[RigattaLFLiveNative shared] stopStreaming];
        result(nil);
    } else if ([@"switchLFLiveCamera" isEqualToString:call.method]) {
        [[RigattaLFLiveNative shared] switchCamera];
        result(nil);
    } else if ([@"getLFLiveMinZoom" isEqualToString:call.method]) {
        result(@([[RigattaLFLiveNative shared] minZoomLevel]));
    } else if ([@"getLFLiveMaxZoom" isEqualToString:call.method]) {
        result(@([[RigattaLFLiveNative shared] maxZoomLevel]));
    } else if ([@"setLFLiveZoom" isEqualToString:call.method]) {
        [[RigattaLFLiveNative shared] setZoomLevel:[call.arguments[@"zoom"] doubleValue]];
        result(nil);
    } else if ([@"setLFLiveStreamOrientation" isEqualToString:call.method]) {
        [[RigattaLFLiveNative shared] updateStreamOrientation:[call.arguments[@"landscape"] boolValue]];
        result(nil);
    } else if ([@"setLFLiveStreamOrientationLock" isEqualToString:call.method]) {
        [[RigattaLFLiveNative shared] setStreamOrientationLocked:[call.arguments[@"locked"] boolValue]];
        result(nil);
    } else if ([@"initialize" isEqualToString:call.method]) {
        NSString *cameraName = call.arguments[@"cameraName"];
        NSString *resolutionPreset = call.arguments[@"resolutionPreset"];
        NSString *streamingPreset = call.arguments[@"streamingPreset"];
        NSNumber *enableAudio = call.arguments[@"enableAudio"];
        NSError *error;
        FLTCam *cam = [[FLTCam alloc] initWithCameraName:cameraName
                                        resolutionPreset:resolutionPreset
                                         streamingPreset:streamingPreset
                                             enableAudio:[enableAudio boolValue]
                                           dispatchQueue:_dispatchQueue
                                                   error:&error];
        if (error) {
            result(getFlutterError(error));
        } else {
            if (_camera) {
                [_camera close];
            }
            int64_t textureId = [_registry registerTexture:cam];
            _camera = cam;
            NSObject<FlutterTextureRegistry> *registry = _registry;
            cam.onFrameAvailable = ^{
                dispatch_async(dispatch_get_main_queue(), ^{
                    [registry textureFrameAvailable:textureId];
                });
            };
            FlutterEventChannel *eventChannel = [FlutterEventChannel
                                                 eventChannelWithName:[NSString
                                                                       stringWithFormat:@"plugins.flutter.io/rtmp_publisher/cameraEvents%lld",
                                                                       textureId]
                                                 binaryMessenger:_messenger];
            [eventChannel setStreamHandler:cam];
            cam.eventChannel = eventChannel;
            result(@{
                @"textureId" : @(textureId),
                @"previewWidth" : @(cam.previewSize.width),
                @"previewHeight" : @(cam.previewSize.height),
                @"captureWidth" : @(cam.captureSize.width),
                @"captureHeight" : @(cam.captureSize.height),
                   });
            [cam start];
        }
    } else if ([@"startImageStream" isEqualToString:call.method]) {
        [_camera startImageStreamWithMessenger:_messenger];
        result(nil);
    } else if ([@"stopImageStream" isEqualToString:call.method]) {
        [_camera stopImageStream];
        result(nil);
    } else if ([@"switchCamera" isEqualToString:call.method]) {
        [_camera switchCamera:result];
    } else if ([@"pauseVideoRecording" isEqualToString:call.method]) {
        [_camera pauseVideoRecording];
        result(nil);
    } else if ([@"resumeVideoRecording" isEqualToString:call.method]) {
        [_camera resumeVideoRecording];
        result(nil);
    } else if ([@"pauseVideoStreaming" isEqualToString:call.method]) {
        [_camera pauseVideoStreaming];
        result(nil);
    } else if ([@"resumeVideoStreaming" isEqualToString:call.method]) {
        [_camera resumeVideoStreaming];
        result(nil);
    } else if ([@"getStreamStatistics" isEqualToString:call.method]) {
        NSDictionary *dict = [_camera getStreamStatistics];
        result(dict);
    } else {
        NSDictionary *argsMap = call.arguments;
        NSUInteger textureId = ((NSNumber *)argsMap[@"textureId"]).unsignedIntegerValue;
        
        if ([@"takePicture" isEqualToString:call.method]) {
            [_camera captureToFile:call.arguments[@"path"] result:result];
        } else if ([@"dispose" isEqualToString:call.method]) {
            [_registry unregisterTexture:textureId];
            [_camera close];
            _dispatchQueue = nil;
            result(nil);
        } else if ([@"prepareForVideoRecording" isEqualToString:call.method]) {
            [_camera setUpCaptureSessionForAudio];
            result(nil);
        } else if ([@"startVideoRecording" isEqualToString:call.method]) {
            [_camera startVideoRecordingAtPath:call.arguments[@"filePath"] result:result];
        } else if ([@"startVideoStreaming" isEqualToString:call.method]) {
            [_camera startVideoStreamingAtUrl:call.arguments[@"url"] bitrate:call.arguments[@"bitrate"] result:result];
        } else if ([@"startVideoRecordingAndStreaming" isEqualToString:call.method]) {
            [_camera startVideoRecordingAndStreamingAtUrl:call.arguments[@"url"] bitrate:call.arguments[@"bitrate"] filePath:call.arguments[@"filePath"] result:result];
        } else if ([@"stopStreaming" isEqualToString:call.method]) {
            [_camera stopVideoStreamingWithResult:result];
        } else if ([@"stopRecording" isEqualToString:call.method]) {
            [_camera stopVideoRecordingWithResult:result];
        } else if ([@"stopRecordingOrStreaming" isEqualToString:call.method]) {
            [_camera stopVideoRecordingOrStreamingWithResult:result];
        } else if ([@"getMinZoomLevel" isEqualToString:call.method]) {
            if (_camera && _camera.captureDevice) {
                double minZoom = (double)_camera.captureDevice.minAvailableVideoZoomFactor;
                result(@(minZoom));
            } else {
                result(@(1.0));
            }
        } else if ([@"getMaxZoomLevel" isEqualToString:call.method]) {
            if (_camera && _camera.captureDevice) {
                double maxZoom = (double)_camera.captureDevice.maxAvailableVideoZoomFactor;
                result(@(maxZoom));
            } else {
                result(@(1.0));
            }
        } else if ([@"setZoomLevel" isEqualToString:call.method]) {
            NSNumber *zoom = call.arguments[@"zoom"];
            if (_camera && _camera.captureDevice) {
                double zoomValue = [zoom doubleValue];
                double minZoom = (double)_camera.captureDevice.minAvailableVideoZoomFactor;
                double maxZoom = (double)_camera.captureDevice.maxAvailableVideoZoomFactor;
                
                // Validate zoom is within bounds
                if (zoomValue < minZoom || zoomValue > maxZoom) {
                    result([FlutterError errorWithCode:@"ZOOM_ERROR"
                                               message:[NSString stringWithFormat:@"Zoom level out of bounds (should be between %f and %f)", minZoom, maxZoom]
                                               details:nil]);
                    return;
                }
                
                NSError *error = nil;
                if ([_camera.captureDevice lockForConfiguration:&error]) {
                    _camera.captureDevice.videoZoomFactor = zoomValue;
                    [_camera.captureDevice unlockForConfiguration];
                    result(nil);
                } else {
                    result(getFlutterError(error));
                }
            } else {
                result(nil);
            }
        } else {
            result(FlutterMethodNotImplemented);
        }
    }
}

@end
