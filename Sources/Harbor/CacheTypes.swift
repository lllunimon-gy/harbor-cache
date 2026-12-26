import Foundation

public enum CacheError: Error {
    case invalidConfiguration, directoryInUse, unsafeDirectory, invalidKey, oversizedEntry
    case database(String), invalidIndex, closed
}

public enum CacheWriteStage: String { case contentWritten, indexCommitted, indexRemoved }

public struct CacheStatistics {
    public internal(set) var hits = 0
    public internal(set) var misses = 0
    public internal(set) var evictions = 0
    public internal(set) var recoveredFiles = 0
    public internal(set) var recoveredEntries = 0
    public internal(set) var fileDeletionFailures = 0
    public internal(set) var bytesRead: Int64 = 0
    public internal(set) var bytesWritten: Int64 = 0
    public internal(set) var committedDeletionBatches = 0
}

public struct CacheItem {
    public let key: String
    public let bytes: Int64
    public let expires: Date?
    public let lastAccess: Date
    public let isExpired: Bool
}

public struct EvictionCandidate {
    public let key: String
    public let bytes: Int64
    public let reason: String
}

public struct TrimResult {
    public let removedEntries: Int
    public let removedLogicalBytes: Int64
    public let fileDeletionFailures: [String]
    public let hasMore: Bool
}
