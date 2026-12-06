import Foundation

enum SPPlaybackMode: Int, CaseIterable {
    case single = 0
    case sequential = 1
    case shuffle = 2
}

enum SPPlaybackModeSettings {
    static let defaultsKey = "sp.playbackMode"
    static let changed = Notification.Name("SPPlaybackModeSettingsChanged")

    static var mode: SPPlaybackMode {
        get {
            let raw = UserDefaults.standard.integer(forKey: defaultsKey)
            return SPPlaybackMode(rawValue: raw) ?? .single
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey)
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }
}

/// Maintains a per-window Fisher-Yates permutation so shuffle advances without
/// repeating episodes in a cycle and Previous walks backward deterministically.
struct SPShuffleQueue {
    private(set) var order: [Int] = []
    private(set) var cursor: Int = 0

    mutating func reset() {
        order.removeAll(keepingCapacity: false)
        cursor = 0
    }

    mutating func sync(count: Int, currentIndex: Int) {
        guard count > 0 else {
            reset()
            return
        }
        let clampedCurrent = max(0, min(count - 1, currentIndex))
        if order.count != count || Set(order).count != count {
            var rest = Array((0..<count).filter { $0 != clampedCurrent })
            Self.fisherYatesShuffle(&rest)
            order = [clampedCurrent] + rest
            cursor = 0
        } else if let idx = order.firstIndex(of: clampedCurrent) {
            cursor = idx
        }
    }

    mutating func nextIndex(count: Int, currentIndex: Int) -> Int? {
        guard count > 1 else { return nil }
        sync(count: count, currentIndex: currentIndex)
        if cursor + 1 < order.count {
            cursor += 1
            return order[cursor]
        }
        var nextCycle = Array(0..<count)
        Self.fisherYatesShuffle(&nextCycle)
        if nextCycle.first == currentIndex {
            let swapIdx = Int.random(in: 1..<count)
            nextCycle.swapAt(0, swapIdx)
        }
        order = nextCycle
        cursor = 0
        return order[0]
    }

    mutating func previousIndex(count: Int, currentIndex: Int) -> Int? {
        guard count > 1 else { return nil }
        sync(count: count, currentIndex: currentIndex)
        if cursor > 0 {
            cursor -= 1
            return order[cursor]
        }
        cursor = order.count - 1
        return order[cursor]
    }

    private static func fisherYatesShuffle(_ array: inout [Int]) {
        guard array.count > 1 else { return }
        for i in stride(from: array.count - 1, through: 1, by: -1) {
            let j = Int.random(in: 0...i)
            if i != j {
                array.swapAt(i, j)
            }
        }
    }
}

enum SPPlaybackProgression {
    static func nextIndexOnEnded(
        mode: SPPlaybackMode,
        count: Int,
        currentIndex: Int,
        shuffle: inout SPShuffleQueue
    ) -> Int? {
        guard count > 1, currentIndex >= 0, currentIndex < count else { return nil }
        switch mode {
        case .single:
            return nil
        case .sequential:
            let next = currentIndex + 1
            return next < count ? next : nil
        case .shuffle:
            return shuffle.nextIndex(count: count, currentIndex: currentIndex)
        }
    }

    static func manualNextIndex(
        mode: SPPlaybackMode,
        count: Int,
        currentIndex: Int,
        shuffle: inout SPShuffleQueue
    ) -> Int? {
        guard count > 1, currentIndex >= 0, currentIndex < count else { return nil }
        switch mode {
        case .single:
            return (currentIndex + 1) % count
        case .sequential:
            let next = currentIndex + 1
            return next < count ? next : nil
        case .shuffle:
            return shuffle.nextIndex(count: count, currentIndex: currentIndex)
        }
    }

    static func manualPreviousIndex(
        mode: SPPlaybackMode,
        count: Int,
        currentIndex: Int,
        shuffle: inout SPShuffleQueue
    ) -> Int? {
        guard count > 1, currentIndex >= 0, currentIndex < count else { return nil }
        switch mode {
        case .single:
            return (currentIndex - 1 + count) % count
        case .sequential:
            let prev = currentIndex - 1
            return prev >= 0 ? prev : nil
        case .shuffle:
            return shuffle.previousIndex(count: count, currentIndex: currentIndex)
        }
    }
}
