import Foundation

enum QueueLogic {
    static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    static func isDuplicate(_ url: URL, in items: [TranscriptionItem]) -> Bool {
        let path = canonicalPath(url)
        return items.contains { item in
            !item.state.isTerminal && canonicalPath(item.url) == path
        }
    }

    static func nonTerminalIDs(_ items: [TranscriptionItem]) -> Set<UUID> {
        Set(items.filter { !$0.state.isTerminal }.map(\.id))
    }

    static func waitingCount(_ items: [TranscriptionItem]) -> Int {
        items.filter { $0.state == .waiting }.count
    }

    static func removingWaiting(_ id: UUID, from items: [TranscriptionItem]) -> [TranscriptionItem] {
        items.filter { !($0.id == id && $0.state == .waiting) }
    }

    static func clearingWaiting(_ items: [TranscriptionItem]) -> [TranscriptionItem] {
        items.filter { $0.state != .waiting }
    }

    static func movingWaiting(_ id: UUID, offset: Int,
                              in items: [TranscriptionItem]) -> [TranscriptionItem] {
        var result = items
        let waitingIndices = result.indices.filter { result[$0].state == .waiting }
        guard let position = waitingIndices.firstIndex(where: { result[$0].id == id }) else {
            return result
        }
        let target = position + offset
        guard waitingIndices.indices.contains(target) else { return result }
        result.swapAt(waitingIndices[position], waitingIndices[target])
        return result
    }

    static func retrying(_ id: UUID, in items: [TranscriptionItem]) -> [TranscriptionItem] {
        var result = items
        guard let index = result.firstIndex(where: { $0.id == id && $0.state == .failed }) else {
            return result
        }
        result[index].state = .waiting
        result[index].phase = "等待"
        result[index].progress = nil
        result[index].determinate = false
        result[index].startedAt = nil
        result[index].result = nil
        result[index].errorMessage = nil
        result[index].isCancelling = false
        result[index].workdir = nil
        return result
    }

    static func nextWaiting(_ items: [TranscriptionItem]) -> TranscriptionItem? {
        items.first { $0.state == .waiting }
    }
}
