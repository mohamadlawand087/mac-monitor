import Foundation

/// What identifies one version of a file on disk: path, inode, device, size, and modification and
/// status-change times to the nanosecond. Any write, replace or rename-over changes it.
struct FileStamp: Hashable {
    let path: String
    let inode: UInt64
    let dev: Int32
    let size: Int64
    let mtimeSec: Int
    let mtimeNsec: Int
    let ctimeSec: Int
    let ctimeNsec: Int

    /// Nil when the file cannot be stat'ed.
    init?(path: String) {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        self.path = path
        inode = UInt64(st.st_ino)
        dev = st.st_dev
        size = Int64(st.st_size)
        mtimeSec = Int(st.st_mtimespec.tv_sec)
        mtimeNsec = Int(st.st_mtimespec.tv_nsec)
        ctimeSec = Int(st.st_ctimespec.tv_sec)
        ctimeNsec = Int(st.st_ctimespec.tv_nsec)
    }
}

/// SHA-256 of file contents, memoised per `FileStamp`, so an unchanged file is read once.
/// Bounded: when full, the least recently used half is dropped.
public final class CachedFileHasher: @unchecked Sendable {
    private let reader: @Sendable (String) -> String?
    private let capacity: Int
    private let lock = NSLock()
    private var cache: [FileStamp: (hash: String, used: UInt64)] = [:]
    private var tick: UInt64 = 0

    public init(capacity: Int = 4096,
                reader: @escaping @Sendable (String) -> String? = SecStaticCodeInspector.sha256(ofFileAt:)) {
        self.capacity = max(1, capacity)
        self.reader = reader
    }

    /// Entries currently cached.
    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return cache.count
    }

    public func hash(path: String) -> String? {
        guard let key = FileStamp(path: path) else { return nil }
        lock.lock()
        tick &+= 1
        if let hit = cache[key] {
            cache[key] = (hit.hash, tick)
            lock.unlock()
            return hit.hash
        }
        lock.unlock()

        guard let h = reader(path) else { return nil }
        // If the file changed while it was read, return the hash but don't cache it.
        guard FileStamp(path: path) == key else { return h }
        lock.lock()
        defer { lock.unlock() }
        if cache.count >= capacity { evictOldHalf() }
        tick &+= 1
        cache[key] = (h, tick)
        return h
    }

    /// Keeps the most recently used half (rounded down) of the entries. Called with the lock held.
    private func evictOldHalf() {
        let keep = capacity / 2
        guard keep > 0 else { cache.removeAll(keepingCapacity: true); return }
        let survivors = cache.sorted { $0.value.used > $1.value.used }.prefix(keep)
        cache = Dictionary(uniqueKeysWithValues: survivors.map { ($0.key, $0.value) })
    }
}
