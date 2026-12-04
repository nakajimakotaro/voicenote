import AVFoundation
import AudioToolbox

/// 音声ファイルを指定のサンプルレートのモノラルFloat32に変換しながら少しずつ読む。
/// 全体をメモリに展開しない。1つのTaskの中だけで使う
private final class AssetPCMReader: @unchecked Sendable {
    let sampleRate: Double
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    /// AVAssetReaderに触るのはこのキューの上だけ
    private let queue = DispatchQueue(label: "AudioIO.PCMReader")

    /// - Parameters:
    ///   - startMs: 読み始める位置。解析の再開やカット後の区間の切り出しに使う
    ///   - endMs: 読み終える位置。nilなら末尾まで
    init(url: URL, sampleRate: Double, startMs: Int = 0, endMs: Int? = nil) async throws {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw AudioIOError.noAudioTrack
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        output.alwaysCopiesSampleData = false

        let reader = try AVAssetReader(asset: asset)
        let start = CMTime(value: CMTimeValue(startMs), timescale: 1000)
        let duration = endMs.map { CMTime(value: CMTimeValue($0 - startMs), timescale: 1000) } ?? .positiveInfinity
        reader.timeRange = CMTimeRange(start: start, duration: duration)
        guard reader.canAdd(output) else { throw AudioIOError.unreadable("音声トラックの変換を準備できません") }
        reader.add(output)
        guard reader.startReading() else {
            throw AudioIOError.unreadable(reader.error?.localizedDescription ?? "startReading")
        }
        self.sampleRate = sampleRate
        self.reader = reader
        self.output = output
    }

    deinit {
        if reader.status == .reading { reader.cancelReading() }
    }

    /// 次のまとまりのサンプルを `buffer` の末尾に足す。終端ならfalse
    func read(appendingTo buffer: inout [Float]) async throws -> Bool {
        guard let samples = try await next() else { return false }
        buffer.append(contentsOf: samples)
        return true
    }

    /// `copyNextSampleBuffer` はデコードが終わるまでスレッドを止める。Swift Concurrencyのスレッドで待つと、
    /// 同時に読む数がスレッドプールの幅（CPUコア数）に達したとき、AVFoundationの内部処理に回るスレッドが
    /// なくなってすべて止まる。そのため専用のキューで待ち、呼び出し側のスレッドは手放す
    private func next() async throws -> [Float]? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try self.copyNext() })
            }
        }
    }

    /// 終端ならnil。データのないバッファなら空の配列
    private func copyNext() throws -> [Float]? {
        guard let sample = output.copyNextSampleBuffer() else {
            if reader.status == .failed {
                throw AudioIOError.unreadable(reader.error?.localizedDescription ?? "decode")
            }
            return nil
        }
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return [] }
        let count = CMBlockBufferGetDataLength(block) / MemoryLayout<Float>.size
        guard count > 0 else { return [] }
        var samples = [Float](repeating: 0, count: count)
        let status = samples.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * MemoryLayout<Float>.size,
                                       destination: raw.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else { throw AudioIOError.unreadable("CMBlockBuffer \(status)") }
        return samples
    }
}

/// AVAssetReader が指定形式への変換を開始できない場合も、同じ元ファイルと
/// サンプル境界を使い、Audio File Services で小分けにデコードする。
final class PCMReader: @unchecked Sendable {
    private enum Source {
        case asset(AssetPCMReader)
        case file(FilePCMReader)
    }
    private let source: Source

    init(url: URL, sampleRate: Double, startMs: Int = 0, endMs: Int? = nil) async throws {
        do {
            source = .asset(try await AssetPCMReader(url: url, sampleRate: sampleRate, startMs: startMs, endMs: endMs))
        } catch {
            try Task.checkCancellation()
            source = .file(try FilePCMReader(url: url, sampleRate: sampleRate, startMs: startMs, endMs: endMs))
        }
    }

    func read(appendingTo buffer: inout [Float]) async throws -> Bool {
        switch source {
        case .asset(let reader): return try await reader.read(appendingTo: &buffer)
        case .file(let reader):
            try Task.checkCancellation()
            return try await reader.read(appendingTo: &buffer)
        }
    }
}

