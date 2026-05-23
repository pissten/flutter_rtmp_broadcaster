import Flutter
import Foundation
import AVFoundation
import CoreMedia
import QuartzCore
import LFLiveKit

@objc
public class FlutterRTMPStreaming: NSObject, LFLiveSessionDelegate {
    private let eventSink: FlutterEventSink
    private var liveSession: LFLiveSession?
    private var isPublishing = false
    private var isPaused = false
    private var latestDebugInfo: LFLiveDebug?
    private var latestState: LFLiveState = .ready
    private var activePublishUrl: String = ""
    /// One timeline for A+V from AVCapture (LFLive demo uses the same clock for both tracks).
    private var ptsOriginMs: UInt64?
    private var lastStreamPtsMs: UInt64 = 0
    private var avSkewLogCounter: Int = 0

    @objc
    public init(sink: @escaping FlutterEventSink) {
        self.eventSink = sink
        super.init()
    }

    @objc
    public func open(url: String, width: Int, height: Int, bitrate: Int) {
        closeInternal(emitStoppedEvent: false)

        let normalizedUrl = normalizeUrlForLFLive(url)
        activePublishUrl = normalizedUrl

        let effectiveWidth = width > 0 ? width : 480
        let effectiveHeight = height > 0 ? height : 720
        let requestedCeiling = bitrate > 0 ? bitrate : 1_000_000
        let ceilingBps = UInt(min(requestedCeiling, 1_200_000))
        let startBps = UInt(
            max(
                200_000,
                min(Int(Double(ceilingBps) * 0.35), Int(ceilingBps))
            )
        )
        let minBps = UInt(
            max(
                120_000,
                min(Int(Double(ceilingBps) * 0.22), Int(startBps) - 20_000)
            )
        )
        let videoFps: UInt = 30
        let gopFrames: UInt = 30
        NSLog(
            "[RIGATTA-LF] open size=\(effectiveWidth)x\(effectiveHeight) start=\(startBps) max=\(ceilingBps) min=\(minBps) adaptive=OFF fps=\(videoFps) gop=\(gopFrames) pts=capture"
        )

        let audioConfig = LFLiveAudioConfiguration.defaultConfiguration(for: LFLiveAudioQuality.high)
        let videoConfig = LFLiveVideoConfiguration()
        videoConfig.videoSize = CGSize(width: effectiveWidth, height: effectiveHeight)
        videoConfig.videoBitRate = startBps
        videoConfig.videoMaxBitRate = ceilingBps
        let adaptiveFloor = UInt(max(120_000, min(Int(minBps), Int(startBps) - 50_000)))
        videoConfig.videoMinBitRate = adaptiveFloor
        videoConfig.videoFrameRate = videoFps
        videoConfig.videoMaxKeyframeInterval = gopFrames

        let captureType = LFLiveCaptureTypeMask(rawValue: 12)!
        let session = LFLiveSession(
            audioConfiguration: audioConfig,
            videoConfiguration: videoConfig,
            captureType: captureType
        )
        session?.delegate = self
        session?.showDebugInfo = true
        session?.adaptiveBitrate = false
        session?.reconnectCount = 0
        session?.reconnectInterval = 1
        liveSession = session
        resetStreamPts()

        emit([
            "event": "rtmp_debug_split",
            "connectUrl": normalizedUrl,
            "publishName": "",
            "errorDescription": ""
        ])

        let stream = LFLiveStreamInfo()
        stream.url = normalizedUrl
        liveSession?.startLive(stream)

        isPublishing = true
        isPaused = false
        emit([
            "event": "rtmp_status",
            "code": "NetConnection.Connect.Pending",
            "level": "status",
            "errorDescription": ""
        ])
    }

    @objc
    public var unsentFrameCount: Int {
        latestDebugInfo?.unSendCount ?? 0
    }

    /// Synchronous push on AVCapture callback thread — same pattern as LFLive internal capture.
    @objc
    public func addVideoData(buffer: CMSampleBuffer) {
        guard isPublishing, !isPaused else { return }
        guard let imageBuffer = CMSampleBufferGetImageBuffer(buffer) else { return }
        let tsMs = nextStreamPtsMs(from: buffer, track: "V")
        RigattaWatchdogTickPushVideoEnter()
        liveSession?.pushVideo(imageBuffer, timeStampMs: tsMs)
        RigattaWatchdogTickPushVideoExit()
    }

    @objc
    public func addAudioData(buffer: CMSampleBuffer) {
        guard isPublishing, !isPaused else { return }
        guard let pcmData = pcmDataFromSampleBuffer(buffer) else { return }
        let tsMs = nextStreamPtsMs(from: buffer, track: "A")
        RigattaWatchdogTickPushAudioEnter()
        liveSession?.pushAudio(pcmData, timeStampMs: tsMs)
        RigattaWatchdogTickPushAudioExit()
    }

    private func resetStreamPts() {
        ptsOriginMs = nil
        lastStreamPtsMs = 0
        avSkewLogCounter = 0
    }

    private static func millisFromSampleBufferPts(_ sampleBuffer: CMSampleBuffer) -> UInt64 {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if !CMTIME_IS_VALID(pts) || CMTIME_IS_INDEFINITE(pts) {
            return UInt64(CACurrentMediaTime() * 1000.0)
        }
        let msTime = CMTimeConvertScale(pts, timescale: 1000, method: .default)
        if !CMTIME_IS_VALID(msTime) || msTime.value < 0 {
            return UInt64(CACurrentMediaTime() * 1000.0)
        }
        return UInt64(msTime.value)
    }

