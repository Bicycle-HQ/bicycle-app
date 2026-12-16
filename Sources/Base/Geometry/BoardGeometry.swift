#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Board geometry in `Double` on every host (`CGFloat` is `Float` on wasm32); semantics and JSON match CoreGraphics.

public struct BoardPoint: Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public static let zero = BoardPoint(x: 0, y: 0)
}

public struct BoardSize: Hashable, Sendable {
    public var width: Double
    public var height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    public static let zero = BoardSize(width: 0, height: 0)
}

/// `CGRect`'s semantics.
public struct BoardRect: Hashable, Sendable {
    public var origin: BoardPoint
    public var size: BoardSize

    public init(origin: BoardPoint, size: BoardSize) {
        self.origin = origin
        self.size = size
    }

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.init(origin: BoardPoint(x: x, y: y), size: BoardSize(width: width, height: height))
    }

    public static let zero = BoardRect(x: 0, y: 0, width: 0, height: 0)
    /// As `CGRect.null`: the identity for `union`.
    public static let null = BoardRect(x: .infinity, y: .infinity, width: 0, height: 0)
    public static let infinite = BoardRect(x: -Double.greatestFiniteMagnitude / 2, y: -Double.greatestFiniteMagnitude / 2,
                                           width: .greatestFiniteMagnitude, height: .greatestFiniteMagnitude)

    // MARK: Edges (standardized, as CGRect's)

    public var minX: Double { size.width < 0 ? origin.x + size.width : origin.x }
    public var maxX: Double { size.width < 0 ? origin.x : origin.x + size.width }
    public var midX: Double { origin.x + size.width / 2 }
    public var minY: Double { size.height < 0 ? origin.y + size.height : origin.y }
    public var maxY: Double { size.height < 0 ? origin.y : origin.y + size.height }
    public var midY: Double { origin.y + size.height / 2 }
    public var width: Double { abs(size.width) }
    public var height: Double { abs(size.height) }

    public var isNull: Bool { origin.x.isInfinite || origin.y.isInfinite }
    public var isEmpty: Bool { isNull || size.width == 0 || size.height == 0 }
    public var isInfinite: Bool { self == .infinite }

    public var standardized: BoardRect {
        if isNull { return .null }
        return BoardRect(x: minX, y: minY, width: width, height: height)
    }

    // MARK: Derived rects

    public func offsetBy(dx: Double, dy: Double) -> BoardRect {
        if isNull { return self }
        let s = standardized
        return BoardRect(x: s.origin.x + dx, y: s.origin.y + dy, width: s.size.width, height: s.size.height)
    }

    public func insetBy(dx: Double, dy: Double) -> BoardRect {
        if isNull { return self }
        let s = standardized
        let w = s.size.width - 2 * dx
        let h = s.size.height - 2 * dy
        if w < 0 || h < 0 { return .null }
        return BoardRect(x: s.origin.x + dx, y: s.origin.y + dy, width: w, height: h)
    }

    public func union(_ other: BoardRect) -> BoardRect {
        if isNull { return other }
        if other.isNull { return self }
        let x0 = Swift.min(minX, other.minX), y0 = Swift.min(minY, other.minY)
        let x1 = Swift.max(maxX, other.maxX), y1 = Swift.max(maxY, other.maxY)
        return BoardRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    public mutating func formUnion(_ other: BoardRect) {
        self = union(other)
    }

    /// `.null` when none; touching rects overlap in a zero-width rect, as with CGRect.
    public func intersection(_ other: BoardRect) -> BoardRect {
        if isNull || other.isNull { return .null }
        let x0 = Swift.max(minX, other.minX), y0 = Swift.max(minY, other.minY)
        let x1 = Swift.min(maxX, other.maxX), y1 = Swift.min(maxY, other.maxY)
        if x1 < x0 || y1 < y0 { return .null }
        return BoardRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    public mutating func formIntersection(_ other: BoardRect) {
        self = intersection(other)
    }

    /// As CGRect: half-open spans, a zero-length side is a point, so edge-touching rects do not intersect.
    public func intersects(_ other: BoardRect) -> Bool {
        if isNull || other.isNull { return false }
        func overlaps(_ lo1: Double, _ hi1: Double, _ lo2: Double, _ hi2: Double) -> Bool {
            switch (lo1 == hi1, lo2 == hi2) {
            case (true, true): return lo1 == lo2
            case (true, false): return lo1 >= lo2 && lo1 < hi2
            case (false, true): return lo2 >= lo1 && lo2 < hi1
            case (false, false): return Swift.max(lo1, lo2) < Swift.min(hi1, hi2)
            }
        }
        return overlaps(minX, maxX, other.minX, other.maxX) && overlaps(minY, maxY, other.minY, other.maxY)
    }

    /// Half-open, as CGRect.
    public func contains(_ point: BoardPoint) -> Bool {
        if isNull || isEmpty { return false }
        return point.x >= minX && point.x < maxX && point.y >= minY && point.y < maxY
    }

    /// Closed, as CGRect: contains itself, a rect on its edge, and the null rect.
    public func contains(_ rect: BoardRect) -> Bool {
        if rect.isNull { return true }
        if isNull { return false }
        return rect.minX >= minX && rect.maxX <= maxX && rect.minY >= minY && rect.maxY <= maxY
    }
}

// MARK: - Codable (CoreGraphics' unkeyed shape)

extension BoardPoint: Codable {
    public init(from decoder: any Decoder) throws {
        var c = try decoder.unkeyedContainer()
        x = try c.decode(Double.self)
        y = try c.decode(Double.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(x)
        try c.encode(y)
    }
}

extension BoardSize: Codable {
    public init(from decoder: any Decoder) throws {
        var c = try decoder.unkeyedContainer()
        width = try c.decode(Double.self)
        height = try c.decode(Double.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(width)
        try c.encode(height)
    }
}

extension BoardRect: Codable {
    public init(from decoder: any Decoder) throws {
        var c = try decoder.unkeyedContainer()
        origin = try c.decode(BoardPoint.self)
        size = try c.decode(BoardSize.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(origin)
        try c.encode(size)
    }
}

// MARK: - Text (CoreGraphics' format, which traces print)

extension BoardPoint: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "(\(x), \(y))" }
    public var debugDescription: String { description }
}

extension BoardSize: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "(\(width), \(height))" }
    public var debugDescription: String { description }
}

extension BoardRect: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String { "(\(origin.x), \(origin.y), \(size.width), \(size.height))" }
    public var debugDescription: String { description }
}

// MARK: - CoreGraphics boundary (the Mac's views)

#if canImport(CoreGraphics)
extension BoardPoint {
    public init(_ point: CGPoint) { self.init(x: Double(point.x), y: Double(point.y)) }
    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

extension BoardSize {
    public init(_ size: CGSize) { self.init(width: Double(size.width), height: Double(size.height)) }
    public var cgSize: CGSize { CGSize(width: width, height: height) }
}

extension BoardRect {
    public init(_ rect: CGRect) { self.init(origin: BoardPoint(rect.origin), size: BoardSize(rect.size)) }
    public var cgRect: CGRect { CGRect(origin: origin.cgPoint, size: size.cgSize) }
}

extension CGPoint {
    public init(_ point: BoardPoint) { self.init(x: point.x, y: point.y) }
}

extension CGSize {
    public init(_ size: BoardSize) { self.init(width: size.width, height: size.height) }
}

extension CGRect {
    public init(_ rect: BoardRect) { self.init(origin: CGPoint(rect.origin), size: CGSize(rect.size)) }
}
#endif
