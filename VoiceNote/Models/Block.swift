import Domain
import Foundation
import SwiftData

@Model
final class Block {
    @Attribute(.unique) var id: UUID
    var recording: Recording?
    var startMs: Int
    var endMs: Int
    var title: String
    var statusRaw: String
    var deletedFrom: String?
    var editGroup: UUID?
    var splitUndoData: Data?
    var splitUndo: BlockSplitUndo? {
        get { splitUndoData.flatMap { try? JSONDecoder().decode(BlockSplitUndo.self, from: $0) } }
        set { splitUndoData = newValue.flatMap { try? JSONEncoder().encode($0) } }
    }
    var originalStart: Int?
    var originalEnd: Int?
    var memo: String
    var manuallyEdited: Bool

    @Relationship(deleteRule: .cascade, inverse: \Segment.block)
    var segments: [Segment] = []

    @Relationship(deleteRule: .cascade, inverse: \Cut.block)
    var cuts: [Cut] = []

    var status: BlockStatus {
        get { BlockStatus(rawValue: statusRaw) ?? .candidate }
        set { statusRaw = newValue.rawValue }
    }

    var range: TimeRange { TimeRange(startMs: startMs, endMs: endMs) }

    init(id: UUID = UUID(), startMs: Int, endMs: Int, title: String = "", status: BlockStatus = .candidate,
         memo: String = "", manuallyEdited: Bool = false) {
        self.id = id
        self.startMs = startMs
        self.endMs = endMs
        self.title = title
        self.statusRaw = status.rawValue
        self.memo = memo
        self.manuallyEdited = manuallyEdited
    }
}

/// 後半ブロックに保存する分割前の境界。兄弟ブロックの編集画面を閉じても取り消せる。
struct BlockSplitUndo: Codable {
    let headID: UUID
    let order: Int
    let range: TimeRange
    let originalStart: Int?
    let originalEnd: Int?
    let editGroup: UUID?
}
