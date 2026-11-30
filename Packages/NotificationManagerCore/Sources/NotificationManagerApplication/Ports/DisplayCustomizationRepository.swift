import Foundation
import NotificationManagerDomain

public protocol DisplayCustomizationRepository: Sendable {
    func globalDisplayCustomizationData() async throws -> Data?
    func saveGlobalDisplayCustomizationData(_ data: Data?) async throws
    func saveDisplayCustomizationData(_ data: Data?, reminderID: UUID) async throws
        -> ReminderSnapshot
}
