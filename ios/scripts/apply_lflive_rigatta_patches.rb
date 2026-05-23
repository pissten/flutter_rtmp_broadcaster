#!/usr/bin/env ruby
# Applies Rigatta RTMP/LFLive patches to a LFLiveKit source tree (vendor or Pods).
# Usage: ruby apply_lflive_rigatta_patches.rb /path/to/LFLiveKit/LFLiveKit
require 'fileutils'

root = ARGV[0]
abort "Usage: #{$PROGRAM_NAME} <LFLiveKit/LFLiveKit source dir>" if root.nil? || root.empty?
abort "Missing dir: #{root}" unless File.directory?(root)

script_dir = File.dirname(__FILE__)
vendor_enc = File.join(script_dir, '..', 'Vendor', 'LFLiveKit', 'LFLiveKit', 'coder', 'LFHardwareVideoEncoder.m')
rigatta_enc = File.join(script_dir, '..', '..', '..', '..', 'ios', 'lflive_patches', 'LFHardwareVideoEncoder.m')
rigatta_audio = File.join(script_dir, '..', '..', '..', '..', 'ios', 'lflive_patches', 'LFHardwareAudioEncoder.m')

def write_file(path, content)
  File.chmod(0o644, path) rescue nil
  File.write(path, content)
end

# Encoder overlays (prefer ios/lflive_patches, fallback vendor copies)
enc_src = File.exist?(rigatta_enc) ? rigatta_enc : vendor_enc
audio_src = File.exist?(rigatta_audio) ? rigatta_audio : File.join(File.dirname(vendor_enc), 'LFHardwareAudioEncoder.m')

[[enc_src, 'coder/LFHardwareVideoEncoder.m'],
 [audio_src, 'coder/LFHardwareAudioEncoder.m']].each do |src, rel|
  next unless File.exist?(src)
  dest = File.join(root, rel)
  FileUtils.cp(src, dest)
  puts "Rigatta LFLive: copied #{rel}"
end

lflive_rtmp_file = File.join(root, 'publish', 'LFStreamRtmpSocket.m')
if File.exist?(lflive_rtmp_file)
  content = File.read(lflive_rtmp_file)
  changed = false

  unless content.include?('RIGATTA_RTMP_SEND_MINIMAL')
    old_send = <<'OBJC'.strip
