import Foundation
import Synchronization

/// Interns Mac ID strings longer than Swift's 15-byte inline small-string
/// threshold so records share backing storage. Capped at ``maximumEntries``
/// distinct IDs so untrusted input cannot grow memory without bound; beyond
/// the cap, IDs pass through uninterned.
private enum MacIDTable {
    /// Swift stores UTF-8 strings up to 15 bytes inline with no heap buffer.
    private static let smallStringLimit = 15
    private static let maximumEntries = 256
    private static let table = Mutex<Set<String>>([])

    static func intern(_ mac: String) -> String {
        guard mac.utf8.count > smallStringLimit else { return mac }
        return table.withLock { set in
            if let existing = set.firstIndex(of: mac) {
                return set[existing]
            }
            if set.count < maximumEntries {
                set.insert(mac)
            }
            return mac
        }
    }
}

/// A coding key for arbitrary dictionary keys when coding ``VersionVector``
/// without building an intermediate dictionary.
private struct DynamicCodingKey: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }

    init(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        nil
    }
}

/// Lowercase hexadecimal ASCII byte for a 4-bit nibble (`0...15`).
@inline(__always)
private func lowercaseHexByte(_ nibble: UInt8) -> UInt8 {
    nibble < 10 ? UInt8(ascii: "0") &+ nibble : (UInt8(ascii: "a") - 10) &+ nibble
}

/// Compact storage for a file's content hash: standard 64-character lowercase
/// SHA-256 hex digests live inline as 32 bytes with zero heap allocation,
/// while other strings (uppercase or short test fixtures) fall back to `String`.
private enum FileHash: Sendable, Hashable {
    case sha256(UInt64, UInt64, UInt64, UInt64)
    case raw(String)

    /// Packs `string` inline when it is a 64-character lowercase SHA-256 hex
    /// digest, and keeps it as `.raw` otherwise.
    init(_ string: String) {
        if let words = Self.parseLowercaseSHA256(string) {
            self = .sha256(words.0, words.1, words.2, words.3)
        } else {
            self = .raw(string)
        }
    }

    /// The string form of this hash.
    var hexString: String {
        switch self {
        case .raw(let string):
            return string
        case .sha256(let w0, let w1, let w2, let w3):
            return Self.formatSHA256(w0, w1, w2, w3)
        }
    }

    /// Whether this hash sorts strictly after `other` in lowercase hex order.
    func sortsAfter(_ other: FileHash) -> Bool {
        switch (self, other) {
        case (.sha256(let a0, let a1, let a2, let a3), .sha256(let b0, let b1, let b2, let b3)):
            return (a0, a1, a2, a3) > (b0, b1, b2, b3)
        case (.raw(let a), .raw(let b)):
            return a > b
        default:
            return hexString > other.hexString
        }
    }

    /// Parses a 64-character lowercase hex SHA-256 digest into four big-endian
    /// `UInt64` words; rejects uppercase or non-hex input so `.raw` preserves
    /// the exact string.
    private static func parseLowercaseSHA256(_ string: String) -> (UInt64, UInt64, UInt64, UInt64)? {
        let utf8 = string.utf8
        guard utf8.count == 64 else { return nil }
        var index = utf8.startIndex
        guard let w0 = parseWord(utf8, from: &index),
              let w1 = parseWord(utf8, from: &index),
              let w2 = parseWord(utf8, from: &index),
              let w3 = parseWord(utf8, from: &index) else {
            return nil
        }
        return (w0, w1, w2, w3)
    }

