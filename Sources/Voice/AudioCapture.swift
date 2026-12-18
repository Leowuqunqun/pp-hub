import AVFoundation
import CoreAudio

/// 麦克风采集：AVAudioEngine 输入 → 转成识别器要求的 16kHz 单声道格式 → 交给识别器
final class AudioCapture {
    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private(set) var targetFormat: AVAudioFormat
    private var channelLogged = false
    private var selectedChannel = 0
    private var peakRMS: Float = 0
    private var channelEnergy: [Double] = []

    /// 每个 buffer 回调（已转换为 targetFormat）
    var onBuffer: ((AVAudioPCMBuffer) -> Void)?
    /// 音量（0...1），供 HUD 画电平
    var onLevel: ((Float) -> Void)?
    /// 采集时长（秒）
    private(set) var recordedSeconds: Double = 0

    init(targetFormat: AVAudioFormat) {
        self.targetFormat = targetFormat
    }

    static func requestMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }

    func start() throws {
        recordedSeconds = 0
        channelLogged = false
        selectedChannel = 0
        peakRMS = 0
        channelEnergy = []
        let input = engine.inputNode
        let natural = input.outputFormat(forBus: 0)
        guard natural.sampleRate > 0 else {
            throw NSError(domain: "TypelessCore", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "麦克风不可用（采样率 0，检查系统输入设备）"])
        }
        guard let conv = AVAudioConverter(from: natural, to: targetFormat) else {
            throw NSError(domain: "TypelessCore", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "音频格式转换器创建失败"])
        }
        converter = conv

        let ratio = targetFormat.sampleRate / natural.sampleRate
        let tapBuffer: AVAudioFrameCount = 2048

        input.installTap(onBus: 0, bufferSize: tapBuffer, format: natural) { [weak self] buffer, _ in
            guard let self, let converter = self.converter else { return }
            // 内置麦克风数组会以多声道（离散布局，无 channelMap 默认下混成静音）上报；
            // 按累计能量选一路通道送识别，避免默认下混静音与多路相加的相位抵消。
            if buffer.format.channelCount > 1, let data = buffer.floatChannelData {
                let n = Int(buffer.frameLength)
                let chCount = Int(buffer.format.channelCount)
                if self.channelEnergy.isEmpty { self.channelEnergy = Array(repeating: 0, count: chCount) }
                for ch in 0..<chCount {
                    let p = data[ch]
                    var e: Double = 0
                    for i in 0..<n { e += Double(p[i] * p[i]) }
                    if self.channelEnergy.count > ch { self.channelEnergy[ch] += e }
                }
                // 按整段累计能量选通道，不在每块之间来回跳（会带来接缝毛刺）
                let best = self.channelEnergy.indices.max(by: { self.channelEnergy[$0] < self.channelEnergy[$1] }) ?? 0
                if converter.channelMap.first?.intValue != best {
                    converter.channelMap = [NSNumber(value: best)]
                }
                self.selectedChannel = best
                if !self.channelLogged {
                    self.channelLogged = true
                    Log.write("audio: 多声道输入（\(chCount)ch）→ 选取第 \(best) 通道送识别")
                }
            }
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let out = AVAudioPCMBuffer(pcmFormat: self.targetFormat, frameCapacity: capacity) else { return }
            var err: NSError?
            var supplied = false
            let status = converter.convert(to: out, error: &err) { _, outStatus in
                if supplied { outStatus.pointee = .noDataNow; return nil }
                supplied = true
                outStatus.pointee = .haveData
                return buffer
            }
            if let err { Log.write("audio: 转换失败 \(err.localizedDescription)"); return }
            guard status != .error, out.frameLength > 0 else { return }

            self.recordedSeconds += Double(out.frameLength) / self.targetFormat.sampleRate
            let rms = Self.rawRMS(out)
            self.peakRMS = max(self.peakRMS, rms)
            self.onLevel?(Self.level(from: rms))
            self.onBuffer?(out)
        }

        engine.prepare()
        try engine.start()
        Log.write("audio: 开始采集（自然格式 \(natural.sampleRate)Hz \(natural.channelCount)ch → \(targetFormat.sampleRate)Hz 单声道）")
    }

    func stop() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        let energies = channelEnergy.enumerated()
            .map { "\($0.offset):\(String(format: "%.3f", $0.element))" }
            .joined(separator: " ")
        let peakDB = 20 * log10(max(Double(peakRMS), 1e-7))
        Log.write("audio: 停止采集，录制 \(String(format: "%.2f", recordedSeconds))s，峰值 \(String(format: "%.1f", peakDB))dBFS"
            + (channelEnergy.isEmpty ? "" : "，选通道 \(selectedChannel)")
            + (energies.isEmpty ? "" : "，声道能量 [\(energies)]"))
    }

    private static func rawRMS(_ buffer: AVAudioPCMBuffer) -> Float {
        let n = Int(buffer.frameLength)
        guard n > 0 else { return 0 }
        let stride = buffer.format.isInterleaved ? Int(buffer.format.channelCount) : 1
        var sum: Double = 0
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let ch = buffer.floatChannelData?[0] else { return 0 }
            for i in 0..<n { let v = Double(ch[i * stride]); sum += v * v }
        case .pcmFormatInt16:
            // 识别器的目标格式是 Int16 交错；floatChannelData 在这里是 nil
            guard let ch = buffer.int16ChannelData?[0] else { return 0 }
            for i in 0..<n { let v = Double(ch[i * stride]) / 32768.0; sum += v * v }
        default:
            return 0
        }
        return Float((sum / Double(n)).squareRoot())
    }

    /// 映射到 0...1（-50dB 起点，近似人耳感知）
    private static func level(from rms: Float) -> Float {
        let db = 20 * log10(max(Double(rms), 1e-7))
        return Float(min(1, max(0, (db + 50) / 50)))
    }
}
