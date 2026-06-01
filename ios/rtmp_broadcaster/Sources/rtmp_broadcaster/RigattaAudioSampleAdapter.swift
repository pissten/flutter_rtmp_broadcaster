import AVFoundation
import CoreMedia
import RTMPHaishinKit

/// AVCapture audio CMSampleBuffer → HaishinKit `append(_:when:)` (RTMPStream ignores audio CMSampleBuffer).
enum RigattaAudioSampleAdapter {
    static func append(_ sampleBuffer: CMSampleBuffer, to stream: RTMPStream) async {
        guard let formatDescription = sampleBuffer.formatDescription,
              CMFormatDescriptionGetMediaType(formatDescription) == kCMMediaType_Audio
        else { return }
        let format = AVAudioFormat(cmAudioFormatDescription: formatDescription)

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let seconds = pts.isValid ? CMTimeGetSeconds(pts) : CACurrentMediaTime()
        let when = AVAudioTime(
            sampleTime: AVAudioFramePosition(seconds * format.sampleRate),
            atRate: format.sampleRate
        )

        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0,
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)
        else { return }

        pcmBuffer.frameLength = frameCount
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer,
            at: 0,
            frameCount: Int32(frameCount),
            into: pcmBuffer.mutableAudioBufferList
        )
        guard status == noErr else { return }

        await stream.append(pcmBuffer, when: when)
    }
}
