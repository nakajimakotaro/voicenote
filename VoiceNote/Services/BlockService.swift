import Domain
import Foundation
import SwiftData

/// ブロックの作成と編集。判断はDomainの関数に任せ、ここはSwiftDataとの変換と保存だけを行う。
/// 手で操作したブロックは `manuallyEdited` にして、分割パラメータを変えても作り直さない。
/// 範囲外になったセグメントは表示・出力から外し、空いた部分は次の文字起こしで埋める。
@MainActor
struct BlockService {
    /// 分割や境界の調整で、これより短いブロックは作らない
    static let minLengthMs = 1_000
    static let minSplitLengthMs = 1

    let context: ModelContext
    /// この録音を文字起こし中。送信と同時にセグメントを消さないように、範囲を変えない
    var transcribing = false

    /// 開始時刻の順に並べたブロック
    static func sorted(_ recording: Recording) -> [Block] {
        recording.blocks.sorted { $0.startMs < $1.startMs }
    }

    /// タイトル。なければ先頭からの通し番号で「ブロック 3」
    static func displayTitle(_ block: Block) -> String {
        guard block.title.isEmpty else { return block.title }
        let number = block.recording.flatMap { sorted($0).firstIndex { $0.id == block.id } }
        return number.map { "ブロック \($0 + 1)" } ?? "ブロック"
    }

    /// 文字起こしを始めたブロックの範囲を変えるときの注意書き
    static let transcriptNote = "変更後の範囲に収まらない文字起こしは非表示になります。空いた部分は次の実行で送信します"

    /// 範囲を変えられるか。文字起こしの実行中は変えない
    var canEditRange: Bool { !transcribing }

    /// 作り直しても残すブロック。`keepManual` がfalseでも、文字起こしを始めたものは残す
    static func fixedDrafts(_ recording: Recording, keepManual: Bool = true) -> [BlockDraft] {
        recording.blocks
            .filter { (keepManual && $0.manuallyEdited) || !$0.segments.isEmpty || !$0.title.isEmpty || $0.deletedFrom != nil }
            .map { BlockDraft(range: $0.range, status: $0.status, manuallyEdited: true) }
    }

    /// 分割パラメータ。録音ごとに選んだ値がなければ設定の初期値
    static func params(_ recording: Recording, settings: AppSettings) -> (gapMs: Int, minBlockMs: Int) {
        (recording.blockGapMs ?? settings.gapMs, recording.blockMinMs ?? settings.minBlockMs)
    }

    /// 解析が終わってまだブロックがなければ作る
    func ensureBlocks(_ recording: Recording, regions: [TimeRange]) {
        guard recording.blocks.isEmpty else { return }
        let p = Self.params(recording, settings: AppSettings.current(in: context))
        let initialRegions = regions.isEmpty ? [recording.fullRange] : regions
        regenerate(recording, regions: initialRegions, gapMs: p.gapMs, minBlockMs: p.minBlockMs)
        if !recording.blocks.contains(where: { $0.status == .selected }),
           let longest = recording.blocks.max(by: { $0.range.durationMs < $1.range.durationMs }) {
            longest.status = .selected
            save()
        }
    }

    /// 分割パラメータでブロックを作り直す。手で操作したブロックは `keepManual` なら残す
    func regenerate(_ recording: Recording, regions: [TimeRange], gapMs: Int, minBlockMs: Int,
                    keepManual: Bool = true) {
        guard canEditRange else { return }
        recording.blockGapMs = gapMs
        recording.blockMinMs = minBlockMs
        let fixed = Self.fixedDrafts(recording, keepManual: keepManual)
        for block in recording.blocks where !fixed.contains(where: { $0.range == block.range }) {
            context.delete(block)
        }
        let drafts = buildBlocks(regions: regions, gapMs: gapMs, minBlockMs: minBlockMs, manual: fixed)
        for draft in drafts where !draft.manuallyEdited {
            let block = Block(startMs: draft.range.startMs, endMs: draft.range.endMs, status: draft.status == .candidate ? .selected : draft.status)
            context.insert(block)
            block.recording = recording
        }
        save()
    }

    func toggleDeletion(_ block: Block) {
        guard canEditRange else { return }
        if let prior = block.deletedFrom {
            block.deletedFrom = nil
            setStatus(block, BlockStatus(rawValue: prior) ?? .candidate)
        } else {
            block.deletedFrom = block.statusRaw
            setStatus(block, .excluded)
        }
    }

    func addBlock(_ recording: Recording, near ms: Int) -> Block? {
        guard canEditRange else { return nil }
        let gaps = uncoveredRanges(block: recording.fullRange, covered: recording.blocks.map(\.range))
        guard let gap = gaps.first(where: { $0.endMs > ms }) ?? gaps.first else { return nil }
        let start = gap.contains(ms) && gap.endMs - ms >= Self.minLengthMs ? ms : gap.startMs
        let block = Block(startMs: start, endMs: min(gap.endMs, start + 30_000), status: .selected, manuallyEdited: true)
        context.insert(block)
        block.recording = recording
        save()
        return block
    }

    func setStatus(_ block: Block, _ status: BlockStatus) {
        guard canEditRange else { return }
        block.status = status
        block.manuallyEdited = true
        save()
    }

