import Domain
import SwiftData
import SwiftUI
import UIKit

/// エディタ（ブロック詳細）。上に波形、下にセグメントごとのテキストを並べ、再生と連動させる。
/// カット、取り消し / やり直し、テキストの修正、タイトルとメモ、倍速を扱う
struct EditorView: View {
    @Environment(\.modelContext) private var context
    @Environment(TranscriptionService.self) private var transcription
    let block: Block
    @State private var selected: UUID?
    @State private var persistence = EditPersistence.shared
    @State private var recording: Recording?
    @State private var groupID: UUID
    @State private var player = PlayerModel()
    @State private var splitError: String?
    @State private var draft: Int?
    @State private var adjusting: BlockEdge?
    init(block: Block) {
        self.block = block
        _recording = State(initialValue: block.recording)
        _groupID = State(initialValue: block.editGroup ?? block.id)
    }

    var body: some View {
        if let recording,
           let current = recording.blocks.first(where: { $0.id == (selected ?? block.id) }) {
            let siblings = BlockService.sorted(recording).filter { ($0.editGroup ?? $0.id) == groupID }
            let service = BlockService(context: context, transcribing: transcription.runningId == recording.id)
            VStack(spacing: 4) {
                if siblings.count > 1 {
                    Picker("編集するブロック", selection: Binding(get: { current.id }, set: { selected = $0 })) {
                        ForEach(siblings) { part in
                            Text("\(BlockService.displayTitle(part))（\(Format.duration(ms: part.startMs))〜）").tag(part.id)
                        }
                    }.pickerStyle(.menu)
                }
                DisclosureGroup("ブロックの範囲を調整") {
                    edgeSlider(.start, block: current, service: service)
                    edgeSlider(.end, block: current, service: service)
                }.padding(.horizontal).disabled(!service.canEditRange)
                if let split = service.lastSplit(in: siblings) {
                    Button("分割を取り消す") {
                        if service.undoSplit(head: split.head, tail: split.tail) {
                            selected = split.head.id
                            groupID = split.head.editGroup ?? split.head.id
                        } else {
                            splitError = "分割後の範囲に別のブロックがあるか、削除状態が異なります。範囲や削除状態を確認してください。"
                        }
                    }.disabled(!service.canEditRange)
                }
                BlockEditorDetail(block: current, player: player, onSplit: { ms in
                    if let tail = service.split(current, at: ms) {
                        selected = tail.id
                        groupID = tail.editGroup ?? tail.id
                    }
                }, canSplit: service.canEditRange)
                .id(EditorScope(id: current.id, range: current.range))
            }
            .onDisappear { player.stop() }
            .alert("分割を取り消せませんでした", isPresented: Binding(get: { splitError != nil },
                                                                 set: { if !$0 { splitError = nil } })) {
                Button("閉じる") { splitError = nil }
            } message: { Text(splitError ?? "") }
            .alert("編集内容の保存", isPresented: Binding(get: { persistence.errorMessage != nil },
                                                       set: { if !$0 { persistence.errorMessage = nil } })) {
                Button("閉じる") { persistence.errorMessage = nil }
            } message: { Text(persistence.errorMessage ?? "") }
        }
    }

    private func edgeSlider(_ edge: BlockEdge, block: Block, service: BlockService) -> some View {
        let limits = service.limits(block, edge: edge)
        let lo = max(limits.lowerBound, block.originalStart ?? block.startMs)
        let hi = min(limits.upperBound, block.originalEnd ?? block.endMs)
        let value = edge == .start ? block.startMs : block.endMs
        let shown = adjusting == edge ? draft ?? value : value
        return HStack {
            Text(edge == .start ? "開始" : "終了")
            Slider(value: Binding(get: { Double(shown) }, set: { draft = Int($0.rounded()); adjusting = edge }),
                   in: Double(lo)...Double(max(lo + 1, hi)), onEditingChanged: { editing in
                if !editing, adjusting == edge, let draft {
                    service.moveEdge(block, edge, to: min(max(draft, lo), hi))
                    self.draft = nil
                    adjusting = nil
                }
            }).disabled(hi <= lo)
            Text(Format.duration(ms: shown)).monospacedDigit()
        }
    }
}

private struct EditorScope: Hashable {
    let id: UUID
    let range: TimeRange
}

