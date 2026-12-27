import Domain
import Foundation
import SwiftData

enum AnalysisState: String, Codable, CaseIterable {
    case pending
    case running
    case done
    case error
}

@Model
final class Recording {
    @Attribute(.unique) var id: UUID
    var name: String
    /// `recordings/{id}/` に置いた元ファイル名（例：source.m4a）
    var sourceFileName: String
    var durationMs: Int
    var createdAt: Date
    var analysisStateRaw: String
    /// 表示用。再開位置は checkpoint.json を正とする
    var analysisProgressMs: Int
    /// 解析に失敗したときの理由（画面表示用）
    var analysisErrorMessage: String?
    /// ブロック一覧で選んだ分割パラメータ。nilなら設定の初期値を使う
    var blockGapMs: Int?
    var blockMinMs: Int?
    var outsideCutsData: Data?
    var allBlockCutsData: Data?
    var silenceCutsData: Data?
    var needsSilenceChoice: Bool?
    var silenceDeletionRequested: Bool?

    var outsideCuts: [TimeRange]? {
        get { Self.decodeRanges(outsideCutsData) }
        set { outsideCutsData = Self.encodeRanges(newValue) }
    }

    var allBlockCuts: [TimeRange]? {
        get { Self.decodeRanges(allBlockCutsData) }
        set { allBlockCutsData = Self.encodeRanges(newValue) }
    }

    var silenceCuts: [TimeRange]? {
        get { Self.decodeRanges(silenceCutsData) }
        set { silenceCutsData = Self.encodeRanges(newValue) }
    }

    private static func decodeRanges(_ data: Data?) -> [TimeRange]? {
        data.flatMap { try? JSONDecoder().decode([TimeRange].self, from: $0) }
    }

    private static func encodeRanges(_ ranges: [TimeRange]?) -> Data? {
        ranges.flatMap { try? JSONEncoder().encode($0) }
    }

    @Relationship(deleteRule: .cascade, inverse: \Block.recording)
    var blocks: [Block] = []

    var analysisState: AnalysisState {
        get { AnalysisState(rawValue: analysisStateRaw) ?? .pending }
        set { analysisStateRaw = newValue.rawValue }
    }

    /// - Parameter createdAt: 録音日。わかればファイルのメタデータの日時を入れる
    init(id: UUID = UUID(), name: String, sourceFileName: String, durationMs: Int, createdAt: Date = .now) {
        self.id = id
        self.name = name
        self.sourceFileName = sourceFileName
        self.durationMs = durationMs
        self.createdAt = createdAt
        self.analysisStateRaw = AnalysisState.pending.rawValue
        self.analysisProgressMs = 0
    }
}
