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
    private var enableAudio = true
    private var useBackCamera = true
    /// Device is landscape — preview + encode use 1280×720 without session rebuild.
    private var isPreviewLandscape = false
    private var activeStreamUrl: String?
    private var lastStreamBitrate = 0
    private var orientationObserver: NSObjectProtocol?
    /// Current RTMP encode aspect; republish when portrait ↔ landscape (HLS copy needs clean publish).
    private var lastStreamEncodeLandscape: Bool?
    private var layoutRepublishWorkItem: DispatchWorkItem?
    private var isRtmpLayoutRepublish = false
    /// When true, ignore device rotation that would republish RTMP (Flutter locks UI orientation).
    private var lockEncodeAspectDuringStream = false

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
        self.enableAudio = enableAudio
        self.useBackCamera = useBackCamera
        isPreviewLandscape = false
        startDeviceOrientationMonitoring()
        rebuildCaptureSession(resumeStreaming: false)
        applyCaptureLayoutForDevice()
    }

    @objc(updateStreamOrientation:)
    public func updateStreamOrientation(_ landscape: Bool) {
        if lockEncodeAspectDuringStream,
           let locked = lastStreamEncodeLandscape,
           landscape != locked
        {
            return
        }
        guard landscape != isPreviewLandscape else {
            applyCaptureLayoutForDevice()
            return
        }
        isPreviewLandscape = landscape
        applyCaptureLayoutForDevice()
    }

    @objc(setStreamOrientationLocked:)
    public func setStreamOrientationLocked(_ locked: Bool) {
        lockEncodeAspectDuringStream = locked
        NSLog(
            "[RIGATTA-LF-NATIVE] stream orientation lock → %@",
            locked ? "ON (no republish on rotate)" : "OFF"
        )
    }

    public func dispose() {
        layoutRepublishWorkItem?.cancel()
        stopDeviceOrientationMonitoring()
        stopStreaming()
        session?.running = false
        session?.delegate = nil
        session?.preView = nil
        session = nil
        videoConfiguration = nil
        isStreaming = false
        activeStreamUrl = nil
        lastStreamBitrate = 0
        NSLog("[RIGATTA-LF-NATIVE] dispose")
    }

    private func startDeviceOrientationMonitoring() {
        stopDeviceOrientationMonitoring()
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleDeviceOrientationChanged()
        }
    }

    private func stopDeviceOrientationMonitoring() {
        if let orientationObserver {
            NotificationCenter.default.removeObserver(orientationObserver)
            self.orientationObserver = nil
        }
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
    }

    private func handleDeviceOrientationChanged() {
        if lockEncodeAspectDuringStream { return }
        let device = UIDevice.current.orientation
        guard device != .unknown, device != .faceUp, device != .faceDown else { return }
        let landscape = device == .landscapeLeft || device == .landscapeRight
        guard landscape != isPreviewLandscape else {
            applyCaptureLayoutForDevice()
            return
        }
        isPreviewLandscape = landscape
        applyCaptureLayoutForDevice()
    }

    private func rebuildCaptureSession(resumeStreaming: Bool) {
        let streamUrl = activeStreamUrl
        let streamBitrate = lastStreamBitrate
        stopStreaming()

        session?.running = false
        session?.delegate = nil
        session?.preView = nil
        session = nil
        videoConfiguration = nil

        guard let audioConfig = LFLiveAudioConfiguration.defaultConfiguration(for: .high) else {
            NSLog("[RIGATTA-LF-NATIVE] audio configuration failed")
            return
        }

        guard let videoConfig = RigattaLFLiveVideoAdaptive.makeConfiguration(
            useBackCamera: useBackCamera,
            landscape: false,
            outputOrientation: .portrait
        ) else {
            NSLog("[RIGATTA-LF-NATIVE] video configuration failed")
            return
        }

        guard let liveSession = LFLiveSession(
            audioConfiguration: audioConfig,
            videoConfiguration: videoConfig
        ) else {
            NSLog("[RIGATTA-LF-NATIVE] LFLiveSession init failed")
            return
        }

        liveSession.delegate = self
        liveSession.adaptiveBitrate = true
        liveSession.reconnectCount = 0
        liveSession.reconnectInterval = 1
        liveSession.captureDevicePosition =
            useBackCamera ? AVCaptureDevice.Position.back : AVCaptureDevice.Position.front
        liveSession.muted = !enableAudio
        liveSession.beautyFace = false

        videoConfiguration = videoConfig
        session = liveSession
        if let previewContainer {
            liveSession.preView = previewContainer
        }

        liveSession.running = true
        NSLog(
            "[RIGATTA-LF-NATIVE] capture encode=portrait adaptive=%@ size=%.0fx%.0f avPreset=%@ audio=\(enableAudio) camera=\(useBackCamera ? "back" : "front")",
            RigattaLFLiveVideoAdaptive.tierLabel(for: videoConfig.sessionPreset),
            videoConfig.videoSize.width,
            videoConfig.videoSize.height,
            videoConfig.avSessionPreset ?? "?"
        )

        if resumeStreaming, let streamUrl {
            startStreaming(url: streamUrl, bitrate: streamBitrate)
        }
    }

    private func currentInterfaceOrientation() -> UIInterfaceOrientation {
        if let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
        {
            return scene.interfaceOrientation
        }
        return .portrait
    }

    /// LFLive/GPUImage inverts landscape vs interface (see LFVideoCapture statusBarChanged).
    private func resolvedLfliveOrientation() -> UIInterfaceOrientation {
        let device = UIDevice.current.orientation
        if device != .unknown, device != .faceUp, device != .faceDown {
            return RigattaLFLiveVideoAdaptive.lfliveOutputOrientation(
                deviceOrientation: device,
                landscapeEncode: isPreviewLandscape
            )
        }
        return RigattaLFLiveVideoAdaptive.lfliveOutputOrientation(
            interfaceOrientation: currentInterfaceOrientation(),
            landscapeEncode: isPreviewLandscape
        )
    }

    /// Match encode size to device orientation; republish RTMP when aspect changes during live.
    private func applyCaptureLayoutForDevice() {
        guard let videoConfig = videoConfiguration else { return }

        let previousStreamLandscape = lastStreamEncodeLandscape
        let encodeLandscape =
            lockEncodeAspectDuringStream
            ? (lastStreamEncodeLandscape ?? isPreviewLandscape)
            : isPreviewLandscape
        let orientation = resolvedLfliveOrientation()
        let encodeSize = RigattaLFLiveVideoAdaptive.encodeSize(
            for: videoConfig.sessionPreset,
            landscape: encodeLandscape
        )

        videoConfig.outputImageOrientation = orientation
        videoConfig.videoSize = encodeSize

        guard let session else { return }

        if let streamInfo = session.value(forKey: "streamInfo") as? NSObject,
           streamInfo.responds(to: Selector(("setVideoConfiguration:")))
        {
            streamInfo.setValue(videoConfig, forKey: "videoConfiguration")
        }

        guard let capture = session.value(forKey: "videoCaptureSource") as? NSObject else {
            refreshPreviewLayout()
            return
        }

        if let camera = capture.value(forKey: "videoCamera") as? NSObject {
            camera.setValue(orientation.rawValue, forKey: "outputImageOrientation")
        }

        let reloadSelector = Selector(("reloadFilter"))
        if capture.responds(to: reloadSelector) {
            capture.perform(reloadSelector)
        }

        let setPreView = Selector(("setPreView:"))
        if let previewContainer, capture.responds(to: setPreView) {
            capture.perform(setPreView, with: previewContainer)
        } else {
            refreshPreviewLayout()
        }

        NSLog(
            "[RIGATTA-LF-NATIVE] capture layout → %@ size=%.0fx%.0f orientation=%ld stream=%@",
            encodeLandscape ? "landscape" : "portrait",
            encodeSize.width,
            encodeSize.height,
            orientation.rawValue,
            isStreaming ? "live" : "idle"
        )

        if isStreaming,
           !lockEncodeAspectDuringStream,
           let previousStreamLandscape,
           previousStreamLandscape != encodeLandscape
        {
            scheduleRtmpRepublishForAspectChange()
        } else if isStreaming {
            lastStreamEncodeLandscape = encodeLandscape
        }
    }

    private func scheduleRtmpRepublishForAspectChange() {
        layoutRepublishWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.republishRtmpForAspectChange()
        }
        layoutRepublishWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    private func clearRtmpSendBuffer(on session: LFLiveSession) {
        guard let socket = session.value(forKey: "socket") as? NSObject else { return }
        if let buffer = socket.value(forKey: "buffer") as? NSObject,
           buffer.responds(to: Selector(("removeAllObject")))
        {
            buffer.perform(Selector(("removeAllObject")))
        }
        socket.setValue(false, forKey: "sendVideoHead")
        socket.setValue(false, forKey: "sendAudioHead")
    }

    /// Clean RTMP publish with new dimensions (required for go2rtc/restreamer codec copy).
    private func republishRtmpForAspectChange() {
        guard isStreaming, !isRtmpLayoutRepublish, let session, let url = activeStreamUrl,
              let videoConfig = videoConfiguration
        else { return }

        isRtmpLayoutRepublish = true
        clearRtmpSendBuffer(on: session)
        session.stopLive()
        session.setValue(nil, forKey: "videoEncoder")
        applyStreamBitrates(bitrate: lastStreamBitrate, to: videoConfig)
        lastStreamEncodeLandscape = isPreviewLandscape

        let stream = LFLiveStreamInfo()
        stream.url = url
        session.startLive(stream)

        NSLog(
            "[RIGATTA-LF-NATIVE] republish RTMP → %.0fx%.0f (%@)",
            videoConfig.videoSize.width,
            videoConfig.videoSize.height,
            isPreviewLandscape ? "landscape" : "portrait"
        )
    }

    private func applyStreamBitrates(bitrate: Int, to videoConfig: LFLiveVideoConfiguration) {
        let tierCeiling = RigattaLFLiveVideoAdaptive.defaultStreamCeilingBps(for: videoConfig)
        let requestedCeiling = bitrate > 0 ? UInt(bitrate) : tierCeiling
        let ceilingBps = min(requestedCeiling, max(tierCeiling, UInt(Double(tierCeiling) * 1.15)))
        let startBps = UInt(
            max(
                400_000,
                min(Int(Double(ceilingBps) * 0.55), Int(ceilingBps))
            )
        )
        let minBps = UInt(
            max(
                120_000,
                min(Int(Double(ceilingBps) * 0.22), Int(startBps) - 20_000)
            )
        )
        videoConfig.videoBitRate = startBps
        videoConfig.videoMaxBitRate = ceilingBps
        videoConfig.videoMinBitRate = UInt(max(120_000, min(Int(minBps), Int(startBps) - 50_000)))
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

        applyCaptureLayoutForDevice()

        guard let videoConfig = videoConfiguration else { return }
        applyStreamBitrates(bitrate: bitrate, to: videoConfig)
        session.setValue(nil, forKey: "videoEncoder")

        let stream = LFLiveStreamInfo()
        stream.url = normalizeUrlForLFLive(url)
        activeStreamUrl = stream.url
        lastStreamBitrate = bitrate
        lastStreamEncodeLandscape = isPreviewLandscape
        session.startLive(stream)
        isStreaming = true

        NSLog(
            "[RIGATTA-LF-NATIVE] startStreaming url=%@ size=%.0fx%.0f start=%@ max=%@",
            stream.url ?? "",
            videoConfig.videoSize.width,
            videoConfig.videoSize.height,
            String(videoConfig.videoBitRate),
            String(videoConfig.videoMaxBitRate)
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
        activeStreamUrl = nil
        lastStreamEncodeLandscape = nil
        layoutRepublishWorkItem?.cancel()
        NSLog("[RIGATTA-LF-NATIVE] stopStreaming")
        emit(["event": "rtmp_stopped", "errorDescription": "rtmp stopped"])
    }

    public func switchCamera() {
        guard session != nil else { return }
        useBackCamera.toggle()
        let resume = isStreaming
        NSLog(
            "[RIGATTA-LF-NATIVE] switchCamera → \(useBackCamera ? "back" : "front")"
        )
        rebuildCaptureSession(resumeStreaming: resume)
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
            isRtmpLayoutRepublish = false
            emitStatus(code: "NetStream.Publish.Start", level: "status", description: "")
            emit(["event": "rtmp_connected", "errorDescription": ""])
        case .stop:
            if isRtmpLayoutRepublish {
                break
            }
            isStreaming = false
            emit(["event": "rtmp_stopped", "errorDescription": "rtmp stopped"])
        case .error:
            isRtmpLayoutRepublish = false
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