private struct BlockEditorDetail: View {
    let onSplit: (Int) -> Void
    let canSplit: Bool
    @Environment(\.modelContext) private var modelContext
    let block: Block
    /// 文字起こしは別のコンテキストで保存されるので、関連ではなく@Queryで購読する
    @Query private var storedSegments: [Segment]
    private var segments: [Segment] {
        let valid = Set(block.validSegments(storedSegments).map(\.id))
        return storedSegments.filter { block.range.intersection($0.range) == $0.range &&
            (valid.contains($0.id) || visibility(of: $0.range, cuts: block.effectiveCuts) == .hidden) }
    }
    @State private var model: EditorModel
    let player: PlayerModel
    @State private var editingSegment: Segment?
    @State private var showingInfo = false
    @State private var showingExport = false
    @State private var clipPhase: ClipPhase = .idle
    @State private var clipTask: Task<Void, Never>?
    @State private var clipJobId: UUID?
    @State private var shareFiles: [URL]?

    private enum ClipPhase {
        case idle
        case working(Double)
        case failed(String)
    }

    init(block: Block, player: PlayerModel, onSplit: @escaping (Int) -> Void, canSplit: Bool) {
        self.player = player
        self.onSplit = onSplit
        self.canSplit = canSplit
        self.block = block
        let id = block.id
        _storedSegments = Query(filter: #Predicate<Segment> { segment in
            if let block = segment.block { return block.id == id } else { return false }
        }, sort: \.startMs)
        _model = State(initialValue: EditorModel(block: block.range))
    }

    private var service: EditorService { EditorService(context: modelContext) }

    var body: some View {
        let cuts = block.effectiveCuts
        VStack(spacing: 0) {
            waveform(cuts)
            Divider()
            segmentList(cuts)
        }
        .navigationTitle(BlockService.displayTitle(block))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .safeAreaInset(edge: .bottom) { bottomPanel(cuts) }
        .background {
            PlaybackFollower(player: player, model: model, ranges: segments.map(\.range), ids: segments.map(\.id))
        }
        .task { await load(cuts) }
        .onChange(of: block.title) {
            if let recording = block.recording {
                player.load(url: FileLayout.source(recording.id, fileName: recording.sourceFileName),
                            title: BlockService.displayTitle(block), scope: block.range, blockID: block.id)
            }
        }
        .onChange(of: cuts) { player.setCuts($1) }
        .onChange(of: model.selection) {
            if case .failed = clipPhase { clipPhase = .idle }
        }
        .onDisappear { cancelClipShare() }
        .sheet(item: $editingSegment) { segment in
            let hidden = visibility(of: segment.range, cuts: cuts) == .hidden
            SegmentTextSheet(segment: segment, onPlay: hidden ? nil : { play(segment.range) }) { text in
                model.record(service.setText(text, of: segment))
            }
        }
        .sheet(isPresented: $showingInfo) {
            BlockInfoSheet(block: block)
        }
        .sheet(isPresented: $showingExport) {
            if let recording = block.recording {
                ExportView(recording: recording, blockIds: [block.id])
            }
        }
    }

    private func load(_ cuts: [TimeRange]) async {
        guard let recording = block.recording else { return }
        player.load(url: FileLayout.source(recording.id, fileName: recording.sourceFileName), title: BlockService.displayTitle(block), scope: block.range, blockID: block.id)
        player.setCuts(cuts)
        if !block.range.contains(player.positionMs) { player.seek(to: block.startMs) }
        await model.loadPeaks(recordingId: recording.id)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button("取り消す", systemImage: "arrow.uturn.backward") { model.undo(service) }
                .disabled(!canSplit || !model.history.canUndo)
            Button("やり直す", systemImage: "arrow.uturn.forward") { model.redo(service) }
                .disabled(!canSplit || !model.history.canRedo)
            Button("タイトルとメモ", systemImage: "square.and.pencil") { showingInfo = true }
            Button("書き出し", systemImage: "square.and.arrow.up") {
                player.pause()
                cancelClipShare()
                showingExport = true
            }
        }
    }

    // MARK: - 波形

    private func waveform(_ cuts: [TimeRange]) -> some View {
        VStack(spacing: 8) {
            WaveformView(
                peaks: model.peaks,
                peaksStartMs: model.peaksStartMs,
                blockRange: block.range,
                viewRange: model.viewRange,
                cuts: cuts,
                selection: model.selection?.range,
                boundaries: segments.dropFirst().map(\.startMs),
                player: player,
                onTap: { tapWaveform(at: $0, cuts: cuts) },
                onPan: { model.pan(from: $0, to: $1, ended: $2) },
                onDragEdge: { model.dragEdge($0, deltaFraction: $1, ended: $2) },
                onCancelEdgeDrag: { model.cancelEdgeDrag() },
                onMagnify: { model.magnify(by: $0, ended: $1) }
            )
            .frame(height: 110)
            HStack {
                Button {
                    if isClipRangeSelected {
                        model.selection = nil
                    } else {
                        model.beginRangeSelection()
                    }
                } label: {
                    Label(isClipRangeSelected ? "範囲選択を解除" : "切り抜き範囲を選ぶ", systemImage: "selection.pin.in.out")
                }
                Spacer()
                if model.isZoomed {
                    Button("全体を表示", systemImage: "arrow.down.right.and.arrow.up.left") { model.showWholeBlock() }
                }
            }
            .font(.subheadline)
            .controlSize(.small)
            .buttonStyle(.bordered)
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    private var isClipRangeSelected: Bool {
        if case .range = model.selection { return true }
        return false
    }

    /// タップした位置から再生する。選択中でなくカットの上なら、そのカットを選ぶ
    private func tapWaveform(at fraction: CGFloat, cuts: [TimeRange]) {
        let ms = model.ms(atFraction: fraction)
        if model.selection == nil {
            model.selection = cut(containing: ms, in: cuts).map { .range($0) }
        }
        player.play(from: ms, until: block.endMs)
    }

    // MARK: - テキスト

    private func segmentList(_ cuts: [TimeRange]) -> some View {
        ScrollViewReader { proxy in
            List {
                if segments.isEmpty {
                    Text("まだ文字起こししていません。波形でカットはできます")
                        .foregroundStyle(.secondary)
                }
                ForEach(segments) { segment in
                    let vis = visibility(of: segment.range, cuts: cuts)
                    SegmentEditRow(segment: segment, visibility: vis, timeLabel: timeLabel(segment, vis, cuts))
                        .id(segment.id)
                        .contentShape(Rectangle())
                        .onTapGesture { selectSegment(segment) }
                        .listRowBackground(rowBackground(segment))
                        .swipeActions(edge: .trailing) {
                            if vis == .hidden, block.cuts.contains(where: { $0.range.overlaps(segment.range) }) {
                                Button("戻す", systemImage: "arrow.uturn.backward") { removeCut(segment.range) }
                                    .tint(.blue)
                            } else if vis != .hidden {
                                Button("カット", systemImage: "scissors") { addCut(segment.range) }
                                    .tint(.gray)
                            }
                        }
                        .swipeActions(edge: .leading) {
                            if segment.state == .done {
                                Button("修正", systemImage: "pencil") { editingSegment = segment }
                                    .tint(.orange)
                            }
                        }
                }
            }
            .listStyle(.plain)
            .onChange(of: model.currentSegmentId) { _, id in
                guard player.isPlaying, let id else { return }
                withAnimation { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    /// カット後の時刻（ブロックの先頭から）。txtとmp3の時刻と揃う
    private func timeLabel(_ segment: Segment, _ vis: CutVisibility, _ cuts: [TimeRange]) -> String? {
        let start: Int
        switch vis {
        case .full: start = segment.startMs
        case .partial(let kept): start = kept
        case .hidden: return nil
        }
        return Format.duration(ms: toEditedMs(start, cuts: cuts) - block.startMs)
    }

    private func rowBackground(_ segment: Segment) -> Color? {
        if case .segment(segment.id, _) = model.selection { return .accentColor.opacity(0.18) }
        if segment.id == model.currentSegmentId { return .yellow.opacity(0.18) }
        return nil
    }

    /// 行をタップしたら選んで、その位置から再生する
    private func selectSegment(_ segment: Segment) {
        model.selection = .segment(segment.id, segment.range)
        player.play(from: segment.startMs, until: block.endMs)
    }

    private func play(_ range: TimeRange) {
        player.play(from: range.startMs, until: range.endMs)
    }

    private func addCut(_ range: TimeRange) {
        guard canSplit else { return }
        model.record(service.addCut(range, to: block))
    }

    private func removeCut(_ range: TimeRange) {
        guard canSplit else { return }
        model.record(service.removeCut(range, from: block))
    }

    // MARK: - 下部パネル

    private var isClipping: Bool {
        if case .working = clipPhase { true } else { false }
    }

    private func bottomPanel(_ cuts: [TimeRange]) -> some View {
        VStack(spacing: 10) {
            if let selection = model.selection {
                selectionBar(selection, cuts: cuts)
                Divider()
            }
            if case .working(let progress) = clipPhase {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: progress)
                        Text("切り抜きを作成中… \(Int((progress * 100).rounded()))%")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Button("中止", role: .destructive) { cancelClipShare() }
                        .font(.subheadline)
                }
                Divider()
            } else if case .failed(let message) = clipPhase {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button("再生位置で分割", systemImage: "scissors") {
                let ms = player.splitPosition()
                player.pause()
                onSplit(ms)
            }.disabled(!canSplit || splitRange(block.range, at: player.positionMs, minLengthMs: BlockService.minSplitLengthMs) == nil)
            EditorPlayerBar(player: player, block: block.range, cuts: cuts)
            if let error = player.errorMessage {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
        .background(.bar)
        .background(ShareSheetPresenter(items: $shareFiles))
    }

    private func selectionBar(_ selection: EditorModel.Selection, cuts: [TimeRange]) -> some View {
        let range = selection.range
        let segment: Segment? = if case .segment(let id, _) = selection { segments.first { $0.id == id } } else { nil }
        let fullyCut = visibility(of: range, cuts: cuts) == .hidden
        let touchesLocalCut = block.cuts.contains { $0.range.overlaps(range) }
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(segment == nil ? "選択した範囲" : "選択した行")
                        .font(.subheadline.bold())
                    Text("\(Self.preciseTime(range.startMs - block.startMs))〜\(Self.preciseTime(range.endMs - block.startMs))（\(Self.lengthLabel(range.durationMs))）")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("選択を解除", systemImage: "xmark.circle.fill") { model.selection = nil }
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 4) {
                action("試聴", "play.circle", disabled: fullyCut) { play(range) }
                action("カット", "scissors", disabled: fullyCut || !canSplit) { addCut(range) }
                action("カットを戻す", "arrow.uturn.backward.circle", disabled: !touchesLocalCut || !canSplit) { removeCut(range) }
                action("切り抜き共有", "square.and.arrow.up", disabled: fullyCut || isClipping) {
                    startClipShare(range, cuts: cuts)
                }
                if let segment {
                    action("テキスト修正", "pencil", disabled: segment.state != .done) { editingSegment = segment }
                }
            }
        }
    }

    private func startClipShare(_ range: TimeRange, cuts: [TimeRange]) {
        guard !isClipping, let recording = block.recording else { return }
        player.pause()
        let jobId = UUID()
        clipJobId = jobId
        clipPhase = .working(0)
        let service = ExportService(context: modelContext)
        let mp3Kbps = AppSettings.current(in: modelContext).mp3Kbps
        IdleTimer.set(.export, active: true)
        clipTask = Task {
            defer {
                if clipJobId == jobId {
                    IdleTimer.set(.export, active: false)
                    clipTask = nil
                    clipJobId = nil
                }
            }
            do {
                let file = try await service.exportClip(
                    recording: recording,
                    block: block,
                    range: range,
                    cuts: cuts,
                    mp3Kbps: mp3Kbps
                ) { progress in
                    if clipJobId == jobId, case .working = clipPhase {
                        clipPhase = .working(progress)
                    }
                }
                try Task.checkCancellation()
                guard clipJobId == jobId else { return }
                clipPhase = .idle
                shareFiles = [file]
            } catch is CancellationError {
                if clipJobId == jobId { clipPhase = .idle }
            } catch {
                if clipJobId == jobId {
                    clipPhase = .failed("切り抜きを書き出せませんでした：\(error.localizedDescription)")
                }
            }
        }
    }

    private func cancelClipShare() {
        clipTask?.cancel()
        clipTask = nil
        clipJobId = nil
        IdleTimer.set(.export, active: false)
        if case .working = clipPhase {
            clipPhase = .idle
        }
    }

    /// 12400 → "0:12.4"、3725300 → "1:02:05.3"
    private static func preciseTime(_ ms: Int) -> String {
        let clamped = max(0, ms)
        let tenths = (clamped / 100) % 10
        return "\(Format.duration(ms: clamped)).\(tenths)"
    }

    /// 8400 → "8.4秒"、95000 → "1:35"
    private static func lengthLabel(_ ms: Int) -> String {
        ms < 60_000
            ? (Double(ms) / 1000).formatted(.number.precision(.fractionLength(1))) + "秒"
            : Format.duration(ms: ms)
    }

    private func action(_ title: String, _ icon: String, disabled: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.title3)
                Text(title)
                    .font(.caption2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(minWidth: 58)
            .padding(.vertical, 4)
        }
        .buttonStyle(.borderless)
        .disabled(disabled)
    }
}

/// 再生位置を見て、ハイライトするセグメントと波形の表示範囲を更新する。
/// 位置を読むのはこのビューだけなので、再生中にエディタ全体が描き直されない
private struct PlaybackFollower: View {
    let player: PlayerModel
    let model: EditorModel
    let ranges: [TimeRange]
    let ids: [UUID]

    var body: some View {
        Color.clear.onChange(of: player.positionMs, initial: true) { _, ms in
            model.follow(ms, isPlaying: player.isPlaying, segments: ranges, ids: ids)
        }
    }
}

private struct SegmentEditRow: View {
    let segment: Segment
    let visibility: CutVisibility
    /// カット後の開始時刻。すべてカットされていればnil
    let timeLabel: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(timeLabel ?? "カット")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .leading)
            content
                .frame(maxWidth: .infinity, alignment: .leading)
            if segment.editedText != nil {
                Image(systemName: "pencil")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .accessibilityLabel("修正済み")
            }
            if case .partial = visibility {
                Image(systemName: "scissors")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("一部カット")
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var content: some View {
        switch segment.state {
        case .done:
            let text = segment.displayText
            Text(text.isEmpty ? "（発話なし）" : text)
                .strikethrough(visibility == .hidden)
                .foregroundStyle(text.isEmpty || visibility == .hidden ? .secondary : .primary)
        case .failed:
            Text("文字起こしに失敗しました").foregroundStyle(.red)
        case .sending:
            Text("送信中…").foregroundStyle(.secondary)
        case .pending:
            Text("未送信").foregroundStyle(.secondary)
        }
    }
}

/// 再生操作、カット後の位置と長さ、倍速、カットを飛ばすかどうか
private struct EditorPlayerBar: View {
    @Bindable var player: PlayerModel
    let block: TimeRange
    let cuts: [TimeRange]
    @GestureState private var seeking = false

    var body: some View {
        VStack(spacing: 8) {
            Slider(value: Binding(get: { Double(player.elapsed) }, set: { player.seekEdited(Int($0.rounded())) }),
                   in: 0...Double(max(1, player.duration)))
                .disabled(player.duration == 0)
                .overlay {
                    GeometryReader { geometry in
                        Color.clear.contentShape(Rectangle())
                            .gesture(DragGesture(minimumDistance: 0)
                                .updating($seeking) { _, state, _ in state = true }
                                .onChanged { move in seekBar(at: move.location.x, width: geometry.size.width, ended: false) }
                                .onEnded { move in seekBar(at: move.location.x, width: geometry.size.width, ended: true) }
                            )
                            .accessibilityHidden(true)
                    }
                }
                .onChange(of: seeking) { wasSeeking, isSeeking in
                    if wasSeeking && !isSeeking { player.cancelScrub() }
                }
                .accessibilityLabel("ブロック内の再生位置")
            HStack(spacing: 12) {
                Button("30秒戻る", systemImage: "gobackward.30") { seek(by: -30_000) }
                Button("10秒戻る", systemImage: "gobackward.10") { seek(by: -10_000) }
                Button("5秒戻る", systemImage: "gobackward.5") { seek(by: -5_000) }
                Button(player.isPlaying ? "一時停止" : "再生", systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
                    toggle()
                }
                .font(.title2)
                Button("5秒進む", systemImage: "goforward.5") { seek(by: 5_000) }
                Button("10秒進む", systemImage: "goforward.10") { seek(by: 10_000) }
                Button("30秒進む", systemImage: "goforward.30") { seek(by: 30_000) }
            }
            .labelStyle(.iconOnly)
            HStack {
                Text("\(Format.duration(ms: edited(player.positionMs))) / \(Format.duration(ms: edited(block.endMs)))")
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .labelStyle(.iconOnly)
            HStack {
                Picker("再生速度", selection: $player.rate) {
                    ForEach(PlayerModel.rates + [3, 4], id: \.self) { rate in
                        Text(rate.formatted(.number.precision(.fractionLength(1 ... 2))) + "倍").tag(rate)
                    }
                }
                .pickerStyle(.menu)
                Spacer()
            }
        }
    }

    /// ブロックの先頭からの、カット後の時刻
    private func edited(_ ms: Int) -> Int {
        toEditedMs(min(max(ms, block.startMs), block.endMs), cuts: cuts) - block.startMs
    }

    private func toggle() {
        if player.isPlaying {
            player.pause()
            return
        }
        let ms = player.positionMs
        let start = block.contains(ms) && ms < block.endMs - 100 ? ms : block.startMs
        player.play(from: start, until: block.endMs)
    }

    private func seekBar(at x: CGFloat, width: CGFloat, ended: Bool) {
        let fraction = min(1, max(0, x / max(1, width)))
        player.scrubEdited(to: Int((Double(fraction) * Double(player.duration)).rounded()), ended: ended)
    }

    private func seek(by delta: Int) {
        player.seekEdited(player.elapsed + delta)
    }
}

/// セグメントのテキストの修正。保存した時点で1つの操作として取り消せる
private struct SegmentTextSheet: View {
    @Environment(\.dismiss) private var dismiss
    let segment: Segment
    /// すべてカットされた行ではnil（再生してもカットを飛ばすので何も鳴らない）
    let onPlay: (() -> Void)?
    let onSave: (String) -> Void
    @State private var text: String

    init(segment: Segment, onPlay: (() -> Void)?, onSave: @escaping (String) -> Void) {
        self.segment = segment
        self.onPlay = onPlay
        self.onSave = onSave
        _text = State(initialValue: segment.displayText)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $text)
                        .frame(minHeight: 120)
                } footer: {
                    if text != segment.text {
                        Text("文字起こし結果：\(segment.text)")
                    }
                }
                Section {
                    if let onPlay {
                        Button("この部分を再生", systemImage: "play.circle", action: onPlay)
                    }
                    if text != segment.text {
                        Button("文字起こし結果に戻す", systemImage: "arrow.uturn.backward") { text = segment.text }
                    }
                }
            }
            .navigationTitle("テキストを修正")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(text)
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// ブロックのタイトルとメモ。取り消しの対象にはしない
private struct BlockInfoSheet: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Bindable var block: Block

    var body: some View {
        NavigationStack {
            Form {
                Section("タイトル") {
                    TextField("ブロックのタイトル", text: $block.title)
                }
                Section("メモ") {
                    TextEditor(text: $block.memo)
                        .frame(minHeight: 160)
                }
            }
            .navigationTitle("タイトルとメモ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完了") { block.manuallyEdited = true; dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .onDisappear { EditPersistence.shared.save(modelContext) }
    }
}

/// 指定されたファイルを共有シート（UIActivityViewController）で開き、閉じたら nil に戻す。
/// iPad / Mac Catalyst ではこのビューの上端中央を基準にポップオーバーを出す
private struct ShareSheetPresenter: UIViewControllerRepresentable {
    @Binding var items: [URL]?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> UIViewController {
        let vc = UIViewController()
        vc.view.backgroundColor = .clear
        vc.view.isUserInteractionEnabled = false
        return vc
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        guard let items, !items.isEmpty else { return }
        guard uiViewController.view.window != nil,
              !context.coordinator.isPresenting,
              uiViewController.presentedViewController == nil else { return }
        context.coordinator.isPresenting = true
        let coordinator = context.coordinator
        coordinator.onDismiss = { self.items = nil }
        let activity = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = activity.popoverPresentationController {
            popover.sourceView = uiViewController.view
            popover.sourceRect = CGRect(
                x: uiViewController.view.bounds.midX,
                y: uiViewController.view.bounds.minY,
                width: 1,
                height: 1
            )
        }
        activity.completionWithItemsHandler = { _, _, _, _ in
            Task { @MainActor in
                coordinator.isPresenting = false
                coordinator.onDismiss?()
                coordinator.onDismiss = nil
            }
        }
        uiViewController.present(activity, animated: true)
    }

    @MainActor
    final class Coordinator {
        var isPresenting = false
        var onDismiss: (() -> Void)?
    }
}
