import AVFoundation
import Flutter
import Foundation
import HaishinKit
import RTMPHaishinKit
import VideoToolbox

/// iOS RTMP via HaishinKit 2.x (SPM). External samples from `RtmppublisherPlugin.m`.
/// Android code under `android/` is not modified.
@objc
public class FlutterRTMPStreaming: NSObject {
    private let eventSink: FlutterEventSink
    private var session: HaishinRTMPSession?
    private let pushMediaQueue = DispatchQueue(label: "rigatta.haishin.pushMedia", qos: .userInitiated)

    @objc
    public init(sink: @escaping FlutterEventSink) {
        self.eventSink = sink
        super.init()
    }

    @objc
    public func open(url: String, width: Int, height: Int, bitrate: Int) {
        closeInternal(emitStoppedEvent: false)

        let wire = Self.parseRigattaRtmpUrl(url)
        let w = width > 0 ? width : 480
        let h = height > 0 ? height : 720
        let bps = min(bitrate > 0 ? bitrate : 1_000_000, 1_024_000)

        emit([
            "event": "rtmp_debug_split",
            "connectUrl": wire.connectURL,
            "publishName": wire.publishName,
            "errorDescription": ""
        ])
        emit([
            "event": "rtmp_status",
            "code": "NetConnection.Connect.Pending",
            "level": "status",
            "errorDescription": ""
        ])

        let session = HaishinRTMPSession(
            connectURL: wire.connectURL,
            publishName: wire.publishName,
            fcPublishName: wire.fcPublishName,
            width: w,
            height: h,
            bitRate: bps,
            onEvent: { [weak self] payload in
                self?.emit(payload)
            }
        )
        self.session = session
        session.start()
        NSLog(
            "[RIGATTA-HK2] wireIntent input=\(url) connect=\(wire.connectURL) publish='\(wire.publishName)' fcPublish=\(wire.fcPublishName ?? "nil") \(w)x\(h) bps=\(bps)"
        )
    }

    /// Copy before async queue — capture thread may reuse the original CMSampleBuffer immediately.
    private static func copySampleBuffer(_ buffer: CMSampleBuffer) -> CMSampleBuffer? {
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopy(
            allocator: kCFAllocatorDefault,
            sampleBuffer: buffer,
            sampleBufferOut: &copy
        )
        guard status == noErr else { return nil }
        return copy
    }

    @objc
    public func addVideoData(buffer: CMSampleBuffer) {
        guard CMSampleBufferGetImageBuffer(buffer) != nil,
              let copy = Self.copySampleBuffer(buffer) else { return }
        let session = session
        pushMediaQueue.async {
            session?.appendVideo(copy)
        }
    }

    @objc
    public func addAudioData(buffer: CMSampleBuffer) {
        guard let copy = Self.copySampleBuffer(buffer) else { return }
        let session = session
        pushMediaQueue.async {
            session?.appendAudio(copy)
        }
    }

    @objc
    public func pauseVideoStreaming() {
        session?.setPaused(true)
    }

    @objc
    public func resumeVideoStreaming() {
        session?.setPaused(false)
    }

    @objc
    public func getStreamStatistics() -> NSDictionary {
        session?.statistics() ?? [
            "state": 0,
            "isPublishing": false,
            "isPaused": false,
            "currentBandwidth": 0,
            "bandwidth": 0,
            "dropFrame": 0,
            "totalFrame": 0,
            "capturedAudioCount": 0,
            "capturedVideoCount": 0,
            "unSendCount": 0,
        ]
    }

    @objc
    public func close() {
        closeInternal(emitStoppedEvent: true)
    }

    private func closeInternal(emitStoppedEvent: Bool) {
        let ending = session
        session = nil
        ending?.stop(emitStoppedEvent: emitStoppedEvent)
    }

    private func emit(_ payload: [String: Any]) {
        DispatchQueue.main.async {
            self.eventSink(payload)
        }
    }

    /// Matches Android `Camera.logAndroidWireIntent` (go2rtc single-path URLs).
    private struct RigattaRtmpWire {
        let connectURL: String
        let publishName: String
        let fcPublishName: String?
    }