    /// Reads 16 lowercase hex digits into a big-endian `UInt64`.
    private static func parseWord(_ utf8: String.UTF8View, from index: inout String.UTF8View.Index) -> UInt64? {
        var word: UInt64 = 0
        for _ in 0..<16 {
            let byte = utf8[index]
            utf8.formIndex(after: &index)
            let nibble: UInt64
            if byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") {
                nibble = UInt64(byte - UInt8(ascii: "0"))
            } else if byte >= UInt8(ascii: "a") && byte <= UInt8(ascii: "f") {
                nibble = UInt64(byte - UInt8(ascii: "a") + 10)
            } else {
                return nil
            }
            word = (word << 4) | nibble
        }
        return word
    }

    /// Formats four big-endian words back into a 64-character lowercase hex string.
    private static func formatSHA256(_ w0: UInt64, _ w1: UInt64, _ w2: UInt64, _ w3: UInt64) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(64)
        appendWord(w0, to: &bytes)
        appendWord(w1, to: &bytes)
        appendWord(w2, to: &bytes)
        appendWord(w3, to: &bytes)
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Appends 16 lowercase hex ASCII bytes for `word` to `bytes`.
    private static func appendWord(_ word: UInt64, to bytes: inout [UInt8]) {
        for shift in stride(from: 60, through: 0, by: -4) {
            bytes.append(lowercaseHexByte(UInt8((word >> shift) & 0xF)))
        }
    }
}

/// Whether `scalar` is a Unicode control or format character (`Cc` or `Cf`),
/// matching `CharacterSet.controlCharacters` (including bidi overrides and
/// zero-width characters) without Foundation bridging overhead.
@inline(__always)
func isControlCharacter(_ scalar: Unicode.Scalar) -> Bool {
    let value = scalar.value
    if value < 0x80 {
        return value <= 0x1F || value == 0x7F
    }
    let category = scalar.properties.generalCategory
    return category == .control || category == .format
}

/// Encodes `bytes` as lowercase hexadecimal without Foundation formatting overhead.
func lowercaseHex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
    var result: [UInt8] = []
    result.reserveCapacity(bytes.underestimatedCount * 2)
    for byte in bytes {
        result.append(lowercaseHexByte(byte >> 4))
        result.append(lowercaseHexByte(byte & 0xF))
    }
    return String(decoding: result, as: UTF8.self)
}

/// A folder or file the user chose to keep in sync on every Mac.
///
/// The list of items is itself synced: each Mac merges the lists its peers
/// serve, newest change winning (``supersedes(_:)``), so an item added or
/// removed on one Mac is added or removed everywhere. Removing an item only
/// stops syncing it; its files stay where they are.
public struct SyncItem: Codable, Sendable, Hashable, Identifiable {
    /// What the item is on disk.
    public enum Kind: String, Codable, Sendable {
        case folder
        case file
    }

    /// The item's portable path (``SyncLocations``), which is also how every
    /// Mac identifies it.
    public let id: String

    /// Whether the item is a folder or a single file.
    public var kind: Kind

    /// When the item was last added or removed.
    public var version: SyncTimestamp

    /// Whether the item was removed from the list.
    public var isRemoved: Bool

    /// Creates an item.
    public init(id: String, kind: Kind, version: SyncTimestamp, isRemoved: Bool = false) {
        self.id = id
        self.kind = kind
        self.version = version
        self.isRemoved = isRemoved
    }

    /// Whether this entry should replace `other`, an entry for the same item:
    /// the newer change wins, and a removal wins a tie.
    func supersedes(_ other: SyncItem) -> Bool {
        if version != other.version {
            return version > other.version
        }
        return isRemoved && !other.isRemoved
    }
}

/// Which changes a version of a path has seen: for each Mac that changed
/// the path, a counter that grows with every change that Mac made.
///
/// Comparing two vectors says whether one version came after the other — a
/// Mac changed the path having seen the other version — or whether they are
/// concurrent: made on different Macs, neither having seen the other's.
/// Only concurrent versions conflict, so no Mac's clock decides between two
/// changes made in turn.
///
/// A counter goes to the larger of one more and the current time, so a Mac
/// that lost its state never reuses a counter it already gave out.
public struct VersionVector: Codable, Sendable, Hashable {
    /// How one vector relates to another.
    enum Order {
        /// Both saw the same changes.
        case equal
        /// The other vector saw every change this one did, and more.
        case before
        /// This vector saw every change the other did, and more.
        case after
        /// Each saw a change the other didn't.
        case concurrent
    }

    /// One Mac's entry in a multi-Mac vector.
    private struct Entry: Sendable, Hashable {
        var mac: String
        var counter: Int64
    }

