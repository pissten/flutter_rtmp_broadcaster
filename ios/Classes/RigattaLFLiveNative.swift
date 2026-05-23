import AVFoundation
import Flutter
import Foundation
import LFLiveKit
import UIKit

// MARK: - Platform view (LFLive GPUImage preview inside Flutter)

final class RigattaLFLivePreviewView: UIView {
    override func layoutSubviews() {
        super.layoutSubviews()
        RigattaLFLiveNative.shared.attachPreviewContainer(self)
        RigattaLFLiveNative.shared.refreshPreviewLayout()
    }
}

final class RigattaLFLivePreviewPlatformView: NSObject, FlutterPlatformView {
    private let container = RigattaLFLivePreviewView()

    init(frame: CGRect) {
        super.init()
        container.frame = frame
        container.backgroundColor = .black
        container.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }

    func view() -> UIView {
        container
    }
}

@objc(RigattaLFLivePreviewFactory)
public class RigattaLFLivePreviewFactory: NSObject, FlutterPlatformViewFactory {
    public func create(
        withFrame frame: CGRect,
        viewIdentifier viewId: Int64,
        arguments args: Any?
    ) -> FlutterPlatformView {
        let platformView = RigattaLFLivePreviewPlatformView(frame: frame)
        platformView.view().frame = frame
        return platformView
    }

    public func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
        FlutterStandardMessageCodec.sharedInstance()
    }
}

// MARK: - Native LFLive session (internal capture + RTMP — same as LFLiveKit demo)

@objcMembers
@objc(RigattaLFLiveNative)
public final class RigattaLFLiveNative: NSObject, LFLiveSessionDelegate, FlutterStreamHandler {
    @objc public static let shared = RigattaLFLiveNative()

    private var session: LFLiveSession?
    private var videoConfiguration: LFLiveVideoConfiguration?
    private weak var previewContainer: UIView?
    private var eventSink: FlutterEventSink?
    private var isStreaming = false

    private override init() {
        super.init()
    }

    // MARK: FlutterStreamHandler

