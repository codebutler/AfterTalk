// NetworkMapGeometry.swift
// AfterTalkClient
//
// World-space geometry produced by `NetworkMapLayoutEngine`.

import Foundation

// MARK: - Orthogonal Geometry & Strict 3-Level Tree Layout Engine

/// Pure 2D point in Network Map world coordinates.
public struct NetworkMapPoint: Equatable, Sendable, Codable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

/// Pure 2D axis-aligned rectangle in Network Map world coordinates.
public struct NetworkMapRect: Equatable, Sendable, Codable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public var minX: Double { x }
    public var minY: Double { y }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }
    public var midX: Double { x + width * 0.5 }
    public var midY: Double { y + height * 0.5 }

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(centerX: Double, centerY: Double, width: Double, height: Double) {
        self.x = centerX - width * 0.5
        self.y = centerY - height * 0.5
        self.width = width
        self.height = height
    }

    /// True if two rects strictly overlap (touching edges without penetration does not overlap).
    public func overlaps(_ other: NetworkMapRect, epsilon: Double = 0.001) -> Bool {
        minX < other.maxX - epsilon
            && maxX > other.minX + epsilon
            && minY < other.maxY - epsilon
            && maxY > other.minY + epsilon
    }

    public func contains(_ point: NetworkMapPoint) -> Bool {
        point.x >= minX && point.x <= maxX && point.y >= minY && point.y <= maxY
    }
}

/// Placed node card with exact world bounding rectangle.
public struct NetworkMapNodeLayout: Identifiable, Equatable, Sendable, Codable {
    public var id: String { node.id }
    public let node: NetworkMapNode
    public let rect: NetworkMapRect

    public init(node: NetworkMapNode, rect: NetworkMapRect) {
        self.node = node
        self.rect = rect
    }
}

/// A dot where a device joins a line on the Network Map.
///
/// Crisp 5x5 pixel square junction/tap dot placed at device tap points along a fabric bus spine
/// and at interior T/cross split junctions along the neutral hub distribution trunk (keeping outer
/// 90° elbows clean).
public struct NetworkMapTapDot: Equatable, Sendable, Codable {
    public let x: Double
    public let y: Double
    public let fabric: NetworkMapFabric
    /// True when this dot sits on the neutral hub distribution trunk (rendered with `trunkColor`).
    public let isTrunk: Bool

    public init(x: Double, y: Double, fabric: NetworkMapFabric, isTrunk: Bool = false) {
        self.x = x
        self.y = y
        self.fabric = fabric
        self.isTrunk = isTrunk
    }
}

/// Routed orthogonal wire segment guaranteed to be strictly horizontal or vertical.
public struct NetworkMapEdgeLayout: Identifiable, Equatable, Sendable, Codable {
    public let id: String
    public let edge: NetworkMapEdge
    public let points: [NetworkMapPoint]
    public let tapStart: Bool

    public init(
        id: String? = nil,
        edge: NetworkMapEdge,
        points: [NetworkMapPoint],
        tapStart: Bool = false
    ) {
        self.id = id ?? edge.id
        self.edge = edge
        self.points = points
        self.tapStart = tapStart
    }

    /// Total polyline arc length in world units.
    public var totalLength: Double {
        guard points.count >= 2 else { return 0 }
        var total = 0.0
        for i in 0..<(points.count - 1) {
            let dx = points[i + 1].x - points[i].x
            let dy = points[i + 1].y - points[i].y
            total += (dx * dx + dy * dy).squareRoot()
        }
        return total
    }

    /// Evaluates a point along the orthogonal polyline at normalized parameter `t ∈ [0, 1]`.
    public func point(atNormalized t: Double) -> NetworkMapPoint {
        guard let first = points.first else { return NetworkMapPoint(x: 0, y: 0) }
        guard points.count >= 2 else { return first }
        let clamped = min(max(t, 0.0), 1.0)
        let targetDist = totalLength * clamped
        var walked = 0.0
        for i in 0..<(points.count - 1) {
            let p0 = points[i]
            let p1 = points[i + 1]
            let dx = p1.x - p0.x
            let dy = p1.y - p0.y
            let segLen = (dx * dx + dy * dy).squareRoot()
            if segLen > 0.0001 && walked + segLen >= targetDist {
                let frac = (targetDist - walked) / segLen
                return NetworkMapPoint(x: p0.x + dx * frac, y: p0.y + dy * frac)
            }
            walked += segLen
        }
        return points.last ?? first
    }
}

/// Complete deterministic layout produced by `NetworkMapLayoutEngine.layout(snapshot:orientation:)`.
public struct NetworkMapLayout: Equatable, Sendable, Codable {
    public let orientation: NetworkMapOrientation
    public let nodes: [NetworkMapNodeLayout]
    public let edges: [NetworkMapEdgeLayout]
    public let tapDots: [NetworkMapTapDot]
    public let pulsePathsByNodeID: [String: [NetworkMapPoint]]
    public let bounds: NetworkMapRect

    public init(
        orientation: NetworkMapOrientation = .topDown,
        nodes: [NetworkMapNodeLayout],
        edges: [NetworkMapEdgeLayout],
        tapDots: [NetworkMapTapDot] = [],
        pulsePathsByNodeID: [String: [NetworkMapPoint]] = [:],
        bounds: NetworkMapRect
    ) {
        self.orientation = orientation
        self.nodes = nodes
        self.edges = edges
        self.tapDots = tapDots
        self.pulsePathsByNodeID = pulsePathsByNodeID
        self.bounds = bounds
    }

    /// Returns the exact 90° orthogonal path from the Level-1 hub to `nodeID` (for packet pulses).
    public func wirePath(fromHubTo nodeID: String) -> [NetworkMapPoint]? {
        pulsePathsByNodeID[nodeID]
    }