    /// Inline storage for zero or one Mac, falling back to a sorted array for
    /// two or more so the common single-Mac case performs no heap allocation.
    private enum Storage: Sendable, Hashable {
        case empty
        case single(String, Int64)
        case multiple([Entry])
    }

    /// The most Macs a peer's vector may name.
    static let maximumMacs = 64

    /// The longest Mac ID a peer's vector may hold.
    static let maximumMacIDLength = 64

    private var storage: Storage

    /// Each Mac's counter.
    public var counters: [String: Int64] {
        switch storage {
        case .empty:
            return [:]
        case .single(let mac, let counter):
            return [mac: counter]
        case .multiple(let entries):
            var result: [String: Int64] = [:]
            result.reserveCapacity(entries.count)
            for entry in entries {
                result[entry.mac] = entry.counter
            }
            return result
        }
    }

    /// Creates a vector with `counters`.
    public init(_ counters: [String: Int64] = [:]) {
        switch counters.count {
        case 0:
            storage = .empty
        case 1:
            let (mac, counter) = counters.first!
            storage = .single(MacIDTable.intern(mac), counter)
        default:
            var entries: [Entry] = []
            entries.reserveCapacity(counters.count)
            for (mac, counter) in counters {
                entries.append(Entry(mac: MacIDTable.intern(mac), counter: counter))
            }
            entries.sort { $0.mac < $1.mac }
            storage = .multiple(entries)
        }
    }

    private init(storage: Storage) {
        self.storage = storage
    }

