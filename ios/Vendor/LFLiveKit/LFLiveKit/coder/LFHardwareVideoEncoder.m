//
//  LFHardwareVideoEncoder.m
//  LFLiveKit
//
//  Created by LaiFeng on 16/5/20.
//  Copyright © 2016年 LaiFeng All rights reserved.
//
//  RIGATTA overlay: stock LFLiveKit encoder with VideoToolbox settings that
//  actually drain (Baseline profile cannot use CABAC + B-frame reordering;
//  wrong combo caused VTCompressionSessionEncodeFrame to block ~5th frame
//  with no output callbacks). Copied over Pods copy via ios/Podfile post_install.
//
#import "LFHardwareVideoEncoder.h"
#import <VideoToolbox/VideoToolbox.h>

@interface LFHardwareVideoEncoder (){
    VTCompressionSessionRef compressionSession;
    NSInteger frameCount;
    NSData *sps;
    NSData *pps;
    FILE *fp;
    BOOL enabledWriteVideoFile;
}

@property (nonatomic, strong) LFLiveVideoConfiguration *configuration;
@property (nonatomic, weak) id<LFVideoEncodingDelegate> h264Delegate;
@property (nonatomic) NSInteger currentVideoBitRate;
@property (nonatomic) BOOL isBackGround;

@end

/// Walk entire CMBlockBuffer AVCC layout: repeated (4-byte big-endian length)(NAL bytes).
/// Returns YES only if segments exactly cover [0, totalLength) with no gaps or overflow.
/// Empty NALs (length 0) are rejected — downstream (e.g. go2rtc RepairAVCC) assumes readable NAL headers.
static BOOL RigattaValidateAVCCLayout(const char *data, size_t totalLength) {
    if (!data || totalLength == 0) {
        return NO;
    }
    size_t offset = 0;
    static const int kAVCCLenSize = 4;
    while (offset < totalLength) {
        if (totalLength - offset < (size_t)kAVCCLenSize) {
            return NO;
        }
        uint32_t nalUnitLength = 0;
        memcpy(&nalUnitLength, data + offset, kAVCCLenSize);
        nalUnitLength = CFSwapInt32BigToHost(nalUnitLength);
        size_t payloadOffset = offset + kAVCCLenSize;
        if (nalUnitLength == 0 || nalUnitLength > totalLength - payloadOffset) {
            return NO;
        }
        offset = payloadOffset + nalUnitLength;
    }
    return offset == totalLength;
}

@implementation LFHardwareVideoEncoder

#pragma mark -- LifeCycle
- (instancetype)initWithVideoStreamConfiguration:(LFLiveVideoConfiguration *)configuration {
    if (self = [super init]) {
        NSLog(@"USE LFHardwareVideoEncoder");
        _configuration = configuration;
        [self resetCompressionSession];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(willEnterBackground:) name:UIApplicationWillResignActiveNotification object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(willEnterForeground:) name:UIApplicationDidBecomeActiveNotification object:nil];
#ifdef DEBUG
        enabledWriteVideoFile = NO;
        [self initForFilePath];
#endif
        
    }
    return self;
}

- (void)resetCompressionSession {
    if (compressionSession) {
        VTCompressionSessionCompleteFrames(compressionSession, kCMTimeInvalid);

        VTCompressionSessionInvalidate(compressionSession);
        CFRelease(compressionSession);
        compressionSession = NULL;
    }

    OSStatus status = VTCompressionSessionCreate(NULL, _configuration.videoSize.width, _configuration.videoSize.height, kCMVideoCodecType_H264, NULL, NULL, NULL, VideoCompressonOutputCallback, (__bridge void *)self, &compressionSession);
    if (status != noErr) {
        return;
    }

    frameCount = 0;

    _currentVideoBitRate = _configuration.videoBitRate;
    VTSessionSetProperty(compressionSession, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFTypeRef)@(_configuration.videoMaxKeyframeInterval));
    // Must use floating-point seconds — integer division (e.g. 15/30) becomes 0 and confuses VT GOP timing.
    {
        double fps = (double)MAX((NSUInteger)1, _configuration.videoFrameRate);
        double gopSeconds = (double)_configuration.videoMaxKeyframeInterval / fps;
        VTSessionSetProperty(compressionSession, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, (__bridge CFTypeRef)@(gopSeconds));
    }
    VTSessionSetProperty(compressionSession, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFTypeRef)@(_configuration.videoFrameRate));
    VTSessionSetProperty(compressionSession, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@(_configuration.videoBitRate));
    NSArray *limit = @[@(_configuration.videoBitRate * 1.5/8), @(1)];
    VTSessionSetProperty(compressionSession, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFArrayRef)limit);
    VTSessionSetProperty(compressionSession, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(compressionSession, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Baseline_AutoLevel);
    // Baseline: no B-frame reordering; avoids VT input queue stalling with no callbacks.
    VTSessionSetProperty(compressionSession, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    // Do not set H264EntropyMode to CABAC with Baseline — invalid and can stall VT.
    VTCompressionSessionPrepareToEncodeFrames(compressionSession);

}

- (void)setVideoBitRate:(NSInteger)videoBitRate {
    if(_isBackGround) return;
    VTSessionSetProperty(compressionSession, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@(videoBitRate));
    NSArray *limit = @[@(videoBitRate * 1.5/8), @(1)];
    VTSessionSetProperty(compressionSession, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFArrayRef)limit);
    _currentVideoBitRate = videoBitRate;
}

