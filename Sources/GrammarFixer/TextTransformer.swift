import Foundation
import HarperKit

/// Something that turns text into better text. Harper "fix all" today;
/// V2 adds a local-AI "Rewrite" (e.g. Ollama) behind the same protocol.
protocol TextTransformer: Sendable {
    var name: String { get }
    /// nil = engine error. Returning the input unchanged = nothing to fix.
    func transform(_ text: String) async -> String?
}

struct HarperFixer: TextTransformer {
    let harper: Harper
    var name: String { "Fix grammar" }

    func transform(_ text: String) async -> String? {
        // Harper is synchronous and can take a while on long text: keep it off the main thread.
        await Task.detached(priority: .userInitiated) { harper.fixAll(text) }.value
    }
}