- (void)sendVideo:(LFVideoFrame *)frame {

    // Guard malformed/short NAL payloads. go2rtc AVCC repair may panic on
    // tiny payloads that don't contain a valid NAL header.
    if (!frame || frame.data.length < 5) {
        self.rigattaVideoDroppedCount++;
        if (self.rigattaVideoDroppedCount <= 5 || self.rigattaVideoDroppedCount % 30 == 0) {
            NSLog(@"[RIGATTA-RTMP] drop short video len=%lu dropped=%lu",
                  (unsigned long)frame.data.length,
                  (unsigned long)self.rigattaVideoDroppedCount);
        }
        return;
    }
    // H264 NAL unit type must be 1...23 for single NALU payload.
    // Drop unknown/empty types that can break downstream AVCC repair.
    uint8_t naluType = ((const uint8_t *)frame.data.bytes)[0] & 0x1F;
    if (!(naluType == 1 || naluType == 5)) {
        self.rigattaVideoDroppedCount++;
        if (self.rigattaVideoDroppedCount <= 5 || self.rigattaVideoDroppedCount % 30 == 0) {
            NSLog(@"[RIGATTA-RTMP] drop invalid naluType=%u len=%lu dropped=%lu",
                  naluType,
                  (unsigned long)frame.data.length,
                  (unsigned long)self.rigattaVideoDroppedCount);
        }
        return;
    }
OBJC
    new_send = <<'OBJC'.strip
- (void)sendVideo:(LFVideoFrame *)frame {

    // RIGATTA_RTMP_SEND_MINIMAL: only nil/empty skip; no NAL-type filtering on wire.
    if (!frame || frame.data.length < 2) {
        return;
    }
    uint8_t naluType = ((const uint8_t *)frame.data.bytes)[0] & 0x1F;
OBJC
    if content.include?(old_send)
      content = content.sub(old_send, new_send)
      changed = true
    else
      stock_needle = "- (void)sendVideo:(LFVideoFrame *)frame {\n\n    NSInteger i = 0;\n    NSInteger rtmpLength = frame.data.length + 9;"
      stock_repl = <<~OBJC.chomp
- (void)sendVideo:(LFVideoFrame *)frame {

    // RIGATTA_RTMP_SEND_MINIMAL
    if (!frame || frame.data.length < 2) {
        return;
    }

    NSInteger i = 0;
    NSInteger rtmpLength = frame.data.length + 9;
OBJC
      if content.include?(stock_needle)
        content = content.sub(stock_needle, stock_repl)
        changed = true
      end
    end
  end

  sendframe_strict = <<'OBJC'.strip
                    LFVideoFrame *v = (LFVideoFrame *)frame;
                    uint8_t spsType = v.sps.length > 0 ? (((const uint8_t *)v.sps.bytes)[0] & 0x1F) : 0;
                    uint8_t ppsType = v.pps.length > 0 ? (((const uint8_t *)v.pps.bytes)[0] & 0x1F) : 0;
                    if(!v.sps || !v.pps || v.sps.length < 4 || v.pps.length < 1 || spsType != 7 || ppsType != 8){
OBJC
  sendframe_relaxed = <<'OBJC'.strip
                    LFVideoFrame *v = (LFVideoFrame *)frame;
                    if(!v.sps || !v.pps || v.sps.length < 4 || v.pps.length < 1){
OBJC
  if content.include?(sendframe_strict)
    content = content.sub(sendframe_strict, sendframe_relaxed)
    changed = true
  end

  header_strict = <<'OBJC'.strip
    uint8_t spsType = sps_len > 0 ? (((const uint8_t *)sps)[0] & 0x1F) : 0;
    uint8_t ppsType = pps_len > 0 ? (((const uint8_t *)pps)[0] & 0x1F) : 0;
    if (!sps || !pps || sps_len < 4 || pps_len < 1 || spsType != 7 || ppsType != 8) {
        return;
    }
OBJC
  header_relaxed = <<'OBJC'.strip
    if (!sps || !pps || sps_len < 4 || pps_len < 1) {
        return;
    }
OBJC
  if content.include?(header_strict)
    content = content.sub(header_strict, header_relaxed)
    changed = true
  end

  if content.include?('((LFVideoFrame*)frame).sps')
    content = content.sub(
      "if(!((LFVideoFrame*)frame).sps || !((LFVideoFrame*)frame).pps){",
      "LFVideoFrame *v = (LFVideoFrame *)frame;\n                    if(!v.sps || !v.pps || v.sps.length < 4 || v.pps.length < 1){"
    )
    changed = true
  end

  if changed
    write_file(lflive_rtmp_file, content)
    puts 'Rigatta LFLive: LFStreamRtmpSocket RIGATTA_RTMP_SEND_MINIMAL'
  end

  sock = File.read(lflive_rtmp_file)
  unless sock.include?('RIGATTA-IDRT-LOG')
    needle_log = <<-'OBJC'.strip
    self.rigattaVideoSentCount++;
    if (self.rigattaVideoSentCount <= 5 || self.rigattaVideoSentCount % 60 == 0) {
        NSLog(@"[RIGATTA-RTMP] send naluType=%u len=%lu sent=%lu ts=%llu",
              naluType,
              (unsigned long)frame.data.length,
              (unsigned long)self.rigattaVideoSentCount,
              frame.timestamp);
    }
OBJC
    repl_log = <<-'OBJC'.strip
    self.rigattaVideoSentCount++;
    // RIGATTA-IDRT-LOG: always log IDR (type 5); throttle P-slices.
    BOOL rigattaLogIdr = (naluType == 5);
    BOOL rigattaLogThrottle = (self.rigattaVideoSentCount <= 8) || (self.rigattaVideoSentCount % 200 == 0);
    if (rigattaLogIdr || rigattaLogThrottle) {
        NSLog(@"[RIGATTA-RTMP] send naluType=%u len=%lu sent=%lu ts=%llu key=%d idr=%s",
              naluType,
              (unsigned long)frame.data.length,
              (unsigned long)self.rigattaVideoSentCount,
              frame.timestamp,
              frame.isKeyFrame,
              rigattaLogIdr ? "yes" : "no");
    }
OBJC
    if sock.include?(needle_log)
      sock = sock.sub(needle_log, repl_log)
      write_file(lflive_rtmp_file, sock)
      puts 'Rigatta LFLive: LFStreamRtmpSocket RIGATTA-IDRT-LOG'
    end
  end
end

lflive_session_h = File.join(root, 'LFLiveSession.h')
if File.exist?(lflive_session_h)
  h = File.read(lflive_session_h)
  unless h.include?('RIGATTA_PUSH_TS')
    needle_h = <<-'HDR'.strip
/** support outer input pcm audio(set LFLiveCaptureTypeMask) .*/
- (void)pushAudio:(nullable NSData*)audioData;

@end
HDR
    repl_h = <<-'HDR'.strip
/** support outer input pcm audio(set LFLiveCaptureTypeMask) .*/
- (void)pushAudio:(nullable NSData*)audioData;

/** Rigatta: capture presentation time (ms) for RTMP; same clock for audio+video from AVCapture. */
- (void)pushVideo:(nullable CVPixelBufferRef)pixelBuffer timeStampMs:(uint64_t)captureMs;
- (void)pushAudio:(nullable NSData*)audioData timeStampMs:(uint64_t)captureMs;
/** RIGATTA_PUSH_TS */

@end
HDR
    if h.include?(needle_h)
      h = h.sub(needle_h, repl_h)
      write_file(lflive_session_h, h)
      puts 'Rigatta LFLive: LFLiveSession.h RIGATTA_PUSH_TS'
    end
  end
end

lflive_session_m = File.join(root, 'LFLiveSession.m')
if File.exist?(lflive_session_m)
  m = File.read(lflive_session_m)
  unless m.include?('RIGATTA_PUSH_TS')
    needle_m = <<-'OBJC'.strip
- (void)pushVideo:(nullable CVPixelBufferRef)pixelBuffer{
    if(self.captureType & LFLiveInputMaskVideo){
        if (self.uploading) [self.videoEncoder encodeVideoData:pixelBuffer timeStamp:NOW];
    }
}

- (void)pushAudio:(nullable NSData*)audioData{
    if(self.captureType & LFLiveInputMaskAudio){
        if (self.uploading) [self.audioEncoder encodeAudioData:audioData timeStamp:NOW];
    }
}
OBJC
    repl_m = <<-'OBJC'.strip
// RIGATTA_PUSH_TS: overloads use capture-clock ms from Flutter path; stock push* keeps NOW.
- (void)pushVideo:(nullable CVPixelBufferRef)pixelBuffer{
    [self pushVideo:pixelBuffer timeStampMs:(uint64_t)(CACurrentMediaTime()*1000)];
}

- (void)pushVideo:(nullable CVPixelBufferRef)pixelBuffer timeStampMs:(uint64_t)captureMs{
    if(self.captureType & LFLiveInputMaskVideo){
        if (self.uploading) [self.videoEncoder encodeVideoData:pixelBuffer timeStamp:captureMs];
    }
}

- (void)pushAudio:(nullable NSData*)audioData{
    [self pushAudio:audioData timeStampMs:(uint64_t)(CACurrentMediaTime()*1000)];
}

- (void)pushAudio:(nullable NSData*)audioData timeStampMs:(uint64_t)captureMs{
    if(self.captureType & LFLiveInputMaskAudio){
        if (self.uploading) [self.audioEncoder encodeAudioData:audioData timeStamp:captureMs];
    }
}
OBJC
    if m.include?(needle_m)
      m = m.sub(needle_m, repl_m)
      write_file(lflive_session_m, m)
      puts 'Rigatta LFLive: LFLiveSession.m RIGATTA_PUSH_TS'
    end
  end

  unless m.include?('RIGATTA_ADAPTIVE_THROTTLE')
    ma = File.read(lflive_session_m)
    if ma.include?('@property (nonatomic, assign) BOOL hasKeyFrameVideo;') && !ma.include?('rigattaLastAdaptiveBitrateAt')
      ma = ma.sub(
        '@property (nonatomic, assign) BOOL hasKeyFrameVideo;',
        <<~'OBJC'.strip
@property (nonatomic, assign) BOOL hasKeyFrameVideo;
/// RIGATTA_ADAPTIVE_THROTTLE — min interval between setVideoBitRate calls
@property (nonatomic, assign) CFTimeInterval rigattaLastAdaptiveBitrateAt;
OBJC
      )
    end
    old_sb = <<'OBJC'.strip
- (void)socketBufferStatus:(nullable id<LFStreamSocket>)socket status:(LFLiveBuffferState)status {
    if((self.captureType & LFLiveCaptureMaskVideo || self.captureType & LFLiveInputMaskVideo) && self.adaptiveBitrate){
        NSUInteger videoBitRate = [self.videoEncoder videoBitRate];
        if (status == LFLiveBuffferDecline) {
            if (videoBitRate < _videoConfiguration.videoMaxBitRate) {
                videoBitRate = videoBitRate + 50 * 1000;
                [self.videoEncoder setVideoBitRate:videoBitRate];
                NSLog(@"Increase bitrate %@", @(videoBitRate));
            }
        } else {
            if (videoBitRate > self.videoConfiguration.videoMinBitRate) {
                videoBitRate = videoBitRate - 100 * 1000;
                [self.videoEncoder setVideoBitRate:videoBitRate];
                NSLog(@"Decline bitrate %@", @(videoBitRate));
            }
        }
    }
}
OBJC
    new_sb = <<'OBJC'.strip
- (void)socketBufferStatus:(nullable id<LFStreamSocket>)socket status:(LFLiveBuffferState)status {
    if((self.captureType & LFLiveCaptureMaskVideo || self.captureType & LFLiveInputMaskVideo) && self.adaptiveBitrate){
        CFTimeInterval now = CACurrentMediaTime();
        // RIGATTA_ADAPTIVE_THROTTLE
        if (self.rigattaLastAdaptiveBitrateAt > 0 && (now - self.rigattaLastAdaptiveBitrateAt) < 2.8) {
            return;
        }
        NSUInteger videoBitRate = [self.videoEncoder videoBitRate];
        if (status == LFLiveBuffferDecline) {
            if (videoBitRate < _videoConfiguration.videoMaxBitRate) {
                videoBitRate = videoBitRate + 50 * 1000;
                [self.videoEncoder setVideoBitRate:videoBitRate];
                self.rigattaLastAdaptiveBitrateAt = now;
                NSLog(@"Increase bitrate %@", @(videoBitRate));
            }
        } else {
            if (videoBitRate > self.videoConfiguration.videoMinBitRate) {
                videoBitRate = videoBitRate - 100 * 1000;
                [self.videoEncoder setVideoBitRate:videoBitRate];
                self.rigattaLastAdaptiveBitrateAt = now;
                NSLog(@"Decline bitrate %@", @(videoBitRate));
            }
        }
    }
}
OBJC
    if ma.include?(old_sb)
      ma = ma.sub(old_sb, new_sb)
      ma = ma.sub(
        'self.relativeTimestamps = 0;\n            self.uploading = YES;',
        "self.relativeTimestamps = 0;\n            self.rigattaLastAdaptiveBitrateAt = 0;\n            self.uploading = YES;"
      ) unless ma.include?('self.rigattaLastAdaptiveBitrateAt = 0')
      ma = ma.sub(
        '} else if(status == LFLiveStop || status == LFLiveError){\n        self.uploading = NO;',
        "} else if(status == LFLiveStop || status == LFLiveError){\n        self.uploading = NO;\n        self.rigattaLastAdaptiveBitrateAt = 0;"
      )
      write_file(lflive_session_m, ma)
      puts 'Rigatta LFLive: LFLiveSession.m RIGATTA_ADAPTIVE_THROTTLE'
    end
  end
end

lflive_stream_buf = File.join(root, 'publish', 'LFStreamingBuffer.m')
if File.exist?(lflive_stream_buf)
  buf = File.read(lflive_stream_buf)
  changed = false
  unless buf.include?('RIGATTA_BUF')
    if buf.include?('defaultSendBufferMaxCount = 600')
      buf = buf.sub(
        'static const NSUInteger defaultSendBufferMaxCount = 600;///< 最大缓冲区为600',
        'static const NSUInteger defaultSendBufferMaxCount = 60;///< RIGATTA_BUF ~2s @30fps (was 600)'
      )
      changed = true
      puts 'Rigatta LFLive: LFStreamingBuffer RIGATTA_BUF'
    end
  end
  if buf.include?('defaultCallBackInterval = 10;// RIGATTA_CB')
    buf = buf.sub(
      'static const NSUInteger defaultCallBackInterval = 10;// RIGATTA_CB (was 5)',
      'static const NSUInteger defaultCallBackInterval = 5;// RIGATTA_CB'
    )
    changed = true
    puts 'Rigatta LFLive: LFStreamingBuffer RIGATTA_CB restore 5'
  elsif !buf.include?('RIGATTA_CB') && buf.include?('static const NSUInteger defaultCallBackInterval = 5;///< 5s计时一次')
    buf = buf.sub(
      'static const NSUInteger defaultCallBackInterval = 5;///< 5s计时一次',
      'static const NSUInteger defaultCallBackInterval = 5;// RIGATTA_CB'
    )
    changed = true
    puts 'Rigatta LFLive: LFStreamingBuffer RIGATTA_CB'
  end
  unless buf.include?('RIGATTA_BUF_TRIM')
    needle_trim = "if (firstFrame) [self.list addObject:firstFrame];\n    }\n    dispatch_semaphore_signal(_lock);"
    repl_trim = "if (firstFrame) [self.list addObject:firstFrame];\n    }\n    if (self.list.count >= self.maxCount) {\n        [self removeExpireFrame];\n    }// RIGATTA_BUF_TRIM\n    dispatch_semaphore_signal(_lock);"
    if buf.include?(needle_trim)
      buf = buf.sub(needle_trim, repl_trim)
      changed = true
      puts 'Rigatta LFLive: LFStreamingBuffer RIGATTA_BUF_TRIM'
    end
  end
  write_file(lflive_stream_buf, buf) if changed
end

puts 'Rigatta LFLive: patch pass complete'
