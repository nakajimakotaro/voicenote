import AVFoundation
import Domain
import MediaPlayer
import Observation

/// UIは元音声の絶対時間を使い、プレイヤーとOSは編集後の相対時間を使う。
@MainActor @Observable
final class PlayerModel {
    static let rates: [Float] = [1, 1.25, 1.5, 2]
    private(set) var isPlaying = false
    private(set) var positionMs = 0
    private(set) var hasPosition = false
    private(set) var errorMessage: String?
    var rate: Float = 1 {
        didSet {
            syncPosition()
            player?.currentItem?.audioTimePitchAlgorithm = rate <= 2 ? .timeDomain : .varispeed
            if isPlaying && !waitingForInitialSeek { player?.playImmediately(atRate: rate) }
            updateNowPlaying()
        }
    }

    private var player: AVPlayer?
    private var url: URL?
    private var title = ""
    private var blockID: UUID?
    private var scope = TimeRange(startMs: 0, endMs: 0)
    private(set) var cuts: [TimeRange] = []
    private var preparation: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    private var resumeAfterScrub: Bool?
    private var seekGeneration = 0
    private var seeking = false
    private var waitingForInitialSeek = false
    private var previewEnd: Int?

    var duration: Int { editedDurationMs(block: scope, cuts: cuts) }
    var elapsed: Int { toEditedMs(positionMs, cuts: cuts) - scope.startMs }

    func load(url: URL, title: String, scope: TimeRange, blockID: UUID? = nil) {
        self.title = title
        if self.url != url || self.scope != scope || self.blockID != blockID {
            let sameTarget = self.url == url && self.blockID == blockID
            stop()
            let previousPosition = positionMs
            self.url = url
            self.scope = scope
            self.blockID = blockID
            cuts = []
            player = nil
            positionMs = sameTarget ? min(max(previousPosition, scope.startMs), scope.endMs) : scope.startMs
            hasPosition = true
        }
        updateNowPlaying()
    }

    func setCuts(_ ranges: [TimeRange]) {
        let normalized = normalizeCuts(block: scope, cuts: ranges)
        guard normalized != cuts else { return }
        let resume = isPlaying
        pause()
        cuts = normalized
        player = nil
        if resume { play(from: positionMs, until: previewEnd) }
        else { seek(to: positionMs) }
    }

    private func prepare() async throws -> AVPlayer {
        if let player { return player }
        guard let url else { throw CocoaError(.fileNoSuchFile) }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let ranges = keepRanges(block: scope, cuts: cuts)
        let end = try await asset.load(.duration)
        let composition = AVMutableComposition()
        guard let source = try await asset.loadTracks(withMediaType: .audio).first,
              let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw CocoaError(.fileReadCorruptFile) }
        for (index, range) in ranges.enumerated() {
            if index.isMultiple(of: 64) { await Task.yield() }
            try Task.checkCancellation()
            let interval = CMTimeRange(start: time(range.startMs), end: CMTimeMinimum(time(range.endMs), end))
            if interval.duration > .zero {
                try track.insertTimeRange(interval, of: source, at: composition.duration)
            }
        }
        try Task.checkCancellation()
        guard composition.duration > .zero else { throw CocoaError(.fileReadCorruptFile) }
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio)
        try AVAudioSession.sharedInstance().setActive(true)
        let item = AVPlayerItem(asset: composition)
        item.audioTimePitchAlgorithm = rate <= 2 ? .timeDomain : .varispeed
        let player = AVPlayer(playerItem: item)
        self.player = player
        return player
    }

    private func time(_ ms: Int) -> CMTime { CMTime(value: Int64(ms), timescale: 1000) }

    func seekEdited(_ ms: Int) {
        seek(to: sourcePosition(forEditedMs: ms, block: scope, cuts: cuts))
    }

    func seek(to ms: Int) {
        let clamped = min(max(scope.startMs, ms), scope.endMs)
        positionMs = cut(containing: clamped, in: cuts)?.endMs ?? clamped
        hasPosition = true
        if let previewEnd, positionMs >= previewEnd {
            self.previewEnd = nil
            player?.currentItem?.forwardPlaybackEndTime = .invalid
        }
        seekGeneration += 1
        let generation = seekGeneration
        seeking = player != nil
        player?.seek(to: time(elapsed), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, self.seekGeneration == generation else { return }
                self.seeking = false
                if self.waitingForInitialSeek {
                    self.waitingForInitialSeek = false
                    guard self.isPlaying, let player = self.player else { return }
                    guard finished else {
                        self.errorMessage = "指定した再生位置へ移動できませんでした"
                        self.pause()
                        return
                    }
                    player.playImmediately(atRate: self.rate)
                    self.startTicker()
                } else if finished {
                    self.syncPosition()
                }
                self.updateNowPlaying()
            }
        }
        updateNowPlaying()
    }

    func play(from ms: Int, until: Int? = nil) {
        guard duration > 0 else {
            pause()
            errorMessage = "再生できる音声範囲がありません"
            return
        }
        pause()
        previewEnd = until
        seek(to: ms)
        if let until, positionMs >= until { return }
        isPlaying = true
        preparation = Task {
            do {
                let player = try await prepare()
                try Task.checkCancellation()
                player.currentItem?.forwardPlaybackEndTime = previewEnd.map { time(toEditedMs($0, cuts: cuts) - scope.startMs) } ?? .invalid
                RemoteControl.shared.attach(self)
                errorMessage = nil
                waitingForInitialSeek = true
                seek(to: positionMs)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                isPlaying = false
                updateNowPlaying()
                errorMessage = "音声を再生できませんでした：\(error.localizedDescription)"
            }
        }
    }

    func resume() { play(from: elapsed >= duration ? scope.startMs : positionMs, until: previewEnd) }
    func toggle() { isPlaying ? pause() : resume() }

    func pause() {
        preparation?.cancel()
        preparation = nil
        waitingForInitialSeek = false
        player?.pause()
        syncPosition()
        isPlaying = false
        ticker?.cancel()
        ticker = nil
        updateNowPlaying()
    }

    func scrubEdited(to ms: Int, ended: Bool) {
        scrub(to: sourcePosition(forEditedMs: ms, block: scope, cuts: cuts), ended: ended)
    }

    func scrub(to ms: Int, ended: Bool) {
        if resumeAfterScrub == nil {
            resumeAfterScrub = isPlaying
            pause()
        }
        seek(to: ms)
        if ended { cancelScrub() }
    }

    func cancelScrub() {
        let resume = resumeAfterScrub == true
        resumeAfterScrub = nil
        if resume { play(from: positionMs, until: previewEnd) }
    }

    func stop() {
        pause()
        previewEnd = nil
        resumeAfterScrub = nil
        RemoteControl.shared.detach(self)
    }

    private func syncPosition() {
        guard !seeking, let seconds = player?.currentTime().seconds, seconds.isFinite else { return }
        positionMs = sourcePosition(forEditedMs: Int((seconds * 1000).rounded()), block: scope, cuts: cuts)
    }

    func splitPosition() -> Int { syncPosition(); return positionMs }

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            var lastRate: Float?
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                guard let self, let player = self.player else { return }
                self.syncPosition()
                if let error = player.currentItem?.error {
                    self.errorMessage = error.localizedDescription
                    self.pause()
                    return
                }
                if player.rate != lastRate {
                    self.updateNowPlaying()
                    lastRate = player.rate
                }
                if player.timeControlStatus == .paused && !self.seeking {
                    self.pause()
                    self.previewEnd = nil
                    return
                }
            }
        }
    }

    private func updateNowPlaying() {
        guard RemoteControl.shared.isAttached(self) else { return }
        RemoteControl.shared.setNowPlaying([
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyPlaybackDuration: Double(duration) / 1000,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: Double(elapsed) / 1000,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying && !waitingForInitialSeek ? Double(player?.rate ?? 0) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(rate)
        ])
    }
}

