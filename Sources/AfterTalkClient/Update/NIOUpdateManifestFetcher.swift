// NIOUpdateManifestFetcher.swift
// AfterTalkClient
//
// SwiftNIO + NIOSSL HTTPS GET client for `latest.json` on Linux (and compiled on
// macOS so loopback tests exercise the exact Linux wire path). Avoids
// FoundationNetworking/libcurl so `--static-swift-stdlib` release binaries have
// zero extra runtime dependencies.
//
// GitHub serves `releases/latest/download/latest.json` as a chain of `302 Found`
// redirects (github.com → release asset → objects.githubusercontent.com), so this
// client follows up to 5 redirects per RFC 9110 §15.4 (resolving relative
// `Location` values against the request URI per RFC 9110 §10.2.2 / RFC 3986 §5).

#if !os(WASI)
public import Foundation
import OneShotHTTP

/// Cross-platform HTTP(S) `GET` fetcher with redirect following and a 1 MiB body cap.
public struct NIOUpdateManifestFetcher: UpdateManifestFetching {
    /// Maximum redirects followed before failing (browsers typically allow ~20; GitHub needs 2).
    public static let maxRedirects = 5

    public init() {}

    public func fetch(_ url: URL, timeoutSeconds: Int) async throws -> Data {
        var current = url
        for _ in 0...Self.maxRedirects {
            let response = try await Self.performGET(current, timeoutSeconds: timeoutSeconds)
            switch response.status {
            case 200...299:
                return response.body
            case 301, 302, 303, 307, 308:
                // RFC 9110 §15.4: follow the Location target (relative references allowed).
                guard let location = response.location,
                      let next = URL(string: location, relativeTo: current)?.absoluteURL else {
                    throw UpdateFetchError.httpStatus(response.status)
                }
                // The manifest says what to download, so it must not start to travel unprotected.
                guard next.scheme?.lowercased() == "https" || current.scheme?.lowercased() != "https" else {
                    throw UpdateFetchError.unsupportedURL(next.absoluteString)
                }
                current = next
            default:
                throw UpdateFetchError.httpStatus(response.status)
            }
        }
        throw UpdateFetchError.tooManyRedirects
    }

    private static func performGET(_ url: URL, timeoutSeconds: Int) async throws -> OneShotHTTPClient.Response {
        do {
            return try await OneShotHTTPClient.send(
                .get, to: url,
                headers: [("Accept", "application/json")],
                timeoutSeconds: timeoutSeconds, responseBody: .keep(maxBytes: maxManifestBytes)
            )
        } catch .invalidURL(let url) {
            throw UpdateFetchError.unsupportedURL(url)
        } catch .responseTooLarge {
            throw UpdateFetchError.responseTooLarge
        } catch {
            throw UpdateFetchError.offline(error.localizedDescription)
        }
    }
}
#endif
