import SwiftData

extension ModelContext {
    /// Tests save explicitly. A context's autosave can otherwise fire on the
    /// test host's run loop after the test has released its store, which
    /// crashes the host (SIGABRT in _PFFaultHandlerLookupRow).
    static func forTest(_ container: ModelContainer) -> ModelContext {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }
}
