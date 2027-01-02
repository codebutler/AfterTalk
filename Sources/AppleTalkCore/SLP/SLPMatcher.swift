// SLPMatcher.swift
// AppleTalkCore

#if os(WASI)
import FoundationEssentials
#else
import Foundation
#endif
import Utilities

// MARK: - Scope, Service Type & Predicate Matching

/// String normalization, scope matching, wildcard matching, and predicate evaluation per
/// RFC 2165 §5.3–§5.5 and RFC 2608 §6.4 & §8.1.
public enum SLPMatcher {

    /// Normalize an SLP string for comparison per RFC 2608 §6.4 / RFC 2165 §5.5:
    /// trims leading/trailing whitespace, folds internal whitespace runs to a single space,
    /// and lowercases ASCII characters.
    public static func normalize(_ string: String) -> String {
        let trimmed = string.trimmingWhitespace()
        var out = ""
        var prevWasSpace = false
        for ch in trimmed {
            if ch.isWhitespace {
                if !prevWasSpace {
                    out.append(" ")
                    prevWasSpace = true
                }
            } else {
                out.append(ch.lowercased())
                prevWasSpace = false
            }
        }
        return out
    }

    /// Evaluate whether a request's scope list matches a registered service's scopes.
    ///
    /// - **SLPv1 (RFC 2165 §5.3 + RFC 2608 App. A interop):** An unscoped request (`requested.isEmpty`)
    ///   matches unscoped registrations or `"DEFAULT"`; a scoped request matches services registered in
    ///   that scope or unscoped services.
    /// - **SLPv2 (RFC 2608 §6, §8.1, §11.1):** `requested` MUST be non-empty (for non-SA/DA queries)
    ///   and share at least one scope case-insensitively with `registered`.
    public static func scopeMatches(
        requested: [String],
        registered: [String],
        version: SLPVersion
    ) -> Bool {
        let normReg = Set(registered.map(normalize).filter { !$0.isEmpty })
        let normReq = requested.map(normalize).filter { !$0.isEmpty }

        switch version {
        case .v1:
            if normReq.isEmpty {
                return normReg.isEmpty || normReg.contains("default")
            }
            if normReg.isEmpty {
                return true
            }
            return normReq.contains { normReg.contains($0) }

        case .v2:
            guard !normReq.isEmpty else { return false }
            let effectiveReg = normReg.isEmpty ? Set(["default"]) : normReg
            return normReq.contains { effectiveReg.contains($0) }
        }
    }

    /// Normalize a service type string for case-insensitive matching by stripping any optional
    /// `"service:"` prefix and trailing `"://"` or `":"` delimiters.
    public static func canonicalServiceTypeKey(_ raw: String) -> String {
        var s = normalize(raw)
        if s.hasPrefix("service:") {
            s = String(s.dropFirst("service:".count))
        }
        while s.hasSuffix("/") || s.hasSuffix(":") {
            s.removeLast()
        }
        return s
    }

    /// Linear-time case-insensitive wildcard matcher supporting `*` (used for RFC 2608 §8.1/§9.4
    /// substring filters and attribute tag selection lists).
    public static func wildcardMatch(_ value: String, pattern: String) -> Bool {
        let v = Array(normalize(value))
        let p = Array(normalize(pattern))
        var vi = 0
        var pi = 0
        var starIdx = -1
        var matchIdx = 0

        while vi < v.count {
            if pi < p.count && p[pi] == v[vi] {
                vi += 1
                pi += 1
            } else if pi < p.count && p[pi] == "*" {
                starIdx = pi
                matchIdx = vi
                pi += 1
            } else if starIdx != -1 {
                pi = starIdx + 1
                matchIdx += 1
                vi = matchIdx
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" {
            pi += 1
        }
        return pi == p.count
    }

    /// Evaluate an SLPv2 LDAPv3 search filter (RFC 2254 / RFC 2608 §8.1) or SLPv1 `<where>` predicate
    /// (RFC 2165 §5.4) against a service's attributes using the escape syntax for `version`.
    ///
    /// An empty predicate matches every service. Non-empty predicates are parsed by `SLPPredicateParser`
    /// into an AST and evaluated recursively; malformed predicates evaluate to `false`.
    public static func predicateMatches(
        _ predicate: String,
        attributes: [SLPAttribute],
        version: SLPVersion = .v2
    ) -> Bool {
        let trimmed = predicate.trimmingWhitespace()
        guard !trimmed.isEmpty else { return true }
        guard let ast = SLPPredicateParser.parse(trimmed, version: version) else { return false }
        return evaluate(ast, attributes: attributes)
    }

    private static func evaluate(_ node: SLPPredicateNode, attributes: [SLPAttribute]) -> Bool {
        switch node {
        case .and(let children):
            return children.allSatisfy { evaluate($0, attributes: attributes) }
        case .or(let children):
            return children.contains { evaluate($0, attributes: attributes) }
        case .not(let child):
            return !evaluate(child, attributes: attributes)
        case .present(let tag):
            let normTag = normalize(tag)
            return attributes.contains { normalize($0.tag) == normTag }
        case .comparison(let tag, let op, let pattern):
            let normTag = normalize(tag)
            let matchingAttrs = attributes.filter { normalize($0.tag) == normTag }
            guard !matchingAttrs.isEmpty else { return false }
            switch op {
            case .equal, .approx:
                return matchingAttrs.contains { attr in
                    attr.values.contains { pattern.matches($0) }
                }
            case .notEqual:
                return !matchingAttrs.contains { attr in
                    attr.values.contains { pattern.matches($0) }
                }
            case .lessOrEqual, .greaterOrEqual, .lessThan, .greaterThan:
                let targetValue = pattern.plainStringValue
                return matchingAttrs.contains { attr in
                    attr.values.contains { compareValues($0, targetValue, op: op) }
                }
            }
        }
    }

    /// Compare two attribute values numerically if both are 64-bit signed integers (RFC 2608 §5 / RFC 2165 §20.3),
    /// otherwise lexically after SLP string normalization (RFC 2608 §6.4).
    private static func compareValues(_ lhs: String, _ rhs: String, op: SLPPredicateOperator) -> Bool {
        if let li = Int64(lhs.trimmingWhitespace()), let ri = Int64(rhs.trimmingWhitespace()) {
            switch op {
            case .lessOrEqual: return li <= ri
            case .greaterOrEqual: return li >= ri
            case .lessThan: return li < ri
            case .greaterThan: return li > ri
            default: return false
            }
        }
        let nl = normalize(lhs)
        let nr = normalize(rhs)
        switch op {
        case .lessOrEqual: return nl <= nr
        case .greaterOrEqual: return nl >= nr
        case .lessThan: return nl < nr
        case .greaterThan: return nl > nr
        default: return false
        }
    }
}
