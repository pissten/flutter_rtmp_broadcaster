import AVFoundation
import Flutter
import Foundation
import HaishinKit
import VideoToolbox

/// iOS RTMP push via HaishinKit (external AVCapture samples from `RtmppublisherPlugin.m`).
/// Android is unchanged in `android/`.
@objc
public class FlutterRTMPStreaming: NSObject {
    private let eventSink: FlutterEventSink
    private var rtmpConnection: RTMPConnection?
    private var rtmpStream: RTMPStream?
    private var qosDelegate: RigattaHaishinQoSDelegate?
    private var connectURL: String = ""
    private var streamName: String = ""
    private var retries: Int = 0
    private var isPublishing = false
    private var isPaused = false
    private var configuredBitrate: Int = 1_000_000
    private var configuredWidth: Int = 0
    private var configuredHeight: Int = 0

  private let pushMediaQueue = DispatchQueue(label: "rigatta.haishin.pushMedia", qos: .userInitiated)

    @objc
    public init(sink: @escaping FlutterEventSink) {
        self.eventSink = sink
        super.init()
    }

    @objc
    public func open(url: String, width: Int, height: Int, bitrate: Int) {
        closeInternal(emitStoppedEvent: false)

        let (base, name) = Self.parseRigattaRtmpUrl(url)
        connectURL = base
        streamName = name
        configuredWidth = width > 0 ? width : 480
        configuredHeight = height > 0 ? height : 720
        configuredBitrate = min(bitrate > 0 ? bitrate : 1_000_000, 1_024_000)

        emit([
            "event": "rtmp_debug_split",
            "connectUrl": connectURL,
            "publishName": streamName,
            "errorDescription": ""
        ])
        emit([
            "event": "rtmp_status",
            "code": "NetConnection.Connect.Pending",
            "level": "status",
            "errorDescription": ""
        ])

        let connection = RTMPConnection()
        connection.requireNetworkFramework = false
        connection.addEventListener(.rtmpStatus, selector: #selector(rtmpStatusHandler(_:)), observer: self)
        connection.addEventListener(.ioError, selector: #selector(rtmpErrorHandler(_:)), observer: self)

        let stream = RTMPStream(connection: connection)
        // Do not set captureSettings — plugin owns AVCaptureSession (see bfacd50).
        stream.videoSettings = [
            .width: configuredWidth,
            .height: configuredHeight,
            .profileLevel: kVTProfileLevel_H264_Baseline_AutoLevel,
            .maxKeyFrameIntervalDuration: 1,
            .bitrate: configuredBitrate
        ]

        let delegate = RigattaHaishinQoSDelegate(eventSink: eventSink, stream: stream)
        stream.delegate = delegate

        rtmpConnection = connection
        rtmpStream = stream
        qosDelegate = delegate
        isPublishing = true
        isPaused = false
        retries = 0

        NSLog(
            "[RIGATTA-HK] open connect=\(connectURL) publish=\(streamName) size=\(configuredWidth)x\(configuredHeight) bitrate=\(configuredBitrate)"
        )

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            NSLog("[RIGATTA-HK] connecting…")
            connection.connect(self.connectURL)
        }
    }

    @objc
    public func addVideoData(buffer: CMSampleBuffer) {
        guard isPublishing, !isPaused, let stream = rtmpStream else { return }
        guard CMSampleBufferGetImageBuffer(buffer) != nil else { return }
        pushMediaQueue.async { [weak self] in
            guard let self = self, self.isPublishing, !self.isPaused else { return }
            stream.appendSampleBuffer(buffer, withType: .video)
        }
    }

    @objc
    public func addAudioData(buffer: CMSampleBuffer) {
        guard isPublishing, !isPaused, let stream = rtmpStream else { return }
        pushMediaQueue.async { [weak self] in
            guard let self = self, self.isPublishing, !self.isPaused else { return }
            stream.appendSampleBuffer(buffer, withType: .audio)
        }
    }

    @objc
    public func pauseVideoStreaming() {
        isPaused = true
        rtmpStream?.paused = true
    }

    @objc
    public func resumeVideoStreaming() {
        isPaused = false
        rtmpStream?.paused = false
    }

    @objc
    public func getStreamStatistics() -> NSDictionary {
        let stream = rtmpStream
        let bitrate = (stream?.videoSettings[.bitrate] as? NSNumber)?.intValue ?? configuredBitrate
        return [
            "state": isPublishing ? 1 : 0,
            "isPublishing": isPublishing,
            "isPaused": isPaused,
            "currentBandwidth": bitrate,
            "bandwidth": bitrate,
            "dropFrame": 0,
            "totalFrame": 0,
            "capturedAudioCount": 0,
            "capturedVideoCount": 0,
            "unSendCount": 0,
            "bitrate": bitrate,
            "width": configuredWidth,
            "height": configuredHeight,
        ]
    }

    @objc
    public func close() {
        closeInternal(emitStoppedEvent: true)
    }

    @objc
    private func rtmpStatusHandler(_ notification: Notification) {
        let e = Event.from(notification)
        guard let data = e.data as? ASObject, let code = data["code"] as? String else {
            return
        }
        NSLog("[RIGATTA-HK] rtmpStatus \(code)")
        emit([
            "event": "rtmp_status",
            "code": code,
            "level": "status",
            "errorDescription": (data["description"] as? String) ?? ""
        ])

        switch code {
        case RTMPConnection.Code.connectSuccess.rawValue:
            retries = 0
            rtmpStream?.publish(streamName)
            emit(["event": "rtmp_connected", "errorDescription": ""])
            emit([
                "event": "rtmp_status",
                "code": "NetStream.Publish.Start",
                "level": "status",
                "errorDescription": ""
            ])
        case RTMPConnection.Code.connectFailed.rawValue, RTMPConnection.Code.connectClosed.rawValue:
            scheduleReconnectOrFail(eventType: e.type.rawValue)
        default:
            break
        }
    }

    @objc
    private func rtmpErrorHandler(_ notification: Notification) {
        NSLog("[RIGATTA-HK] ioError \(notification.name.rawValue)")
        scheduleReconnectOrFail(eventType: notification.name.rawValue)
    }

    private func scheduleReconnectOrFail(eventType: String) {
        guard isPublishing else { return }
        guard retries < 3, let connection = rtmpConnection else {
            isPublishing = false
            emit([
                "event": "rtmp_stream_error",
                "errorDescription": "RTMP connection failed: \(eventType)"
            ])
            return
        }
        retries += 1
        let delay = pow(2.0, Double(retries))
        emit([
            "event": "rtmp_retry",
            "errorDescription": "connection failed \(eventType)"
        ])
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.isPublishing else { return }
            connection.connect(self.connectURL)
        }
    }