/// 音声のシークやデコードで失敗した場合も、Audio File Services の OSStatus をアプリのエラーに変換する。
/// AVAudioFile.framePosition は同じ失敗で Objective-C の例外を投げることがある。
private final class FilePCMReader: @unchecked Sendable {
    private let file: ExtAudioFileRef
    private let end: Int64
    private var position: Int64
    private let converter: AVAudioConverter
    private let input: AVAudioPCMBuffer
    private let output: AVAudioPCMBuffer
    private let queue = DispatchQueue(label: "AudioIO.FilePCMReader")
    private var readError: Error?

    init(url: URL, sampleRate: Double, startMs: Int, endMs: Int?) throws {
        var opened: ExtAudioFileRef?
        try Self.check(ExtAudioFileOpenURL(url as CFURL, &opened), "ファイルを開く")
        guard let opened else { throw AudioIOError.unreadable("音声ファイルを開けません") }
        var keepOpen = false
        defer { if !keepOpen { ExtAudioFileDispose(opened) } }

        var source = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout.size(ofValue: source))
        try Self.check(ExtAudioFileGetProperty(opened, kExtAudioFileProperty_FileDataFormat, &size, &source),
                       "音声形式を取得")
        var length: Int64 = 0
        var lengthSize = UInt32(MemoryLayout.size(ofValue: length))
        try Self.check(ExtAudioFileGetProperty(opened, kExtAudioFileProperty_FileLengthFrames, &lengthSize, &length),
                       "音声の長さを取得")

        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: source.mSampleRate,
                                         channels: source.mChannelsPerFrame, interleaved: true),
              let target = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let converter = AVAudioConverter(from: format, to: target),
              let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 4096) else {
            throw AudioIOError.unreadable("音声をモノラルに変換できません")
        }
        var client = format.streamDescription.pointee
        try Self.check(ExtAudioFileSetProperty(opened, kExtAudioFileProperty_ClientDataFormat, size, &client),
                       "PCM形式を設定")

        let start = min(length, Int64((Double(max(0, startMs)) * source.mSampleRate / 1000).rounded()))
        let end = min(length, endMs.map { Int64((Double($0) * source.mSampleRate / 1000).rounded()) } ?? length)
        if start < end && start > 0 {
            try Self.check(ExtAudioFileSeek(opened, start), "指定した位置に移動")
        }
        self.file = opened
        self.position = start
        self.end = end
        self.converter = converter
        self.input = input
        self.output = output
        keepOpen = true
    }

    deinit { ExtAudioFileDispose(file) }

    func read(appendingTo samples: inout [Float]) async throws -> Bool {
        try Task.checkCancellation()
        let next: (samples: [Float], more: Bool) = try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try self.convertNext() })
            }
        }
        samples.append(contentsOf: next.samples)
        return next.more
    }

    private func convertNext() throws -> (samples: [Float], more: Bool) {
        output.frameLength = 0
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { count, state in
            let remaining = self.end - self.position
            guard remaining > 0, self.readError == nil else {
                state.pointee = .endOfStream
                return nil
            }
            var frames = AVAudioFrameCount(min(Int64(count), remaining, Int64(self.input.frameCapacity)))
            self.input.frameLength = frames
            let result = ExtAudioFileRead(self.file, &frames, self.input.mutableAudioBufferList)
            guard result == noErr else {
                self.readError = AudioIOError.unreadable("音声をデコード（\(result)）")
                state.pointee = .endOfStream
                return nil
            }
            self.position += Int64(frames)
            self.input.frameLength = frames
            state.pointee = frames > 0 ? .haveData : .endOfStream
            return frames > 0 ? self.input : nil
        }
        if let readError { throw readError }
        if let error { throw error }
        if status == .error { throw AudioIOError.unreadable("PCM変換に失敗しました") }
        let converted = output.floatChannelData.map {
            Array(UnsafeBufferPointer(start: $0.pointee, count: Int(output.frameLength)))
        } ?? []
        return (converted, status != .endOfStream)
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == noErr else { throw AudioIOError.unreadable("\(operation)（\(status)）") }
    }
}