- (NSInteger)videoBitRate {
    return _currentVideoBitRate;
}

- (void)dealloc {
    if (compressionSession != NULL) {
        VTCompressionSessionCompleteFrames(compressionSession, kCMTimeInvalid);

        VTCompressionSessionInvalidate(compressionSession);
        CFRelease(compressionSession);
        compressionSession = NULL;
    }
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark -- LFVideoEncoder
- (void)encodeVideoData:(CVPixelBufferRef)pixelBuffer timeStamp:(uint64_t)timeStamp {
    if(_isBackGround) return;
    frameCount++;
    // VT must see the same capture timeline as RTMP (callback still stamps LFVideoFrame with timeStamp).
    // Synthetic CMTimeMake(frameCount, fps) can desync VT rate control from wall clock when encode lags.
    CMTime presentationTimeStamp = CMTimeMake((int64_t)timeStamp, 1000);
    VTEncodeInfoFlags flags;
    CMTime duration = CMTimeMake(1, (int32_t)_configuration.videoFrameRate);

    // Do not periodic ForceKeyFrame: VT already honors MaxKeyFrameInterval + MaxKeyFrameIntervalDuration.
    // Forcing every GOP *in addition* produced stacked IDRs (~100ms apart in logs) → bitrate spikes / viewer delay.
    NSDictionary *properties = nil;
    if (frameCount == 1) {
        properties = @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES};
    }
    NSNumber *timeNumber = @(timeStamp);

    OSStatus status = VTCompressionSessionEncodeFrame(compressionSession, pixelBuffer, presentationTimeStamp, duration, (__bridge CFDictionaryRef)properties, (__bridge_retained void *)timeNumber, &flags);
    if(status != noErr){
        [self resetCompressionSession];
    }
}

- (void)stopEncoder {
    VTCompressionSessionCompleteFrames(compressionSession, kCMTimeIndefinite);
}

- (void)setDelegate:(id<LFVideoEncodingDelegate>)delegate {
    _h264Delegate = delegate;
}

#pragma mark -- Notification
- (void)willEnterBackground:(NSNotification*)notification{
    _isBackGround = YES;
}

- (void)willEnterForeground:(NSNotification*)notification{
    [self resetCompressionSession];
    _isBackGround = NO;
}