    private static func parseRigattaRtmpUrl(_ url: String) -> RigattaRtmpWire {
        guard let parsed = URL(string: url), let host = parsed.host else {
            return RigattaRtmpWire(connectURL: url, publishName: "", fcPublishName: nil)
        }
        let scheme = parsed.scheme ?? "rtmp"
        let port = parsed.port ?? 1935
        var path = parsed.path
        if path.hasPrefix("/") {
            path.removeFirst()
        }
        if path.isEmpty {
            return RigattaRtmpWire(
                connectURL: "\(scheme)://\(host):\(port)",
                publishName: "",
                fcPublishName: nil
            )
        }
        if let slash = path.lastIndex(of: "/") {
            let app = String(path[..<slash])
            let stream = String(path[path.index(after: slash)...])
            let connect = app.isEmpty
                ? "\(scheme)://\(host):\(port)"
                : "\(scheme)://\(host):\(port)/\(app)"
            return RigattaRtmpWire(
                connectURL: connect,
                publishName: stream,
                fcPublishName: stream.isEmpty ? nil : stream
            )
        }
        // go2rtc publisher: én path = app (ingen separat streamkey). Samme som Android wireIntent.
        // Connect: full URL. publish(""). fcPublishName = path for FCPublish/releaseStream.
        return RigattaRtmpWire(
            connectURL: url,
            publishName: "",
            fcPublishName: path
        )
    }
}

// MARK: - HaishinKit 2.x session (actors)

private final class HaishinRTMPSession {
    private let connectURL: String
    private let publishName: String
    private let fcPublishName: String?
    private let width: Int
    private let height: Int
    private let bitRate: Int
    private let onEvent: ([String: Any]) -> Void

    private var workTask: Task<Void, Never>?
    private let gate = NSLock()
    private var canPush = false
    private var paused = false
    private var appendVideoOwnedCount = 0
    private var connection: RTMPConnection?
    private var stream: RTMPStream?

    init(
        connectURL: String,
        publishName: String,
        fcPublishName: String?,
        width: Int,
        height: Int,
        bitRate: Int,
        onEvent: @escaping ([String: Any]) -> Void
    ) {
        self.connectURL = connectURL
        self.publishName = publishName
        self.fcPublishName = fcPublishName
        self.width = width
        self.height = height
        self.bitRate = bitRate
        self.onEvent = onEvent
    }

    func start() {
        workTask?.cancel()
        workTask = Task { [weak self] in
            await self?.run()
        }
    }

    func stop(emitStoppedEvent: Bool) {
        workTask?.cancel()
        workTask = nil
        gate.lock()
        canPush = false
        let conn = connection
        let strm = stream
        connection = nil
        stream = nil
        gate.unlock()

        Task {
            try? await strm?.close()
            try? await conn?.close()
        }

        if emitStoppedEvent {
            onEvent(["event": "rtmp_stopped", "errorDescription": "rtmp disconnected"])
        }
    }

    func setPaused(_ value: Bool) {
        gate.lock()
        paused = value
        gate.unlock()
    }

    func appendVideo(_ buffer: CMSampleBuffer) {
        gate.lock()
        let ok = canPush && !paused
        let strm = stream
        gate.unlock()
        guard ok, let strm else { return }
        appendVideoOwnedCount += 1
        if appendVideoOwnedCount == 1 {
            NSLog("[RIGATTA-HK2] first video frame → HaishinKit encoder")
        }
        Task {
            await strm.append(buffer)
        }
    }

    func appendAudio(_ buffer: CMSampleBuffer) {
        gate.lock()
        let ok = canPush && !paused
        let strm = stream
        gate.unlock()
        guard ok, let strm else { return }
        Task {
            await RigattaAudioSampleAdapter.append(buffer, to: strm)
        }
    }

    func statistics() -> NSDictionary {
        gate.lock()
        let publishing = canPush
        let isPaused = paused
        let bps = bitRate
        gate.unlock()
        return [
            "state": publishing ? 1 : 0,
            "isPublishing": publishing,
            "isPaused": isPaused,
            "currentBandwidth": bps,
            "bandwidth": bps,
            "dropFrame": 0,
            "totalFrame": 0,
            "capturedAudioCount": 0,
            "capturedVideoCount": 0,
            "unSendCount": 0,
            "bitrate": bps,
            "width": width,
            "height": height,
        ]
    }

    /// go2rtc/nginx-rtmp often sends onStatus with only `code` (no `level`) → RTMPStatus init fails, HaishinKit throws `requestFailed`.
    private static func rtmpSendableString(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let s = value as? String { return s }
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional, let child = mirror.children.first {
            return rtmpSendableString(child.value)
        }
        return nil
    }

    private static func rtmpStatusCode(in response: RTMPResponse) -> String? {
        if let code = response.status?.code {
            return code
        }
        for arg in response.arguments {
            guard let arg else { continue }
            if let obj = arg as? AMFObject, let code = rtmpSendableString(obj["code"]) {
                return code
            }
            if let dict = arg as? [String: Any], let code = rtmpSendableString(dict["code"]) {
                return code
            }
            if let dict = arg as? NSDictionary, let code = rtmpSendableString(dict["code"]) {
                return code
            }
        }
        return nil
    }