    /// Decodes the vector from a JSON object of counters by Mac.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicCodingKey.self)
        let keys = container.allKeys
        switch keys.count {
        case 0:
            storage = .empty
        case 1:
            let key = keys[0]
            let counter = try container.decode(Int64.self, forKey: key)
            storage = .single(MacIDTable.intern(key.stringValue), counter)
        default:
            var entries: [Entry] = []
            entries.reserveCapacity(keys.count)
            for key in keys {
                let counter = try container.decode(Int64.self, forKey: key)
                entries.append(Entry(mac: MacIDTable.intern(key.stringValue), counter: counter))
            }
            entries.sort { $0.mac < $1.mac }
            storage = .multiple(entries)
        }
    }

    /// Encodes the vector as a JSON object of counters by Mac.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: DynamicCodingKey.self)
        switch storage {
        case .empty:
            break
        case .single(let mac, let counter):
            try container.encode(counter, forKey: DynamicCodingKey(stringValue: mac))
        case .multiple(let entries):
            for entry in entries {
                try container.encode(entry.counter, forKey: DynamicCodingKey(stringValue: entry.mac))
            }
        }
    }

    /// How many Macs the vector names.
    private var entryCount: Int {
        switch storage {
        case .empty: 0
        case .single: 1
        case .multiple(let entries): entries.count
        }
    }

    /// The sorted entry at `index`.
    private func entry(at index: Int) -> (mac: String, counter: Int64) {
        switch storage {
        case .empty:
            preconditionFailure("Index out of range")
        case .single(let mac, let counter):
            return (mac, counter)
        case .multiple(let entries):
            let entry = entries[index]
            return (entry.mac, entry.counter)
        }
    }

    /// How this vector relates to `other`.
    func compare(to other: VersionVector) -> Order {
        switch (storage, other.storage) {
        case (.empty, .empty):
            return .equal
        case (.single(let m1, let c1), .single(let m2, let c2)):
            if m1 == m2 {
                if c1 == c2 { return .equal }
                return c1 < c2 ? .before : .after
            }
            if c1 > 0 && c2 > 0 {
                return .concurrent
            }
        default:
            break
        }

        let leftCount = entryCount
        let rightCount = other.entryCount
        var leftIndex = 0
        var rightIndex = 0
        var isBehind = false
        var isAhead = false
        while leftIndex < leftCount || rightIndex < rightCount {
            let mine: Int64
            let theirs: Int64
            if leftIndex < leftCount && rightIndex < rightCount {
                let left = entry(at: leftIndex)
                let right = other.entry(at: rightIndex)
                if left.mac == right.mac {
                    mine = left.counter
                    theirs = right.counter
                    leftIndex += 1
                    rightIndex += 1
                } else if left.mac < right.mac {
                    mine = left.counter
                    theirs = 0
                    leftIndex += 1
                } else {
                    mine = 0
                    theirs = right.counter
                    rightIndex += 1
                }
            } else if leftIndex < leftCount {
                mine = entry(at: leftIndex).counter
                theirs = 0
                leftIndex += 1
            } else {
                mine = 0
                theirs = other.entry(at: rightIndex).counter
                rightIndex += 1
            }
            if mine < theirs { isBehind = true }
            if mine > theirs { isAhead = true }
            if isBehind && isAhead { return .concurrent }
        }
        switch (isBehind, isAhead) {
        case (false, false): return .equal
        case (true, false): return .before
        case (false, true): return .after
        case (true, true): return .concurrent
        }
    }

    /// The vector that has seen every change either this one or `other`
    /// has.
    func merged(with other: VersionVector) -> VersionVector {
        switch (storage, other.storage) {
        case (.empty, _):
            return other
        case (_, .empty):
            return self
        case (.single(let m1, let c1), .single(let m2, let c2)):
            if m1 == m2 {
                return VersionVector(storage: .single(m1, max(c1, c2)))
            }
            if m1 < m2 {
                return VersionVector(storage: .multiple([Entry(mac: m1, counter: c1), Entry(mac: m2, counter: c2)]))
            }
            return VersionVector(storage: .multiple([Entry(mac: m2, counter: c2), Entry(mac: m1, counter: c1)]))
        default:
            break
        }

        let leftCount = entryCount
        let rightCount = other.entryCount
        var merged: [Entry] = []
        merged.reserveCapacity(leftCount + rightCount)
        var leftIndex = 0
        var rightIndex = 0
        while leftIndex < leftCount && rightIndex < rightCount {
            let left = entry(at: leftIndex)
            let right = other.entry(at: rightIndex)
            if left.mac == right.mac {
                merged.append(Entry(mac: left.mac, counter: max(left.counter, right.counter)))
                leftIndex += 1
                rightIndex += 1
            } else if left.mac < right.mac {
                merged.append(Entry(mac: left.mac, counter: left.counter))
                leftIndex += 1
            } else {
                merged.append(Entry(mac: right.mac, counter: right.counter))
                rightIndex += 1
            }
        }
        while leftIndex < leftCount {
            let left = entry(at: leftIndex)
            merged.append(Entry(mac: left.mac, counter: left.counter))
            leftIndex += 1
        }
        while rightIndex < rightCount {
            let right = other.entry(at: rightIndex)
            merged.append(Entry(mac: right.mac, counter: right.counter))
            rightIndex += 1
        }
        return VersionVector(storage: .multiple(merged))
    }

    /// The vector of a change `mac` makes at `now` to a version with this
    /// vector.
    func incremented(for mac: String, now: SyncTimestamp) -> VersionVector {
        let interned = MacIDTable.intern(mac)
        switch storage {
        case .empty:
            return VersionVector(storage: .single(interned, max(1, now)))
        case .single(let existing, let counter):
            if existing == interned {
                return VersionVector(storage: .single(existing, max(counter + 1, now)))
            }
            let added = Entry(mac: interned, counter: max(1, now))
            let kept = Entry(mac: existing, counter: counter)
            return VersionVector(storage: .multiple(existing < interned ? [kept, added] : [added, kept]))
        case .multiple(var entries):
            for index in entries.indices {
                if entries[index].mac == interned {
                    entries[index].counter = max(entries[index].counter + 1, now)
                    return VersionVector(storage: .multiple(entries))
                }
                if entries[index].mac > interned {
                    entries.insert(Entry(mac: interned, counter: max(1, now)), at: index)
                    return VersionVector(storage: .multiple(entries))
                }
            }
            entries.append(Entry(mac: interned, counter: max(1, now)))
            return VersionVector(storage: .multiple(entries))
        }
    }

    /// Whether this vector sorts before `other` in an order every Mac
    /// agrees on, for breaking ties between concurrent versions.
    func sortsBefore(_ other: VersionVector) -> Bool {
        let leftCount = entryCount
        let rightCount = other.entryCount
        let shared = min(leftCount, rightCount)
        for index in 0..<shared {
            let left = entry(at: index)
            let right = other.entry(at: index)
            if left.mac != right.mac {
                return left.mac < right.mac
            }
            if left.counter != right.counter {
                return left.counter < right.counter
            }
        }
        return leftCount < rightCount
    }

    /// Whether a peer's vector is one a working Mac could have made by
    /// `now`: at least one Mac and at most ``maximumMacs``, each with a
    /// short ID free of control characters and a positive counter no
    /// further ahead of `now` than a timestamp may be. Counters follow the
    /// clock, so one far ahead is a broken peer, and would leave no room for
    /// the next change.
    func isPlausible(now: SyncTimestamp) -> Bool {
        let count = entryCount
        guard (1...Self.maximumMacs).contains(count) else { return false }
        for index in 0..<count {
            let (mac, counter) = entry(at: index)
            guard (1...Self.maximumMacIDLength).contains(mac.utf8.count),
                  !mac.unicodeScalars.contains(where: isControlCharacter),
                  counter >= 1,
                  SyncEngine.isPlausible(counter, now: now) else {
                return false
            }
        }
        return true
    }
}