#pragma mark -- VideoCallBack
static void VideoCompressonOutputCallback(void *VTref, void *VTFrameRef, OSStatus status, VTEncodeInfoFlags infoFlags, CMSampleBufferRef sampleBuffer){
    if (!sampleBuffer) return;
    CFArrayRef array = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, true);
    if (!array) return;
    CFDictionaryRef dic = (CFDictionaryRef)CFArrayGetValueAtIndex(array, 0);
    if (!dic) return;

    BOOL keyframe = !CFDictionaryContainsKey(dic, kCMSampleAttachmentKey_NotSync);
    uint64_t timeStamp = [((__bridge_transfer NSNumber *)VTFrameRef) longLongValue];

    LFHardwareVideoEncoder *videoEncoder = (__bridge LFHardwareVideoEncoder *)VTref;
    if (status != noErr) {
        return;
    }

    if (keyframe && !videoEncoder->sps) {
        CMFormatDescriptionRef format = CMSampleBufferGetFormatDescription(sampleBuffer);

        size_t sparameterSetSize, sparameterSetCount;
        const uint8_t *sparameterSet;
        OSStatus statusCode = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, 0, &sparameterSet, &sparameterSetSize, &sparameterSetCount, 0);
        if (statusCode == noErr) {
            size_t pparameterSetSize, pparameterSetCount;
            const uint8_t *pparameterSet;
            OSStatus statusCode = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, 1, &pparameterSet, &pparameterSetSize, &pparameterSetCount, 0);
            if (statusCode == noErr) {
                videoEncoder->sps = [NSData dataWithBytes:sparameterSet length:sparameterSetSize];
                videoEncoder->pps = [NSData dataWithBytes:pparameterSet length:pparameterSetSize];

                if (videoEncoder->enabledWriteVideoFile) {
                    NSMutableData *data = [[NSMutableData alloc] init];
                    uint8_t header[] = {0x00, 0x00, 0x00, 0x01};
                    [data appendBytes:header length:4];
                    [data appendData:videoEncoder->sps];
                    [data appendBytes:header length:4];
                    [data appendData:videoEncoder->pps];
                    fwrite(data.bytes, 1, data.length, videoEncoder->fp);
                }

            }
        }
    }


    CMBlockBufferRef dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer);
    size_t length, totalLength;
    char *dataPointer;
    OSStatus statusCodeRet = CMBlockBufferGetDataPointer(dataBuffer, 0, &length, &totalLength, &dataPointer);
    if (statusCodeRet != noErr || !dataPointer) {
        return;
    }

    // Reject the whole sample if AVCC layout is inconsistent — never emit partial NAL lists
    // (downstream RTMP / transmux can produce packets that trigger parser panics).
    if (!RigattaValidateAVCCLayout(dataPointer, totalLength)) {
        static NSUInteger rigattaAvccRejectCount;
        rigattaAvccRejectCount++;
        if (rigattaAvccRejectCount <= 3 || (rigattaAvccRejectCount % 120) == 0) {
            NSLog(@"[RIGATTA-AVCC] dropped sample: invalid AVCC layout (totalLength=%zu count=%lu)",
                  totalLength, (unsigned long)rigattaAvccRejectCount);
        }
        return;
    }

    size_t bufferOffset = 0;
    static const int AVCCHeaderLength = 4;
    while (bufferOffset < totalLength) {
        uint32_t NALUnitLength = 0;
        memcpy(&NALUnitLength, dataPointer + bufferOffset, AVCCHeaderLength);
        NALUnitLength = CFSwapInt32BigToHost(NALUnitLength);
        size_t payloadOffset = bufferOffset + AVCCHeaderLength;

        // VCL slices need a sensible minimum size for RTMP/H264 consumers.
        if (NALUnitLength < 5) {
            bufferOffset = payloadOffset + NALUnitLength;
            continue;
        }
        const uint8_t nalHeader = ((const uint8_t *)(dataPointer + payloadOffset))[0];
        if ((nalHeader & 0x80) != 0) {
            bufferOffset = payloadOffset + NALUnitLength;
            continue;
        }
        uint8_t naluType = nalHeader & 0x1F;
        if (!(naluType == 1 || naluType == 5)) {
            bufferOffset = payloadOffset + NALUnitLength;
            continue;
        }

        LFVideoFrame *videoFrame = [LFVideoFrame new];
        videoFrame.timestamp = timeStamp;
        videoFrame.data = [[NSData alloc] initWithBytes:(dataPointer + payloadOffset) length:NALUnitLength];
        videoFrame.isKeyFrame = keyframe;
        videoFrame.sps = videoEncoder->sps;
        videoFrame.pps = videoEncoder->pps;

        if (videoEncoder.h264Delegate && [videoEncoder.h264Delegate respondsToSelector:@selector(videoEncoder:videoFrame:)]) {
            [videoEncoder.h264Delegate videoEncoder:videoEncoder videoFrame:videoFrame];
        }

        if (videoEncoder->enabledWriteVideoFile) {
            NSMutableData *data = [[NSMutableData alloc] init];
            if (keyframe) {
                uint8_t header[] = {0x00, 0x00, 0x00, 0x01};
                [data appendBytes:header length:4];
            } else {
                uint8_t header[] = {0x00, 0x00, 0x01};
                [data appendBytes:header length:3];
            }
            [data appendData:videoFrame.data];
            fwrite(data.bytes, 1, data.length, videoEncoder->fp);
        }

        bufferOffset = payloadOffset + NALUnitLength;
    }
}

- (void)initForFilePath {
    NSString *path = [self GetFilePathByfileName:@"IOSCamDemo.h264"];
    NSLog(@"%@", path);
    self->fp = fopen([path cStringUsingEncoding:NSUTF8StringEncoding], "wb");
}

- (NSString *)GetFilePathByfileName:(NSString*)filename {
    NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *documentsDirectory = [paths objectAtIndex:0];
    NSString *writablePath = [documentsDirectory stringByAppendingPathComponent:filename];
    return writablePath;
}

@end
