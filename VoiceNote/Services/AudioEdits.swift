import Domain
import Foundation

@MainActor extension Recording {
    var fullRange: TimeRange { TimeRange(startMs: 0, endMs: durationMs) }

    var bulkCuts: [TimeRange] {
        (outsideCuts ?? []) + (allBlockCuts ?? []) + (silenceCuts ?? [])
    }

    var playbackCuts: [TimeRange] {
        let local = blocks.flatMap { block in
            block.deletedFrom != nil ? [block.range] : EditorService.cutRanges(block)
        }
        let trimmed = blocks.compactMap { block -> TimeRange? in
            guard let start = block.originalStart, let end = block.originalEnd else { return nil }
            return TimeRange(startMs: start, endMs: end)
        }
        let occupied = blocks.map(\.range)
        let gaps = trimmedGaps(originals: trimmed, occupied: occupied, recording: fullRange)
        return normalizeCuts(block: fullRange, cuts: bulkCuts + local + gaps)
    }
}

@MainActor extension Block {
    var effectiveCuts: [TimeRange] {
        if deletedFrom != nil { return [range] }
        return normalizeCuts(block: range, cuts: EditorService.cutRanges(self) + (recording?.bulkCuts ?? []))
    }

    func validSegments(_ segments: [Segment]) -> [Segment] {
        let cuts = effectiveCuts
        let eligible = segments.filter { segment in
            range.intersection(segment.range) == segment.range && visibility(of: segment.range, cuts: cuts) == .full
        }.sorted {
            if $0.startMs != $1.startMs { return $0.startMs < $1.startMs }
            if $0.endMs != $1.endMs { return $0.endMs > $1.endMs }
            // 分割の取り消しで同じ範囲のセグメントが戻った場合は、保存済みの本文を優先する。
            if ($0.state == .done) != ($1.state == .done) { return $0.state == .done }
            if ($0.editedText != nil) != ($1.editedText != nil) { return $0.editedText != nil }
            return $0.id.uuidString < $1.id.uuidString
        }
        var result: [Segment] = []
        for segment in eligible where segment.startMs >= (result.last?.endMs ?? range.startMs) {
            result.append(segment)
        }
        return result
    }

    func missingAudio(covered: [TimeRange]) -> [TimeRange] {
        uncoveredRanges(block: range, covered: effectiveCuts + covered)
    }
}
