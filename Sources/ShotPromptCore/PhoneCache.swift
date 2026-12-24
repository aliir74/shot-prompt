import Foundation

// Thread-safe stale-while-revalidate cache with single-flight coalescing.
// Serves fresh entries directly, serves stale entries immediately while
// triggering one background refresh per key, and coalesces concurrent misses
// so only one loader runs per key at a time.
public final class ExpiringCache<Key: Hashable, Value>: @unchecked Sendable {
    private struct Entry {
        let value: Value
        let storedAt: Date
    }

    private let freshTTL: TimeInterval
    private let staleTTL: TimeInterval
    private let now: () -> Date
    private let refreshQueue: DispatchQueue
    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private var inFlight: [Key: DispatchGroup] = [:]

    public init(freshTTL: TimeInterval, staleTTL: TimeInterval,
                now: @escaping () -> Date = Date.init,
                refreshQueue: DispatchQueue = .global(qos: .userInitiated)) {
        self.freshTTL = freshTTL
        self.staleTTL = staleTTL
        self.now = now
        self.refreshQueue = refreshQueue
    }

    public func get(_ key: Key, load: @escaping () -> Value?) -> Value? {
        let current = now()
        lock.lock()
        if let entry = entries[key] {
            let age = current.timeIntervalSince(entry.storedAt)
            if age < freshTTL {
                lock.unlock()
                return entry.value
            }
            if age < staleTTL {
                let group = startLocked(key)
                lock.unlock()
                if let group { runRefresh(key, group: group, load: load) }
                return entry.value
            }
        }
        if let existing = inFlight[key] {
            lock.unlock()
            existing.wait()
            lock.lock()
            let loaded = entries[key]?.value
            lock.unlock()
            return loaded
        }
        let group = DispatchGroup()
        group.enter()
        inFlight[key] = group
        lock.unlock()
        let value = load()
        finish(key, value: value, group: group)
        return value
    }

    // Never blocks: returns any entry within staleTTL and refreshes in the
    // background whenever the entry is missing or older than freshTTL.
    public func peekAndRefresh(_ key: Key, load: @escaping () -> Value?) -> Value? {
        let current = now()
        lock.lock()
        var cached: Value?
        var group: DispatchGroup?
        if let entry = entries[key], current.timeIntervalSince(entry.storedAt) < staleTTL {
            cached = entry.value
            if current.timeIntervalSince(entry.storedAt) >= freshTTL {
                group = startLocked(key)
            }
        } else {
            group = startLocked(key)
        }
        lock.unlock()
        if let group { runRefresh(key, group: group, load: load) }
        return cached
    }

    public func triggerRefresh(_ key: Key, load: @escaping () -> Value?) {
        lock.lock()
        let group = startLocked(key)
        lock.unlock()
        if let group { runRefresh(key, group: group, load: load) }
    }

    private func startLocked(_ key: Key) -> DispatchGroup? {
        guard inFlight[key] == nil else { return nil }
        let group = DispatchGroup()
        group.enter()
        inFlight[key] = group
        return group
    }

    private func finish(_ key: Key, value: Value?, group: DispatchGroup) {
        let stored = now()
        lock.lock()
        if let value { entries[key] = Entry(value: value, storedAt: stored) }
        inFlight.removeValue(forKey: key)
        lock.unlock()
        group.leave()
    }

    private func runRefresh(_ key: Key, group: DispatchGroup, load: @escaping () -> Value?) {
        refreshQueue.async { [self] in
            finish(key, value: load(), group: group)
        }
    }
}