/// ロック画面・コントロールセンター・イヤホンからの操作を、最後に再生した PlayerModel に渡す。
/// 画面ごとに PlayerModel があるので、操作先は1つに絞る
@MainActor
private final class RemoteControl {
    static let shared = RemoteControl()
    static let skipSeconds = 10

    private weak var owner: PlayerModel?
    private var targets: [(MPRemoteCommand, Any)] = []

    func isAttached(_ player: PlayerModel) -> Bool { owner === player }

    func attach(_ player: PlayerModel) {
        guard owner !== player else { return }
        owner?.pause()
        removeTargets()
        owner = player
        let center = MPRemoteCommandCenter.shared()
        let seek = center.changePlaybackPositionCommand
        seek.isEnabled = true
        let target = seek.addTarget { @Sendable [weak self, weak player] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent,
                  event.positionTime.isFinite else { return .commandFailed }
            let seconds = event.positionTime
            Task { @MainActor in
                guard let player, self?.isAttached(player) == true else { return }
                let milliseconds = min(Double(player.duration), max(0, seconds * 1000))
                player.seekEdited(Int(milliseconds.rounded()))
            }
            return .success
        }
        targets.append((seek, target))
        add(center.playCommand) { if !$0.isPlaying { $0.resume() } }
        add(center.pauseCommand) { if $0.isPlaying { $0.pause() } }
        add(center.togglePlayPauseCommand) { $0.toggle() }
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: Self.skipSeconds)]
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: Self.skipSeconds)]
        add(center.skipBackwardCommand) { $0.seekEdited($0.elapsed - Self.skipSeconds * 1000) }
        add(center.skipForwardCommand) { $0.seekEdited($0.elapsed + Self.skipSeconds * 1000) }
    }

    func detach(_ player: PlayerModel) {
        guard owner === player else { return }
        removeTargets()
        owner = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func setNowPlaying(_ info: [String: Any]) {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func add(_ command: MPRemoteCommand, _ action: @escaping @MainActor @Sendable (PlayerModel) -> Void) {
        command.isEnabled = true
        // 呼ばれるスレッドは決まっていないので、メインに移してから触る
        let owner = owner
        let target = command.addTarget { @Sendable [weak self, weak owner] _ in
            Task { @MainActor in
                guard let owner, self?.isAttached(owner) == true else { return }
                action(owner)
            }
            return .success
        }
        targets.append((command, target))
    }

    private func removeTargets() {
        for (command, target) in targets {
            command.removeTarget(target)
            command.isEnabled = false
        }
        targets = []
    }
}
