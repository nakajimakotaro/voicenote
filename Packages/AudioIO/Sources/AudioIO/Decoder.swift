import AVFoundation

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
            return try reader.read(appendingTo: &buffer)
        }
    }
}

private final class FilePCMReader: @unchecked Sendable {
    let file: AVAudioFile
    let end: AVAudioFramePosition
    let converter: AVAudioConverter
    let output: AVAudioPCMBuffer
    private var readError: Error?

    init(url: URL, sampleRate: Double, startMs: Int, endMs: Int?) throws {
        let file = try AVAudioFile(forReading: url)
        let input = file.processingFormat
        guard let target = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let converter = AVAudioConverter(from: input, to: target),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: 4096) else {
            throw AudioIOError.unreadable("音声をモノラルに変換できません")
        }
        self.file = file
        self.converter = converter
        self.output = output
        file.framePosition = min(file.length, Int64((Double(startMs) * input.sampleRate / 1000).rounded()))
        end = min(file.length, endMs.map { Int64((Double($0) * input.sampleRate / 1000).rounded()) } ?? file.length)
    }

    func read(appendingTo samples: inout [Float]) throws -> Bool {
        output.frameLength = 0
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { count, state in
            let remaining = self.end - self.file.framePosition
            guard remaining > 0 else { state.pointee = .endOfStream; return nil }
            let frames = AVAudioFrameCount(min(Int64(count), remaining, 8192))
            guard let input = AVAudioPCMBuffer(pcmFormat: self.file.processingFormat, frameCapacity: frames) else {
                self.readError = AudioIOError.unreadable("音声バッファを作成できません")
                state.pointee = .endOfStream
                return nil
            }
            do { try self.file.read(into: input, frameCount: frames) }
            catch { self.readError = error }
            state.pointee = input.frameLength > 0 ? .haveData : .endOfStream
            return input.frameLength > 0 ? input : nil
        }
        if let readError { throw readError }
        if let error { throw error }
        if let channel = output.floatChannelData?.pointee, output.frameLength > 0 {
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
        }
        return status != .endOfStream && output.frameLength > 0
    }
}
