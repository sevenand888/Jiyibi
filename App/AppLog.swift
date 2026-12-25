import Foundation
import OSLog

/// Unified, redacted logging (P0-4).
///
/// Rules for every call site:
/// - Log only event names, counts, HTTP status codes and error domain/code.
/// - Never log tokens, API keys, signed URLs, diary text, OCR text,
///   merchant names, amounts or any user content.
/// - Interpolated strings stay private by default; only the explicitly
///   `.public` numeric/code fields below may appear in Console.app.
enum AppLog {
    private static let subsystem = "org.jiyibi.app"

    static let sync = Logger(subsystem: subsystem, category: "sync")
    static let diary = Logger(subsystem: subsystem, category: "diary")
    static let capture = Logger(subsystem: subsystem, category: "capture")
    static let ai = Logger(subsystem: subsystem, category: "ai")
    static let importer = Logger(subsystem: subsystem, category: "importer")

    /// Error domain is a code-level identifier (e.g. NSURLErrorDomain),
    /// never user content, so it is safe to mark public.
    static func domain(of error: Error) -> String {
        (error as NSError).domain
    }

    static func code(of error: Error) -> Int {
        (error as NSError).code
    }
}