    /// Shared monotonic timeline for audio + video from CMSampleBuffer PTS (never drop one track only).
    private func nextStreamPtsMs(from sampleBuffer: CMSampleBuffer, track: String) -> UInt64 {
        let raw = Self.millisFromSampleBufferPts(sampleBuffer)
        if ptsOriginMs == nil {
            ptsOriginMs = raw
        }
        var rel = raw - ptsOriginMs!
        if rel <= lastStreamPtsMs {
            rel = lastStreamPtsMs + 1
        }
        lastStreamPtsMs = rel
        avSkewLogCounter += 1
        if avSkewLogCounter % 300 == 0 {
            NSLog("[RIGATTA-LF] pts \(track) rel=\(rel) raw=\(raw) unsent=\(unsentFrameCount)")
        }
        return rel
    }

    private func pcmDataFromSampleBuffer(_ sampleBuffer: CMSampleBuffer) -> Data? {
        guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return nil
        }
        var length: Int = 0
        var totalLength: Int = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &length,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == noErr, let pointer = dataPointer, totalLength > 0 else {
            return nil
        }
        return Data(bytes: pointer, count: totalLength)
    }

    @objc
    public func pauseVideoStreaming() {
        isPaused = true
    }

    @objc
    public func resumeVideoStreaming() {
        isPaused = false
    }

    @objc
    public func getStreamStatistics() -> NSDictionary {
        let debug = latestDebugInfo
        return [
            "state": Int(latestState.rawValue),
            "isPublishing": isPublishing,
            "isPaused": isPaused,
            "currentBandwidth": debug?.currentBandwidth ?? 0,
            "bandwidth": debug?.bandwidth ?? 0,
            "dropFrame": debug?.dropFrame ?? 0,
            "totalFrame": debug?.totalFrame ?? 0,
            "capturedAudioCount": debug?.capturedAudioCount ?? 0,
            "capturedVideoCount": debug?.capturedVideoCount ?? 0,
            "unSendCount": debug?.unSendCount ?? 0
        ]
    }

    @objc
    public func close() {
        closeInternal(emitStoppedEvent: true)
    }

    public func liveSession(_ session: LFLiveSession?, liveStateDidChange state: LFLiveState) {
        latestState = state
        NSLog("[RIGATTA-LF] liveStateDidChange: \(state.rawValue) url=\(activePublishUrl)")
        switch state {
        case .ready:
            emitStatus(code: "NetConnection.Connect.Ready", level: "status", description: "")
        case .pending:
            emitStatus(code: "NetConnection.Connect.Pending", level: "status", description: "")
        case .start:
            emitStatus(code: "NetStream.Publish.Start", level: "status", description: "")
            emit(["event": "rtmp_connected", "errorDescription": ""])
        case .stop:
            isPublishing = false
            emit(["event": "rtmp_stopped", "errorDescription": "rtmp stopped"])
        case .error:
            isPublishing = false
            emitStatus(code: "NetConnection.Connect.Failed", level: "error", description: "LFLive state error")
            emit(["event": "rtmp_stream_error", "errorDescription": "LFLive state error"])
        default:
            emitStatus(code: "LFLiveState.\(state.rawValue)", level: "status", description: "")
        }
    }

    public func liveSession(_ session: LFLiveSession?, errorCode: LFLiveSocketErrorCode) {
        let message = "LFLive socket error \(errorCode.rawValue)"
        NSLog("[RIGATTA-LF] socket error: \(message) url=\(activePublishUrl)")
        emitStatus(code: "NetConnection.Connect.Failed", level: "error", description: message)
        emit(["event": "rtmp_stream_error", "errorDescription": message])
    }

    public func liveSession(_ session: LFLiveSession?, debugInfo: LFLiveDebug?) {
        latestDebugInfo = debugInfo
        if let debugInfo {
            NSLog("[RIGATTA-LF] debug bandwidth=\(debugInfo.currentBandwidth) drop=\(debugInfo.dropFrame) unsent=\(debugInfo.unSendCount)")
        }
        emit([
            "event": "rtmp_probe",
            "bytesOut": Int(debugInfo?.dataFlow ?? 0),
            "bytesIn": 0,
            "currentBandwidth": Int(debugInfo?.currentBandwidth ?? 0),
            "bandwidth": Int(debugInfo?.bandwidth ?? 0),
            "dropFrame": debugInfo?.dropFrame ?? 0,
            "totalFrame": debugInfo?.totalFrame ?? 0,
            "unSendCount": debugInfo?.unSendCount ?? 0,
            "capturedVideoCount": debugInfo?.capturedVideoCount ?? 0,
            "capturedAudioCount": debugInfo?.capturedAudioCount ?? 0,
            "errorDescription": ""
        ])
    }

    private func closeInternal(emitStoppedEvent: Bool) {
        if let session = liveSession {
            session.stopLive()
            session.running = false
            session.delegate = nil
        }
        liveSession = nil
        isPublishing = false
        isPaused = false
        resetStreamPts()
        latestDebugInfo = nil
        latestState = .ready
        activePublishUrl = ""

        if emitStoppedEvent {
            emit(["event": "rtmp_stopped", "errorDescription": "rtmp disconnected"])
        }
    }

    private func emitStatus(code: String, level: String, description: String) {
        emit([
            "event": "rtmp_status",
            "code": code,
            "level": level,
            "errorDescription": description
        ])
    }

    private func emit(_ payload: [String: Any]) {
        DispatchQueue.main.async {
            self.eventSink(payload)
        }
    }

    private func normalizeUrlForLFLive(_ url: String) -> String {
        guard var components = URLComponents(string: url),
              components.scheme?.lowercased() == "rtmp" else {
            return url
        }
        if components.port == 1935 {
            components.port = nil
            return components.string ?? url
        }
        return url
    }
}
