import AVFoundation
import Foundation
import LFLiveKit

/// Picks the best LFLive tier the active camera supports and aligns encode size + bitrates.
enum RigattaLFLiveVideoAdaptive {
    private static let preset720 = LFLiveVideoSessionPreset(rawValue: 2)!
    private static let preset540 = LFLiveVideoSessionPreset(rawValue: 1)!
    private static let preset360 = LFLiveVideoSessionPreset(rawValue: 0)!

    static func makeConfiguration(
        useBackCamera: Bool,
        landscape: Bool,
        outputOrientation: UIInterfaceOrientation
    ) -> LFLiveVideoConfiguration? {
        guard let config = LFLiveVideoConfiguration.defaultConfiguration(
            for: .high3,
            outputImageOrientation: outputOrientation
        ) else {
            return nil
        }

        let preset = highestSupportedPreset(useBackCamera: useBackCamera)
        config.sessionPreset = preset
        config.videoSize = encodeSize(for: preset, landscape: landscape)
        config.autorotate = true
        applyBitrates(for: preset, to: config)
        config.videoFrameRate = frameRate(for: preset)
        config.videoMaxKeyframeInterval = config.videoFrameRate * 2
        return config
    }

    static func isLandscapeOrientation(_ orientation: UIInterfaceOrientation) -> Bool {
        orientation == .landscapeLeft || orientation == .landscapeRight
    }

    static func isLandscape(deviceOrientation: UIDeviceOrientation) -> Bool {
        deviceOrientation == .landscapeLeft || deviceOrientation == .landscapeRight
    }

    /// LFLive/GPUImage expects inverted landscape vs interface (see LFVideoCapture statusBarChanged).
    static func lfliveOutputOrientation(
        deviceOrientation: UIDeviceOrientation,
        landscapeEncode: Bool
    ) -> UIInterfaceOrientation {
        if landscapeEncode {
            switch deviceOrientation {
            case .landscapeLeft:
                return .landscapeRight
            case .landscapeRight:
                return .landscapeLeft
            default:
                return .landscapeRight
            }
        }
        switch deviceOrientation {
        case .portrait:
            return .portrait
        case .portraitUpsideDown:
            return .portraitUpsideDown
        default:
            return .portrait
        }
    }

    static func lfliveOutputOrientation(
        interfaceOrientation: UIInterfaceOrientation,
        landscapeEncode: Bool
    ) -> UIInterfaceOrientation {
        if landscapeEncode {
            switch interfaceOrientation {
            case .landscapeLeft:
                return .landscapeRight
            case .landscapeRight:
                return .landscapeLeft
            default:
                return .landscapeRight
            }
        }
        return .portrait
    }

    /// Max stream bitrate when Flutter passes 0 (use tier defaults).
    static func defaultStreamCeilingBps(for config: LFLiveVideoConfiguration) -> UInt {
        UInt(config.videoMaxBitRate)
    }

    static func tierLabel(for preset: LFLiveVideoSessionPreset) -> String {
        switch preset.rawValue {
        case 2: return "720p"
        case 1: return "540p"
        default: return "360p"
        }
    }

    // MARK: - Device capability

    private static func highestSupportedPreset(useBackCamera: Bool) -> LFLiveVideoSessionPreset {
        let position: AVCaptureDevice.Position = useBackCamera ? .back : .front
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
        else {
            NSLog("[RIGATTA-LF-NATIVE] adaptive: no camera for position, fallback 360p")
            return preset360
        }

        let session = AVCaptureSession()
        guard let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input)
        else {
            NSLog("[RIGATTA-LF-NATIVE] adaptive: cannot open camera input, fallback 360p")
            return preset360
        }
        session.addInput(input)

        let candidates: [(LFLiveVideoSessionPreset, AVCaptureSession.Preset)] = [
            (preset720, .hd1280x720),
            (preset540, .iFrame960x540),
            (preset360, .vga640x480),
        ]

        for (lfPreset, avPreset) in candidates where session.canSetSessionPreset(avPreset) {
            NSLog(
                "[RIGATTA-LF-NATIVE] adaptive: chose %@ (AVCapture %@, camera=%@)",
                tierLabel(for: lfPreset),
                avPreset.rawValue,
                useBackCamera ? "back" : "front"
            )
            return lfPreset
        }

        NSLog("[RIGATTA-LF-NATIVE] adaptive: no preset supported, fallback 360p")
        return preset360
    }

    // MARK: - LFLive tier tables (from LFLiveVideoConfiguration.m)

    static func encodeSize(for preset: LFLiveVideoSessionPreset, landscape: Bool) -> CGSize {
        let portrait: CGSize
        switch preset.rawValue {
        case 2: portrait = CGSize(width: 720, height: 1280)
        case 1: portrait = CGSize(width: 540, height: 960)
        default: portrait = CGSize(width: 360, height: 640)
        }
        if !landscape {
            return portrait
        }
        return CGSize(width: portrait.height, height: portrait.width)
    }

    private static func frameRate(for preset: LFLiveVideoSessionPreset) -> UInt {
        preset.rawValue == 2 ? 30 : (preset.rawValue == 1 ? 30 : 30)
    }

    private static func applyBitrates(for preset: LFLiveVideoSessionPreset, to config: LFLiveVideoConfiguration) {
        switch preset.rawValue {
        case 2:
            // Higher ceiling helps motion on water (boat shake).
            config.videoBitRate = 2_000_000
            config.videoMaxBitRate = 2_500_000
            config.videoMinBitRate = 900_000
        case 1:
            config.videoBitRate = 1_200_000
            config.videoMaxBitRate = 1_600_000
            config.videoMinBitRate = 600_000
        default:
            config.videoBitRate = 900_000
            config.videoMaxBitRate = 1_200_000
            config.videoMinBitRate = 400_000
        }
    }
}
