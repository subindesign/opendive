import Foundation

/// A delayed transition belongs to the page which scheduled it: when the
/// delay finishes, `current()` must still be the same page (not another one,
/// and not nil after the flow closed), otherwise the advance is dropped.
enum PermissionAdvance {
    static func afterDelay<Page: Equatable>(
        from page: Page, delay: () async throws -> Void, current: () -> Page?
    ) async -> Bool {
        do {
            try await delay()
        } catch {
            return false
        }
        return !Task.isCancelled && current() == page
    }
}
