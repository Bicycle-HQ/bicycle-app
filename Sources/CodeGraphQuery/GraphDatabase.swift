import Foundation
import SQLite3

/// Reals and blobs do not occur in graph.sqlite.
public enum GraphValue: Equatable, Hashable, Sendable {
    case int(Int64)
    case text(String)
    case null

    var int: Int { if case .int(let v) = self { return Int(v) }; return 0 }
    var string: String? {
        switch self {
        case .text(let s): return s
        case .int(let v): return String(v)
        case .null: return nil
        }
    }
    var isNull: Bool { self == .null }
}

public struct GraphRow: Sendable {
    let columns: [String: Int]
    let values: [GraphValue]

    subscript(_ name: String) -> GraphValue { columns[name].map { values[$0] } ?? .null }
    subscript(_ index: Int) -> GraphValue { values[index] }
    func int(_ name: String) -> Int { self[name].int }
    func text(_ name: String) -> String? { self[name].string }
    /// For columns that are NOT NULL in the schema.
    func str(_ name: String) -> String { self[name].string ?? "" }
}

public struct GraphError: Error, CustomStringConvertible {
    public let description: String
}

/// Opened as an immutable file (`mode=ro&immutable=1`).
public final class GraphDatabase {
    private var handle: OpaquePointer?

    public init(path: String) throws {
        var escaped = ""
        for ch in path.unicodeScalars {
            switch ch {
            case "%": escaped += "%25"
            case "?": escaped += "%3F"
            case "#": escaped += "%23"
            default: escaped.unicodeScalars.append(ch)
            }
        }
        let uri = "file:\(escaped)?mode=ro&immutable=1"
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        if sqlite3_open_v2(uri, &handle, flags, nil) != SQLITE_OK {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close(handle)
            handle = nil
            throw GraphError(description: message)
        }
    }

    deinit { sqlite3_close(handle) }

    public func rows(_ sql: String, _ args: [GraphValue] = []) throws -> [GraphRow] {
        var result: [GraphRow] = []
        try each(sql, args) { result.append($0) }
        return result
    }

    public func each(_ sql: String, _ args: [GraphValue] = [], _ body: (GraphRow) throws -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw GraphError(description: String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, arg) in args.enumerated() {
            let index = Int32(i + 1)
            switch arg {
            case .int(let v): sqlite3_bind_int64(stmt, index, v)
            case .text(let s): sqlite3_bind_text(stmt, index, s, -1, transient)
            case .null: sqlite3_bind_null(stmt, index)
            }
        }
        let count = Int(sqlite3_column_count(stmt))
        var columns: [String: Int] = [:]
        for i in 0..<count {
            let name = String(cString: sqlite3_column_name(stmt, Int32(i)))
            if columns[name] == nil { columns[name] = i }
        }
        while true {
            let step = sqlite3_step(stmt)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw GraphError(description: String(cString: sqlite3_errmsg(handle))) }
            var values: [GraphValue] = []
            values.reserveCapacity(count)
            for i in 0..<count {
                let c = Int32(i)
                switch sqlite3_column_type(stmt, c) {
                case SQLITE_NULL: values.append(.null)
                case SQLITE_INTEGER: values.append(.int(sqlite3_column_int64(stmt, c)))
                case SQLITE_FLOAT: values.append(.int(Int64(sqlite3_column_double(stmt, c))))
                default:
                    if let text = sqlite3_column_text(stmt, c) {
                        values.append(.text(String(cString: text)))
                    } else {
                        values.append(.null)
                    }
                }
            }
            try body(GraphRow(columns: columns, values: values))
        }
    }

    public func scalar(_ sql: String, _ args: [GraphValue] = []) throws -> Int {
        try rows(sql, args).first?[0].int ?? 0
    }
}
