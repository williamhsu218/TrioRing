import Foundation

/// Sends slider and scroll values to a control that may be slow to answer.
///
/// The first value goes out at once. During a write and the pause after it only
/// the newest value is kept, so a continuous drag is applied while it happens,
/// a slow device never builds up a backlog, and the final value always lands.
@MainActor
final class LatestValueWriter<Value> {
    typealias Pause = @Sendable (Duration) async throws -> Void

    /// Called once the newest value has been written and nothing else is waiting.
    var onIdle: (@MainActor () -> Void)?

    private let interval: Duration
    private let pause: Pause
    private let write: @MainActor (Value) async -> Void
    private var pending: Value?
    private var worker: Task<Void, Never>?

    init(interval: Duration, pause: Pause? = nil, write: @escaping @MainActor (Value) async -> Void) {
        self.interval = interval
        self.pause = pause ?? { try await Task.sleep(for: $0) }
        self.write = write
    }

    func submit(_ value: Value) {
        pending = value
        guard worker == nil else { return }
        worker = Task { [weak self] in await self?.drain() }
    }

    /// Drops the value that has not been sent yet. A write already in progress finishes.
    func cancel() {
        worker?.cancel()
        worker = nil
        pending = nil
    }

    private func drain() async {
        while !Task.isCancelled, let value = pending {
            pending = nil
            await write(value)
            try? await pause(interval)
        }
        // A cancelled worker may already have a successor and must leave its state alone.
        guard !Task.isCancelled else { return }
        worker = nil
        onIdle?()
    }
}
