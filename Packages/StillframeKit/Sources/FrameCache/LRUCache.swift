import Foundation

/// Least-recently-used map with a count limit and a cost (bytes) limit. Not thread-safe; the cache uses
/// it only from the main actor. All operations are O(1) except trimming, which is O(evicted).
final class LRUCache<Key: Hashable, Value> {
    private final class Node {
        var key: Key
        var value: Value
        var cost: Int
        var newer: Node?          // towards head (most recent)
        weak var older: Node?     // towards tail (least recent); strong links run tail -> head

        init(key: Key, value: Value, cost: Int) {
            self.key = key
            self.value = value
            self.cost = cost
        }
    }

    var countLimit: Int { didSet { trim() } }
    var costLimit: Int { didSet { trim() } }
    private(set) var totalCost = 0

    private var nodes: [Key: Node] = [:]
    private var head: Node?       // most recently used
    private var tail: Node?       // least recently used (owns the chain)

    init(countLimit: Int = .max, costLimit: Int = .max) {
        self.countLimit = max(1, countLimit)
        self.costLimit = max(0, costLimit)
    }

    var count: Int { nodes.count }

    func contains(_ key: Key) -> Bool { nodes[key] != nil }

    /// Returns the value and marks it most recently used.
    func value(for key: Key) -> Value? {
        guard let node = nodes[key] else { return nil }
        moveToHead(node)
        return node.value
    }

    /// Returns the value without touching recency.
    func peek(_ key: Key) -> Value? { nodes[key]?.value }

    /// Inserts or replaces, marks most recently used, then evicts from the tail while over a limit.
    /// The entry just inserted is never evicted by its own insertion (even if alone it exceeds the cost limit).
    @discardableResult
    func insert(_ value: Value, for key: Key, cost: Int) -> [Key] {
        if let node = nodes[key] {
            totalCost += cost - node.cost
            node.value = value
            node.cost = cost
            moveToHead(node)
        } else {
            let node = Node(key: key, value: value, cost: cost)
            nodes[key] = node
            totalCost += cost
            attachAtHead(node)
        }
        return trim()
    }

    @discardableResult
    func remove(_ key: Key) -> Value? {
        guard let node = nodes.removeValue(forKey: key) else { return nil }
        detach(node)
        totalCost -= node.cost
        return node.value
    }

    /// Re-files entries under new keys, keeping their recency and cost. Pairs whose old key is absent
    /// are ignored; an entry already filed under a new key is replaced. All old keys are looked up
    /// before any new key is filed, so chains (a -> b, b -> c) move every entry exactly once.
    /// Returns the new keys that now hold an entry.
    @discardableResult
    func rekey(_ pairs: [(from: Key, to: Key)]) -> [Key] {
        var moving: [(node: Node, to: Key)] = []
        for pair in pairs where pair.from != pair.to {
            if let node = nodes.removeValue(forKey: pair.from) { moving.append((node, pair.to)) }
        }
        for (node, newKey) in moving {
            if let existing = nodes[newKey] {
                detach(existing)
                totalCost -= existing.cost
            }
            node.key = newKey
            nodes[newKey] = node
        }
        return moving.map(\.to)
    }

    func removeAll() {
        nodes.removeAll()
        // Break the strong chain iteratively to avoid deep recursive deinit on long lists.
        var node = tail
        while let current = node {
            node = current.newer
            current.newer = nil
        }
        head = nil
        tail = nil
        totalCost = 0
    }

    /// Evicts least-recently-used entries until `totalCost <= maxCost` (and the count limit holds).
    @discardableResult
    func trim(toCost maxCost: Int) -> [Key] {
        evict { $0.totalCost > maxCost }
    }

    @discardableResult
    private func trim() -> [Key] {
        evict { cache in
            cache.nodes.count > 1 && (cache.nodes.count > cache.countLimit || cache.totalCost > cache.costLimit)
        }
    }

    private func evict(while condition: (LRUCache) -> Bool) -> [Key] {
        var evicted: [Key] = []
        while condition(self), let victim = tail {
            nodes.removeValue(forKey: victim.key)
            detach(victim)
            totalCost -= victim.cost
            evicted.append(victim.key)
        }
        return evicted
    }

    /// Keys from most to least recently used (diagnostics/tests).
    var keysByRecency: [Key] {
        var result: [Key] = []
        var node = head
        while let current = node {
            result.append(current.key)
            node = current.older
        }
        return result
    }

    private func attachAtHead(_ node: Node) {
        node.older = head
        node.newer = nil
        head?.newer = node
        head = node
        if tail == nil { tail = node }
    }

    private func detach(_ node: Node) {
        let newer = node.newer
        let older = node.older
        if let older { older.newer = newer } else { tail = newer }
        if let newer { newer.older = older } else { head = older }
        node.newer = nil
        node.older = nil
    }

    private func moveToHead(_ node: Node) {
        guard head !== node else { return }
        detach(node)
        attachAtHead(node)
    }
}