/// What one Mac knows about one path inside a synced item.
///
/// Records are compared across Macs by their ``version``: one that has seen
/// another's changes replaces it, whatever the clocks say. Two concurrent
/// versions — changed on two Macs before either saw the other's — conflict,
/// and ``winsConflict(over:)`` picks the same winner on every Mac. A
/// deleted path keeps its record as a tombstone so the deletion reaches
/// Macs that still have the file instead of the file coming back.
public struct FileRecord: Codable, Sendable, Hashable {
    /// What the path is on disk.
    public enum Kind: String, Codable, Sendable {
        case file
        case directory
    }

    private enum CodingKeys: String, CodingKey {
        case path, kind, isDeleted, version, changed, size, modified, hash
    }

    /// The path relative to the item's root, with `/` between components;
    /// empty for an item that is a single file.
    public var path: String

    /// Whether the path is a file or a directory.
    public var kind: Kind

    /// Whether the path was deleted.
    public var isDeleted: Bool

    /// Which changes to the path this version has seen.
    public var version: VersionVector

    /// When this version came to be: the file's modification time, but no
    /// later than the scan that found it, or when the path was deleted.
    /// Decides conflicts between concurrent versions, and how old a
    /// tombstone is.
    public var changed: SyncTimestamp

    /// The file's size in bytes; zero for directories and deletions.
    public var size: Int64

    /// The file's modification time, which every Mac's copy keeps.
    public var modified: SyncTimestamp

    private var hashStorage: FileHash?

    /// The SHA-256 of the file's contents, as lowercase hex; nil for
    /// directories and deletions.
    public var hash: String? {
        get { hashStorage?.hexString }
        set { hashStorage = newValue.map(FileHash.init) }
    }

    /// Creates a record.
    public init(
        path: String,
        kind: Kind,
        isDeleted: Bool = false,
        version: VersionVector,
        changed: SyncTimestamp,
        size: Int64 = 0,
        modified: SyncTimestamp,
        hash: String? = nil
    ) {
        self.path = path
        self.kind = kind
        self.isDeleted = isDeleted
        self.version = version
        self.changed = changed
        self.size = size
        self.modified = modified
        self.hashStorage = hash.map(FileHash.init)
    }