    public func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
        eventSink = events
        return nil
    }

    public func onCancel(withArguments arguments: Any?) -> FlutterError? {
        eventSink = nil
        return nil
    }

    // MARK: Preview

    public func attachPreviewContainer(_ view: UIView) {
        previewContainer = view
        if let session {
            session.preView = view
            NSLog("[RIGATTA-LF-NATIVE] preView attached %.0fx%.0f", view.bounds.width, view.bounds.height)
        }
    }

    /// Re-apply preview size after Flutter layout (avoids tiny 0×0 GPUImage preview).
    public func refreshPreviewLayout() {
        guard let session, let previewContainer, previewContainer.bounds.width > 1,
              previewContainer.bounds.height > 1
        else { return }
        session.preView = previewContainer
    }

    // MARK: Lifecycle

    @objc(initializeWithEnableAudio:useBackCamera:)
    public func initialize(enableAudio: Bool, useBackCamera: Bool) {
        dispose()

        guard let audioConfig = LFLiveAudioConfiguration.defaultConfiguration(for: .high) else {
            NSLog("[RIGATTA-LF-NATIVE] audio configuration failed")
            return
        }
        guard let videoConfig = LFLiveVideoConfiguration.defaultConfiguration(
            for: .high3,
            outputImageOrientation: .portrait
        ) else {
            NSLog("[RIGATTA-LF-NATIVE] video configuration failed")
            return
        }
        videoConfig.videoFrameRate = 30
        videoConfig.videoMaxKeyframeInterval = 30
        videoConfig.videoBitRate = 1_500_000
        videoConfig.videoMaxBitRate = 2_000_000
        videoConfig.videoMinBitRate = 800_000

        // Two-arg init = LFLiveCaptureDefaultMask (internal camera + mic), same as demo app.
        guard let liveSession = LFLiveSession(
            audioConfiguration: audioConfig,
            videoConfiguration: videoConfig
        ) else {
            NSLog("[RIGATTA-LF-NATIVE] LFLiveSession init failed")
            return
        }

        liveSession.delegate = self
        liveSession.adaptiveBitrate = false
        liveSession.reconnectCount = 0
        liveSession.reconnectInterval = 1
        liveSession.captureDevicePosition = useBackCamera ? .back : .front
        liveSession.muted = !enableAudio
        liveSession.beautyFace = false

        videoConfiguration = videoConfig
        session = liveSession
        if let previewContainer {
            liveSession.preView = previewContainer
        }

        liveSession.running = true
        NSLog(
            "[RIGATTA-LF-NATIVE] initialize capture=internal quality=high3 size=%.0fx%.0f preset=%@ beauty=off audio=\(enableAudio) camera=\(useBackCamera ? "back" : "front")",
            videoConfig.videoSize.width,
            videoConfig.videoSize.height,
            videoConfig.avSessionPreset ?? "?"
        )
    }

    public func dispose() {
        stopStreaming()
        session?.running = false
        session?.delegate = nil
        session?.preView = nil
        session = nil
        videoConfiguration = nil
        isStreaming = false
        NSLog("[RIGATTA-LF-NATIVE] dispose")
    }

    // MARK: Streaming

    @objc(startStreamingWithUrl:bitrate:)
    public func startStreaming(url: String, bitrate: Int) {
        guard let session else {
            NSLog("[RIGATTA-LF-NATIVE] startStreaming without session")
            return
        }
        if isStreaming {
            stopStreaming()
        }

        let requestedCeiling = bitrate > 0 ? bitrate : 1_500_000
        let ceilingBps = UInt(min(requestedCeiling, 2_000_000))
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

        if let videoConfig = videoConfiguration {
            videoConfig.videoBitRate = startBps
            videoConfig.videoMaxBitRate = ceilingBps
            videoConfig.videoMinBitRate = UInt(max(120_000, min(Int(minBps), Int(startBps) - 50_000)))
        }

        let stream = LFLiveStreamInfo()
        stream.url = normalizeUrlForLFLive(url)
        session.startLive(stream)
        isStreaming = true

        NSLog(
            "[RIGATTA-LF-NATIVE] startStreaming url=\(stream.url ?? "") start=\(startBps) max=\(ceilingBps)"
        )
        emit([
            "event": "rtmp_status",
            "code": "NetConnection.Connect.Pending",
            "level": "status",
            "errorDescription": ""
        ])
    }

    public func stopStreaming() {
        guard isStreaming, let session else { return }
        session.stopLive()
        session.running = true
        isStreaming = false
        NSLog("[RIGATTA-LF-NATIVE] stopStreaming")
        emit(["event": "rtmp_stopped", "errorDescription": "rtmp stopped"])
    }

    public func switchCamera() {
        guard let session else { return }
        let next: AVCaptureDevice.Position =
            session.captureDevicePosition == .back ? .front : .back
        session.captureDevicePosition = next
        NSLog("[RIGATTA-LF-NATIVE] switchCamera → \(next == .back ? "back" : "front")")
    }

    public func setZoomLevel(_ zoom: Double) {
        guard let session else { return }
        let clamped = CGFloat(max(1.0, min(3.0, zoom)))
        session.zoomScale = clamped
    }

    public func minZoomLevel() -> Double { 1.0 }

    public func maxZoomLevel() -> Double { 3.0 }

    // MARK: LFLiveSessionDelegate

    public func liveSession(_ session: LFLiveSession?, liveStateDidChange state: LFLiveState) {
        NSLog("[RIGATTA-LF-NATIVE] liveStateDidChange: \(state.rawValue)")
        switch state {
        case .ready:
            emitStatus(code: "NetConnection.Connect.Ready", level: "status", description: "")
        case .pending:
            emitStatus(code: "NetConnection.Connect.Pending", level: "status", description: "")
        case .start:
            emitStatus(code: "NetStream.Publish.Start", level: "status", description: "")
            emit(["event": "rtmp_connected", "errorDescription": ""])
        case .stop:
            isStreaming = false
            emit(["event": "rtmp_stopped", "errorDescription": "rtmp stopped"])
        case .error:
            isStreaming = false
            emitStatus(code: "NetConnection.Connect.Failed", level: "error", description: "LFLive state error")
            emit(["event": "rtmp_stream_error", "errorDescription": "LFLive state error"])
        default:
            break
        }
    }

    public func liveSession(_ session: LFLiveSession?, errorCode: LFLiveSocketErrorCode) {
        let message = "LFLive socket error \(errorCode.rawValue)"
        NSLog("[RIGATTA-LF-NATIVE] socket error: \(message)")
        emitStatus(code: "NetConnection.Connect.Failed", level: "error", description: message)
        emit(["event": "rtmp_stream_error", "errorDescription": message])
    }

    public func liveSession(_ session: LFLiveSession?, debugInfo: LFLiveDebug?) {
        guard let debugInfo else { return }
        NSLog(
            "[RIGATTA-LF-NATIVE] debug bandwidth=\(debugInfo.currentBandwidth) drop=\(debugInfo.dropFrame) unsent=\(debugInfo.unSendCount)"
        )
        emit([
            "event": "rtmp_probe",
            "bytesOut": Int(debugInfo.dataFlow),
            "bytesIn": 0,
            "currentBandwidth": Int(debugInfo.currentBandwidth),
            "bandwidth": Int(debugInfo.bandwidth),
            "dropFrame": debugInfo.dropFrame,
            "totalFrame": debugInfo.totalFrame,
            "unSendCount": debugInfo.unSendCount,
            "capturedVideoCount": debugInfo.capturedVideoCount,
            "capturedAudioCount": debugInfo.capturedAudioCount,
            "errorDescription": ""
        ])
    }

    // MARK: Helpers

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

    private func emitStatus(code: String, level: String, description: String) {
        emit([
            "event": "rtmp_status",
            "code": code,
            "level": level,
            "errorDescription": description
        ])
    }

    private func emit(_ payload: [String: Any]) {
        DispatchQueue.main.async { [weak self] in
            self?.eventSink?(payload)
        }
    }
}