    private static func isGo2rtcPublishStart(_ error: Error) -> Bool {
        if let streamError = error as? RTMPStream.Error,
           case .requestFailed(let response) = streamError,
           rtmpStatusCode(in: response) == "NetStream.Publish.Start" {
            return true
        }
        return String(describing: error).contains("NetStream.Publish.Start")
    }

    private func markPublishingReady() {
        gate.lock()
        canPush = true
        gate.unlock()
        onEvent(["event": "rtmp_connected", "errorDescription": ""])
        onEvent([
            "event": "rtmp_status",
            "code": "NetStream.Publish.Start",
            "level": "status",
            "errorDescription": ""
        ])
        onEvent([
            "event": "rtmp_status",
            "code": "NetConnection.Connect.Success",
            "level": "status",
            "errorDescription": ""
        ])
    }

    private func publishStream(_ stream: RTMPStream, name: String?) async throws {
        do {
            let response = try await stream.publish(name)
            if let code = Self.rtmpStatusCode(in: response) {
                NSLog("[RIGATTA-HK2] publish response code=\(code)")
            }
        } catch let error as RTMPStream.Error {
            if case .requestFailed(let response) = error {
                let code = Self.rtmpStatusCode(in: response) ?? "?"
                NSLog("[RIGATTA-HK2] publish requestFailed parsed code=\(code)")
                if code == "NetStream.Publish.Start" {
                    NSLog("[RIGATTA-HK2] publish ok — rigattaForceStartPublishing")
                    await stream.rigattaForceStartPublishing(name: name ?? "", type: RTMPStream.HowToPublish.live)
                    return
                }
            }
            throw error
        }
    }

    private func run() async {
        // go2rtc/nginx-rtmp: disable HaishinKit E-RTMP connect extras (HEVC/Opus fourCc) or connect never completes.
        let connection = RTMPConnection(
            fourCcList: nil,
            videoFourCcInfoMap: nil,
            audioFourCcInfoMap: nil,
            capsEx: 0,
            requestTimeout: 5_000
        )
        // Android baseline: releaseStream + FCPublish fire-and-forget (go2rtc never answers FCPublish).
        let stream = RTMPStream(connection: connection, fcPublishName: fcPublishName)
        gate.lock()
        self.connection = connection
        self.stream = stream
        gate.unlock()

        let statusTask = Task {
            for await status in await connection.status {
                NSLog(
                    "[RIGATTA-HK2] conn status code=\(status.code) level=\(status.level) desc=\(status.description)"
                )
            }
        }

        let publishArg: String? = publishName.isEmpty ? "" : publishName

        do {
            var videoSettings = VideoCodecSettings(
                videoSize: CGSize(width: width, height: height),
                bitRate: bitRate,
                profileLevel: kVTProfileLevel_H264_Baseline_AutoLevel as String,
                maxKeyFrameIntervalDuration: 1,
                allowFrameReordering: false
            )
            videoSettings.expectedFrameRate = 30
            try await stream.setVideoSettings(videoSettings)

            var audioSettings = AudioCodecSettings(bitRate: 128_000, sampleRate: 44_100)
            try await stream.setAudioSettings(audioSettings)

            NSLog("[RIGATTA-HK2] connecting \(connectURL)")
            let connectResponse = try await connection.connect(connectURL)
            if let status = connectResponse.status {
                NSLog("[RIGATTA-HK2] connect response \(status.code) \(status.description)")
            }

            NSLog("[RIGATTA-HK2] publishing name='\(publishName)' fcPublish=\(fcPublishName ?? "nil")")
            try await publishStream(stream, name: publishArg)
            markPublishingReady()

            var statsTick = 0
            while !Task.isCancelled {
                statsTick += 1
                if statsTick % 4 == 0 {
                    let bytes = await stream.info.byteCount
                    NSLog("[RIGATTA-HK2] bytesOut=\(bytes) canPush=\(canPush)")
                }
                try await Task.sleep(nanoseconds: 500_000_000)
            }
        } catch {
            if Self.isGo2rtcPublishStart(error) {
                NSLog("[RIGATTA-HK2] publish ok via fallback — rigattaForceStartPublishing")
                await stream.rigattaForceStartPublishing(name: publishArg ?? "", type: RTMPStream.HowToPublish.live)
                markPublishingReady()
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
            } else {
                NSLog("[RIGATTA-HK2] error \(error)")
                gate.lock()
                canPush = false
                gate.unlock()
                onEvent([
                    "event": "rtmp_stream_error",
                    "errorDescription": String(describing: error)
                ])
            }
        }
        statusTask.cancel()
    }
}
