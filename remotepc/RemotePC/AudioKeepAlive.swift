import AVFoundation
import Foundation

/// Plays silence through the playback audio session so iOS keeps the app (and its TCP connection) alive in the background.
final class AudioKeepAlive {
    static let shared = AudioKeepAlive()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var buffer: AVAudioPCMBuffer?
    private var started = false
    private var observer: NSObjectProtocol?

    private init() {
        observer = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let self = self else { return }
            if let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt, let type = AVAudioSession.InterruptionType(rawValue: raw) {
                if type == .ended {
                    self.restart()
                }
            }
        }
    }

    func start() {
        DispatchQueue.main.async { [weak self] in
            self?.startNow()
        }
    }

    private func restart() {
        engine?.stop()
        engine = nil
        player = nil
        buffer = nil
        started = false
        startNow()
    }

    private func startNow() {
        if started { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
            let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100)!
            silence.frameLength = 44100
            if let channels = silence.floatChannelData {
                for c in 0..<Int(format.channelCount) {
                    memset(channels[c], 0, Int(silence.frameLength) * MemoryLayout<Float>.size)
                }
            }
            let eng = AVAudioEngine()
            let node = AVAudioPlayerNode()
            eng.attach(node)
            eng.connect(node, to: eng.mainMixerNode, format: format)
            eng.mainMixerNode.outputVolume = 0
            eng.prepare()
            try eng.start()
            node.scheduleBuffer(silence, at: nil, options: .loops, completionHandler: nil)
            node.play()
            self.engine = eng
            self.player = node
            self.buffer = silence
            self.started = true
        } catch {
            NSLog("RemotePC audio keepalive failed: %@", String(describing: error))
        }
    }
}
