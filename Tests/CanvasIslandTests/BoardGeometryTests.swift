#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Foundation
import Testing
@testable import Base

/// Base's Double geometry (`BoardPoint`, `BoardSize`, `BoardRect`): its JSON
/// is CoreGraphics' JSON, and its numbers are the same on the Mac and under
/// wasmtime. Runs in both (Packages/BicycleCore/Tests/PortableTests).
@Suite("Board geometry")
struct BoardGeometryTests {

    private func json<T: Encodable>(_ value: T) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }

    // MARK: - Golden JSON (CoreGraphics' unkeyed shape)

    @Test("a point, a size and a rect encode as CoreGraphics' arrays")
    func goldenEncoding() throws {
        #expect(try json(BoardPoint(x: 309.27, y: -2)) == "[309.27,-2]")
        #expect(try json(BoardSize(width: 41.46, height: 2)) == "[41.46,2]")
        #expect(try json(BoardRect(x: 1.5, y: 2, width: 3, height: 4.25)) == "[[1.5,2],[3,4.25]]")
        #expect(try json(BoardRect.zero) == "[[0,0],[0,0]]")
        #expect(try json([BoardPoint(x: 0.1, y: 0.2)]) == "[[0.1,0.2]]")
    }

    @Test("JSON CoreGraphics wrote on the Mac decodes to the same values")
    func goldenDecoding() throws {
        let decoder = JSONDecoder()
        #expect(try decoder.decode(BoardPoint.self, from: Data("[309.27,-2]".utf8)) == BoardPoint(x: 309.27, y: -2))
        #expect(try decoder.decode(BoardSize.self, from: Data("[41.46,2]".utf8)) == BoardSize(width: 41.46, height: 2))
        #expect(try decoder.decode(BoardRect.self, from: Data("[[1.5,2],[3,4.25]]".utf8))
                == BoardRect(x: 1.5, y: 2, width: 3, height: 4.25))
        #expect(throws: (any Error).self) { try decoder.decode(BoardRect.self, from: Data(#"{"x":1}"#.utf8)) }
    }

    @Test("decimal coordinates keep their digits: no Float rounding on any host")
    func noFloatRounding() throws {
        let rect = BoardRect(x: 309.27, y: 127.5, width: 41.46, height: 25)
        #expect(rect.minX == 309.27)
        #expect(rect.width == 41.46)
        #expect(try json(rect.offsetBy(dx: 0, dy: 0)) == "[[309.27,127.5],[41.46,25]]")
    }

    // MARK: - Semantics (CoreGraphics' edge cases)

    @Test("null, union, intersection and touching edges behave as CGRect's")
    func edgeCases() {
        let a = BoardRect(x: 0, y: 0, width: 10, height: 10)
        let b = BoardRect(x: 10, y: 0, width: 10, height: 10)
        #expect(!a.intersects(b))
        #expect(a.intersection(b) == BoardRect(x: 10, y: 0, width: 0, height: 10))
        #expect(a.intersection(BoardRect(x: 20, y: 0, width: 1, height: 1)).isNull)
        #expect(BoardRect.null.union(a) == a)
        #expect(a.union(.null) == a)
        #expect(BoardRect.null.isEmpty)
        #expect(BoardRect.zero.union(b) == BoardRect(x: 0, y: 0, width: 20, height: 10))
        #expect(a.insetBy(dx: 6, dy: 6).isNull)
        #expect(a.contains(BoardPoint(x: 0, y: 0)))
        #expect(!a.contains(BoardPoint(x: 10, y: 5)))
        let negative = BoardRect(x: 10, y: 10, width: -5, height: -5)
        #expect(negative.minX == 5 && negative.maxX == 10 && negative.width == 5)
        #expect(negative.standardized == BoardRect(x: 5, y: 5, width: 5, height: 5))
        #expect(BoardRect.infinite.isInfinite && !a.isInfinite)
        #expect("\(a)" == "(0.0, 0.0, 10.0, 10.0)")
    }

    #if canImport(CoreGraphics)
    // MARK: - Parity with CoreGraphics (Mac only)

    /// Rects drawn from a small grid of values so touching edges, zero and
    /// negative sizes, and the null rect all come up often.
    private static func rects() -> [BoardRect] {
        let positions: [Double] = [-3.5, 0, 2, 10, 309.27]
        let sizes: [Double] = [-4, 0, 2, 8, 41.46]
        var out: [BoardRect] = [.null, .zero]
        for x in positions { for y in positions.prefix(3) { for w in sizes { for h in sizes.suffix(3) {
            out.append(BoardRect(x: x, y: y, width: w, height: h))
        } } } }
        return out
    }

    @Test("every member computes what CoreGraphics computes")
    func parityWithCoreGraphics() throws {
        let rects = Self.rects()
        let points = [BoardPoint(x: 0, y: 0), BoardPoint(x: 2, y: 2), BoardPoint(x: 10, y: 1), BoardPoint(x: 309.27, y: 0)]
        var mismatches: [String] = []
        func check<T: Equatable>(_ what: String, _ ours: T, _ theirs: T) {
            if ours != theirs { mismatches.append(what) }
        }
        for r in rects {
            let c = r.cgRect
            check("minX \(r)", r.minX, Double(c.minX)); check("maxX \(r)", r.maxX, Double(c.maxX))
            check("midX \(r)", r.midX, Double(c.midX)); check("minY \(r)", r.minY, Double(c.minY))
            check("maxY \(r)", r.maxY, Double(c.maxY)); check("midY \(r)", r.midY, Double(c.midY))
            check("width \(r)", r.width, Double(c.width)); check("height \(r)", r.height, Double(c.height))
            check("isNull \(r)", r.isNull, c.isNull); check("isEmpty \(r)", r.isEmpty, c.isEmpty)
            check("isInfinite \(r)", r.isInfinite, c.isInfinite)
            check("standardized \(r)", r.standardized, BoardRect(c.standardized))
            check("offsetBy \(r)", r.offsetBy(dx: 1.5, dy: -2), BoardRect(c.offsetBy(dx: 1.5, dy: -2)))
            for (dx, dy) in [(1.0, 1.0), (-1.0, 2.0), (3.0, 0.0)] {
                check("insetBy \(r) \(dx)", r.insetBy(dx: dx, dy: dy), BoardRect(c.insetBy(dx: dx, dy: dy)))
            }
            for p in points { check("contains \(r) \(p)", r.contains(p), c.contains(p.cgPoint)) }
            for s in rects where s.origin.y == 0 || s.isNull {
                let d = s.cgRect
                check("union \(r) \(s)", r.union(s), BoardRect(c.union(d)))
                check("intersection \(r) \(s)", r.intersection(s), BoardRect(c.intersection(d)))
                check("intersects \(r) \(s)", r.intersects(s), c.intersects(d))
                check("containsRect \(r) \(s)", r.contains(s), c.contains(d))
            }
            check("description \(r)", r.description, "\(c)")
        }
        #expect(mismatches.isEmpty, "\(mismatches.prefix(20))")
    }

    @Test("JSON is byte for byte what CoreGraphics' Codable writes")
    func encodingParityWithCoreGraphics() throws {
        for r in Self.rects() where !r.isNull {
            #expect(try json(r) == json(r.cgRect))
            #expect(try json(r.origin) == json(r.origin.cgPoint))
            #expect(try json(r.size) == json(r.size.cgSize))
            #expect(try JSONDecoder().decode(BoardRect.self, from: JSONEncoder().encode(r.cgRect)) == r)
        }
    }
    #endif
}