    /// Decodes a record from JSON, compacting standard SHA-256 hex hashes
    /// into inline storage.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        kind = try container.decode(Kind.self, forKey: .kind)
        isDeleted = try container.decode(Bool.self, forKey: .isDeleted)
        version = try container.decode(VersionVector.self, forKey: .version)
        changed = try container.decode(SyncTimestamp.self, forKey: .changed)
        size = try container.decode(Int64.self, forKey: .size)
        modified = try container.decode(SyncTimestamp.self, forKey: .modified)
        hashStorage = try container.decodeIfPresent(String.self, forKey: .hash).map(FileHash.init)
    }

    /// Encodes the record to JSON.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(path, forKey: .path)
        try container.encode(kind, forKey: .kind)
        try container.encode(isDeleted, forKey: .isDeleted)
        try container.encode(version, forKey: .version)
        try container.encode(changed, forKey: .changed)
        try container.encode(size, forKey: .size)
        try container.encode(modified, forKey: .modified)
        try container.encodeIfPresent(hashStorage?.hexString, forKey: .hash)
    }

    /// A tombstone recording that this path was deleted, as `version`, at
    /// `time`.
    func deleted(as version: VersionVector, at time: SyncTimestamp) -> FileRecord {
        FileRecord(path: path, kind: kind, isDeleted: true, version: version, changed: time, modified: time)
    }

    /// Whether this record, a peer's, should replace `other`, this Mac's
    /// record of the same path: it has seen `other`'s changes and more, or
    /// the two have the same or concurrent versions and it wins the
    /// conflict.
    func supersedes(_ other: FileRecord) -> Bool {
        switch version.compare(to: other.version) {
        case .after: true
        case .before: false
        case .equal, .concurrent: winsConflict(over: other)
        }
    }

    /// Whether this version wins a conflict with `other`, a concurrent
    /// version of the same path, the same way on every Mac. A file or
    /// directory beats a deletion, so a concurrent edit is never lost to
    /// it; otherwise the later change wins. Ties go to a directory, which
    /// may hold files, then to the larger hash, then to the version that
    /// sorts last.
    func winsConflict(over other: FileRecord) -> Bool {
        if isDeleted != other.isDeleted { return !isDeleted }
        if changed != other.changed { return changed > other.changed }
        if kind != other.kind { return kind == .directory }
        if hashStorage != other.hashStorage {
            switch (hashStorage, other.hashStorage) {
            case (let mine?, let theirs?): return mine.sortsAfter(theirs)
            case (let mine?, nil): return !mine.hexString.isEmpty
            case (nil, _): return false
            }
        }
        return other.version.sortsBefore(version)
    }

    /// Whether both records describe the same thing on disk, whatever their
    /// versions: both deleted, the same directory, or files with the same
    /// contents.
    func hasSameContent(as other: FileRecord) -> Bool {
        guard isDeleted == other.isDeleted else { return false }
        if isDeleted { return true }
        guard kind == other.kind else { return false }
        return kind == .directory || hashStorage == other.hashStorage
    }
}

/// Which copies win when items from the other Macs reach copies this Mac
/// already had before it synced them.
public enum JoinChoice: Sendable {
    /// This Mac takes the other Macs' files. Its own that differ, or that
    /// only it has, go to the Trash.
    case useOtherMacs
    /// The other Macs take this Mac's files. Theirs that differ are
    /// replaced, and files only they have go to their Trash.
    case useThisMac
}

/// The items whose copies on this Mac, made before it synced them, differ
/// from the other Macs', waiting for a ``JoinChoice``.
public struct JoinQuestion: Sendable, Hashable {
    /// One item whose copies differ.
    public struct Item: Sendable, Hashable, Identifiable {
        /// The item's portable path.
        public let id: String
        /// How many files differ between this Mac and the others,
        /// counting files only one side has.
        public let differingFiles: Int

        /// Creates an item.
        public init(id: String, differingFiles: Int) {
            self.id = id
            self.differingFiles = differingFiles
        }
    }

    /// The items whose copies differ, sorted by path.
    public let items: [Item]

    /// Creates a question.
    public init(items: [Item]) {
        self.items = items
    }
}

/// A synced file that changed recently, here or on another Mac.
public struct RecentFile: Identifiable, Hashable, Sendable {
    /// Where the file is on this Mac.
    public let url: URL
    /// When the file changed.
    public let changed: Date

    /// The file's location, which no other synced file shares.
    public var id: URL { url }

    /// Creates a recent file.
    public init(url: URL, changed: Date) {
        self.url = url
        self.changed = changed
    }
}
