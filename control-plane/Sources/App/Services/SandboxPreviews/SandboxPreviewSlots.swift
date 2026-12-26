import Foundation

/// Limits the connections that previews hold to each sandbox, and lets the
/// rest wait their turn: a browser may ask for hundreds of modules at once.
actor SandboxPreviewSlots {
    /// Half of what a sandbox takes, so that forwarded ports and file
    /// transfers still get through.
    static let perSandbox = SandboxStreamManager.maxStreamsPerSandbox / 2
    static let patience: Duration = .seconds(20)

    private var taken: [UUID: Int] = [:]
    private var waiting: [UUID: [(id: UUID, turn: CheckedContinuation<Bool, Never>)]] = [:]
    private var isClosed = false

    /// Returns whether there was a slot in time. If so, call ``release(_:)``.
    func take(_ sandboxID: UUID) async -> Bool {
        guard !isClosed else { return false }
        if taken[sandboxID, default: 0] < Self.perSandbox {
            taken[sandboxID, default: 0] += 1
            return true
        }
        let id = UUID()
        let timeout = Task {
            try await Task.sleep(for: Self.patience)
            self.giveUp(id, on: sandboxID)
        }
        defer { timeout.cancel() }
        return await withCheckedContinuation { waiting[sandboxID, default: []].append((id, $0)) }
    }

    func release(_ sandboxID: UUID) {
        if let next = waiting[sandboxID]?.first {
            waiting[sandboxID]?.removeFirst()
            next.turn.resume(returning: true)
        } else if let count = taken[sandboxID] {
            taken[sandboxID] = count > 1 ? count - 1 : nil
            waiting[sandboxID] = nil
        }
    }

    func close() {
        isClosed = true
        for turn in waiting.values.joined().map(\.turn) { turn.resume(returning: false) }
        waiting = [:]
    }

    private func giveUp(_ id: UUID, on sandboxID: UUID) {
        guard let index = waiting[sandboxID]?.firstIndex(where: { $0.id == id }) else { return }
        waiting[sandboxID]?.remove(at: index).turn.resume(returning: false)
    }
}