    /// Computes the exact shortest 90° orthogonal wire path along the drawn edges between
    /// `fromNodeID` and `toNodeID` by splicing their Hub-rooted paths at their deepest shared
    /// orthogonal junction (handling both exact shared vertices and perpendicular taps branching
    /// off the same horizontal or vertical fabric bus spine).
    ///
    /// - Same-fabric devices (e.g., two Macs sharing an EtherTalk vertical spine or horizontal
    ///   bus row) glide directly along their shared spine (`A -> tapA -> tapB -> B`) without ever
    ///   climbing up to the gateway card or AfterTalk Hub.
    /// - Cross-fabric devices (e.g., local EtherTalk Mac <-> remote P2P peer Mac or LocalTalk Mac)
    ///   splice cleanly through their lowest common junction on the Hub trunk (`A -> gwA -> trunk -> gwB -> B`).
    /// - Returns `nil` if either node has no wire path or `fromNodeID == toNodeID`.
    public func wirePath(fromNodeID: String, toNodeID: String) -> [NetworkMapPoint]? {
        guard fromNodeID != toNodeID else { return nil }
        if fromNodeID == NetworkMapSnapshot.hubNodeID {
            return wirePath(fromHubTo: toNodeID)
        }
        if toNodeID == NetworkMapSnapshot.hubNodeID {
            return wirePath(fromHubTo: fromNodeID).map { Array($0.reversed()) }
        }
        guard let rawA = pulsePathsByNodeID[fromNodeID],
              let rawB = pulsePathsByNodeID[toNodeID] else {
            return nil
        }

        let pathA = NetworkMapLayoutEngine.simplifyOrthogonal(rawA)
        let pathB = NetworkMapLayoutEngine.simplifyOrthogonal(rawB)
        let eps = 0.001
        guard pathA.count >= 2,
              pathB.count >= 2,
              abs(pathA[0].x - pathB[0].x) < eps,
              abs(pathA[0].y - pathB[0].y) < eps else {
            return nil
        }

        // Advance along both Hub-rooted polylines while their current orthogonal segments
        // travel along the exact same axis-aligned ray, stopping at the deepest shared junction.
        var i = 0
        var j = 0
        var cur = pathA[0]

        while i < pathA.count - 1 && j < pathB.count - 1 {
            let nextA = pathA[i + 1]
            let nextB = pathB[j + 1]
            let dxA = nextA.x - cur.x
            let dyA = nextA.y - cur.y
            let dxB = nextB.x - cur.x
            let dyB = nextB.y - cur.y

            let aHoriz = abs(dyA) < eps && abs(dxA) >= eps
            let aVert = abs(dxA) < eps && abs(dyA) >= eps
            let bHoriz = abs(dyB) < eps && abs(dxB) >= eps
            let bVert = abs(dxB) < eps && abs(dyB) >= eps

            let sameHoriz = aHoriz && bHoriz && ((dxA > 0 && dxB > 0) || (dxA < 0 && dxB < 0))
            let sameVert = aVert && bVert && ((dyA > 0 && dyB > 0) || (dyA < 0 && dyB < 0))

            if sameHoriz {
                let lenA = abs(dxA)
                let lenB = abs(dxB)
                let step = min(lenA, lenB)
                let sign = dxA > 0 ? 1.0 : -1.0
                cur = NetworkMapPoint(x: cur.x + sign * step, y: cur.y)
                if abs(lenA - step) < eps { i += 1 }
                if abs(lenB - step) < eps { j += 1 }
            } else if sameVert {
                let lenA = abs(dyA)
                let lenB = abs(dyB)
                let step = min(lenA, lenB)
                let sign = dyA > 0 ? 1.0 : -1.0
                cur = NetworkMapPoint(x: cur.x, y: cur.y + sign * step)
                if abs(lenA - step) < eps { i += 1 }
                if abs(lenB - step) < eps { j += 1 }
            } else {
                break
            }
        }

        var suffixA: [NetworkMapPoint] = [cur]
        if i + 1 < pathA.count {
            suffixA.append(contentsOf: pathA[(i + 1)...])
        }
        var suffixB: [NetworkMapPoint] = [cur]
        if j + 1 < pathB.count {
            suffixB.append(contentsOf: pathB[(j + 1)...])
        }

        let spliced = NetworkMapLayoutEngine.simplifyOrthogonal(Array(suffixA.reversed()) + suffixB)
        return spliced.count >= 2 ? spliced : nil
    }

    /// Evaluates a point along an arbitrary orthogonal polyline at normalized parameter `t ∈ [0, 1]`.
    public static func interpolate(path: [NetworkMapPoint], at t: Double) -> NetworkMapPoint {
        guard let first = path.first else { return NetworkMapPoint(x: 0, y: 0) }
        guard path.count >= 2 else { return first }
        var total = 0.0
        for i in 0..<(path.count - 1) {
            let dx = path[i + 1].x - path[i].x
            let dy = path[i + 1].y - path[i].y
            total += (dx * dx + dy * dy).squareRoot()
        }
        guard total > 0.001 else { return first }
        let clamped = min(max(t, 0.0), 1.0)
        let target = total * clamped
        var walked = 0.0
        for i in 0..<(path.count - 1) {
            let p0 = path[i]
            let p1 = path[i + 1]
            let dx = p1.x - p0.x
            let dy = p1.y - p0.y
            let seg = (dx * dx + dy * dy).squareRoot()
            if seg > 0.0001 && walked + seg >= target {
                let frac = (target - walked) / seg
                return NetworkMapPoint(x: p0.x + dx * frac, y: p0.y + dy * frac)
            }
            walked += seg
        }
        return path.last ?? first
    }
}