    private func closeInternal(emitStoppedEvent: Bool) {
        isPublishing = false
        isPaused = false
        if let connection = rtmpConnection {
            connection.removeEventListener(.rtmpStatus, selector: #selector(rtmpStatusHandler(_:)), observer: self)
            connection.removeEventListener(.ioError, selector: #selector(rtmpErrorHandler(_:)), observer: self)
            connection.close()
        }
        rtmpStream?.close()
        rtmpStream = nil
        rtmpConnection = nil
        qosDelegate = nil
        connectURL = ""
        streamName = ""

        if emitStoppedEvent {
            emit(["event": "rtmp_stopped", "errorDescription": "rtmp disconnected"])
        }
    }

    private func emit(_ payload: [String: Any]) {
        DispatchQueue.main.async {
            self.eventSink(payload)
        }
    }

    /// `rtmp://host:1935/Event1_DEV-001` → connect `rtmp://host:1935`, publish `Event1_DEV-001`
    private static func parseRigattaRtmpUrl(_ url: String) -> (String, String) {
        guard let parsed = URL(string: url), let host = parsed.host else {
            return (url, "")
        }
        let port = parsed.port ?? 1935
        let base = "rtmp://\(host):\(port)"
        var path = parsed.path
        if path.hasPrefix("/") {
            path.removeFirst()
        }
        return (base, path)
    }
}

// MARK: - HaishinKit adaptive bitrate (optional QoS)

private final class RigattaHaishinQoSDelegate: NSObject, RTMPStreamDelegate {
    private weak var stream: RTMPStream?
    private let eventSink: FlutterEventSink
    private let minBitrate: UInt32 = 280 * 1024
    private let maxBitrate: UInt32 = 1024 * 1024
    private let incrementBitrate: UInt32 = 128 * 1024

    init(eventSink: @escaping FlutterEventSink, stream: RTMPStream) {
        self.eventSink = eventSink
        self.stream = stream
    }

    func didPublishSufficientBW(_ stream: RTMPStream, withConnection: RTMPConnection) {
        guard let videoBitrate = stream.videoSettings[.bitrate] as? UInt32 else { return }
        var newVideoBitrate = videoBitrate + incrementBitrate
        if newVideoBitrate > maxBitrate {
            newVideoBitrate = maxBitrate
        }
        stream.videoSettings[.bitrate] = newVideoBitrate
        emitProbe(stream: stream, bitrate: Int(newVideoBitrate))
    }

    func didPublishInsufficientBW(_ stream: RTMPStream, withConnection: RTMPConnection) {
        guard let videoBitrate = stream.videoSettings[.bitrate] as? UInt32 else { return }
        var newVideoBitrate = UInt32(max(Int(videoBitrate / 2), Int(minBitrate)))
        stream.videoSettings[.bitrate] = newVideoBitrate
        emitProbe(stream: stream, bitrate: Int(newVideoBitrate))
    }

    func clear() {}

    private func emitProbe(stream: RTMPStream, bitrate: Int) {
        DispatchQueue.main.async { [eventSink] in
            eventSink([
                "event": "rtmp_probe",
                "bytesOut": 0,
                "bytesIn": 0,
                "currentBandwidth": bitrate,
                "bandwidth": bitrate,
                "dropFrame": 0,
                "totalFrame": 0,
                "unSendCount": 0,
                "capturedVideoCount": 0,
                "capturedAudioCount": 0,
                "errorDescription": ""
            ])
        }
    }
}