    /// 隣り合う2つを1つにする。あいだの無音も含める。`first` を残して `second` を消す。
    /// セグメントとカットは残すほうに移す
    func merge(_ first: Block, _ second: Block) {
        guard canEditRange, first.deletedFrom == nil, second.deletedFrom == nil, first.id != second.id else { return }
        let (a, b) = first.startMs <= second.startMs ? (first, second) : (second, first)
        a.endMs = max(a.endMs, b.endMs)
        a.startMs = min(a.startMs, b.startMs)
        if a.status != .selected { a.status = b.status == .selected ? .selected : .candidate }
        a.title = [a.title, b.title].filter { !$0.isEmpty }.joined(separator: " / ")
        if a.originalStart != nil || b.originalStart != nil {
            a.originalStart = min(a.originalStart ?? a.startMs, b.originalStart ?? b.startMs)
            a.originalEnd = max(a.originalEnd ?? a.endMs, b.originalEnd ?? b.endMs)
        }
        a.memo = [a.memo, b.memo].filter { !$0.isEmpty }.joined(separator: "\n")
        a.manuallyEdited = true
        a.splitUndo = nil
        transferContents(from: b, to: a)
        context.delete(b)
        save()
    }

    /// `ms` の位置で2つに分ける。前半は元のブロック、後半は新しいブロックになる。
    /// 後半のセグメントとカットは新しいブロックへ移す。境界をまたぐ結果は取り消しに備えて残す。
    @discardableResult
    func split(_ block: Block, at ms: Int) -> Block? {
        guard canEditRange,
              let (head, tail) = splitRange(block.range, at: ms, minLengthMs: Self.minSplitLengthMs),
              let recording = block.recording else { return nil }
        let original = block.range
        let undo = BlockSplitUndo(
            headID: block.id,
            order: (recording.blocks.compactMap { $0.splitUndo?.order }.max() ?? 0) + 1,
            range: original, originalStart: block.originalStart, originalEnd: block.originalEnd,
            editGroup: block.editGroup
        )
        block.originalStart = block.originalStart ?? original.startMs
        block.originalEnd = block.originalEnd ?? original.endMs
        block.editGroup = block.editGroup ?? block.id
        block.endMs = head.endMs
        block.manuallyEdited = true
        let newBlock = Block(startMs: tail.startMs, endMs: tail.endMs, status: block.status, manuallyEdited: true)
        newBlock.title = block.title
        newBlock.splitUndo = undo
        newBlock.editGroup = block.editGroup
        newBlock.originalStart = block.originalStart
        newBlock.originalEnd = block.originalEnd
        newBlock.deletedFrom = block.deletedFrom
        context.insert(newBlock)
        newBlock.recording = recording
        for segment in Array(block.segments) {
            if segment.startMs >= tail.startMs {
                segment.block = newBlock
            }
        }
        for cut in Array(block.cuts) {
            if cut.startMs >= tail.startMs {
                cut.block = newBlock
            } else if cut.endMs > ms {
                // 分割位置をまたぐカットは両方に分ける
                let newCut = Cut(startMs: ms, endMs: cut.endMs)
                cut.endMs = ms
                context.insert(newCut)
                newCut.block = newBlock
            }
        }
        save()
        return newBlock
    }

    /// 最後に分割した組を優先する。別のブロックが空いた範囲を使っていれば、
    /// それを消したり重ねたりせずに、その組の取り消しを止める。
    func lastSplit(in siblings: [Block]) -> (head: Block, tail: Block)? {
        guard let tail = siblings.filter({ $0.splitUndo != nil }).max(by: {
            ($0.splitUndo?.order ?? 0) < ($1.splitUndo?.order ?? 0)
        }), let undo = tail.splitUndo,
           let head = siblings.first(where: { $0.id == undo.headID }) else { return nil }
        return (head, tail)
    }

    func undoSplit(head: Block, tail: Block) -> Bool {
        guard canEditRange, let undo = tail.splitUndo, undo.headID == head.id,
              let recording = head.recording, head.deletedFrom == tail.deletedFrom,
              !recording.blocks.contains(where: {
                  $0.id != head.id && $0.id != tail.id && $0.range.overlaps(undo.range)
              }) else { return false }
        head.startMs = undo.range.startMs
        head.endMs = undo.range.endMs
        head.originalStart = undo.originalStart
        head.originalEnd = undo.originalEnd
        head.editGroup = undo.editGroup
        transferContents(from: tail, to: head)
        context.delete(tail)
        save()
        return true
    }

    private func transferContents(from source: Block, to target: Block) {
        for segment in Array(source.segments) { segment.block = target }
        for cut in Array(source.cuts) { cut.block = target }
    }

    /// 端は隣のブロックを越えない。短いブロックも現在の長さから調整できる。
    func limits(_ block: Block, edge: BlockEdge) -> ClosedRange<Int> {
        guard let recording = block.recording else { return block.startMs...block.endMs }
        let blocks = Self.sorted(recording)
        guard let index = blocks.firstIndex(where: { $0.id == block.id }) else { return block.startMs...block.endMs }
        return boundaryLimits(of: index, edge: edge, in: blocks.map(\.range),
                              totalMs: recording.durationMs, minLengthMs: min(Self.minLengthMs, block.range.durationMs))
    }

    /// ドラッグを終えた境界を保存する。元の範囲は全体再生に反映するトリムの算出に使う。
    func moveEdge(_ block: Block, _ edge: BlockEdge, to ms: Int) {
        guard canEditRange else { return }
        let bounds = limits(block, edge: edge)
        let clamped = min(max(ms, bounds.lowerBound), bounds.upperBound)
        let before = block.range
        let current = edge == .start ? before.startMs : before.endMs
        guard current != clamped else { return }
        switch edge {
        case .start: if block.startMs != clamped { block.startMs = clamped }
        case .end: if block.endMs != clamped { block.endMs = clamped }
        }
        block.manuallyEdited = true
        block.originalStart = min(block.originalStart ?? before.startMs, before.startMs, block.startMs)
        block.originalEnd = max(block.originalEnd ?? before.endMs, before.endMs, block.endMs)
        save()
    }

    func save() {
        EditPersistence.shared.save(context)
    }
}
