import Foundation
import Observation
import SwiftData

@MainActor @Observable
final class EditPersistence {
    static let shared = EditPersistence()
    var errorMessage: String?

    func save(_ context: ModelContext) {
        do { try context.save() }
        catch { errorMessage = "編集内容を保存できませんでした：\(error.localizedDescription)" }
    }
}
