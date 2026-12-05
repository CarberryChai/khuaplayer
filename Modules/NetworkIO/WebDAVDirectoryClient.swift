import Foundation

enum WebDAVError: LocalizedError {
    case invalidURL
    case httpError(Int)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .invalidURL: "Invalid WebDAV server URL."
        case .httpError(let code): "Server returned HTTP \(code)."
        case .invalidResponse: "Unexpected WebDAV XML response."
        }
    }
}

struct WebDAVDirectoryClient: Sendable {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func listDirectory(
        url: URL,
        credentials: ServerCredentials
    ) async throws -> [RemoteEntry] {
        var req = URLRequest(url: ensureTrailingSlash(url))
        req.httpMethod = "PROPFIND"
        req.timeoutInterval = 15
        req.setValue("1", forHTTPHeaderField: "Depth")
        req.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if let auth = credentials.httpBasicHeaderValue {
            req.setValue(auth, forHTTPHeaderField: "Authorization")
        }
        req.httpBody = Data(
            """
            <?xml version="1.0" encoding="utf-8" ?>
            <D:propfind xmlns:D="DAV:">
              <D:prop>
                <D:displayname/>
                <D:getcontentlength/>
                <D:getlastmodified/>
                <D:resourcetype/>
              </D:prop>
            </D:propfind>
            """.utf8
        )

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw WebDAVError.invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            throw WebDAVError.httpError(http.statusCode)
        }
        return try Self.parsePropfindXML(data, baseURL: http.url ?? req.url ?? url)
    }

    func makeMediaSource(
        entry: RemoteEntry,
        credentials: ServerCredentials
    ) -> SPMediaSource? {
        guard let fileURL = entry.url else { return nil }
        var headers: [String: String] = [:]
        if let auth = credentials.httpBasicHeaderValue {
            headers["Authorization"] = auth
        }
        return SPMediaSource.httpURL(fileURL, headers: headers.isEmpty ? nil : headers)
    }

    static func parsePropfindXML(_ data: Data, baseURL: URL) throws -> [RemoteEntry] {
        let delegate = PropfindXMLParserDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        guard parser.parse() else {
            throw parser.parserError ?? WebDAVError.invalidResponse
        }

        let normalizedBasePath = normalizeComparablePath(baseURL.path)
        var results: [RemoteEntry] = []
        results.reserveCapacity(delegate.items.count)

        for item in delegate.items {
            guard !item.href.isEmpty else { continue }
            guard let itemURL = resolveHref(item.href, relativeTo: baseURL) else { continue }
            let itemPath = normalizeComparablePath(itemURL.path)
            if itemPath == normalizedBasePath {
                // Skip the requested directory itself returned by Depth: 1.
                continue
            }

            let rawName = item.displayName.isEmpty
                ? itemURL.lastPathComponent
                : item.displayName
            let name = rawName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !name.isEmpty else { continue }

            let finalURL = item.isDirectory ? ensureTrailingSlash(itemURL) : itemURL
            results.append(RemoteEntry(
                id: finalURL.absoluteString,
                name: name,
                path: finalURL.path,
                share: nil,
                url: finalURL,
                isDirectory: item.isDirectory,
                isShareRoot: false,
                size: item.isDirectory ? 0 : item.contentLength,
                modifiedDate: item.lastModified
            ))
        }

        results.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return results
    }

    private func ensureTrailingSlash(_ url: URL) -> URL {
        Self.ensureTrailingSlash(url)
    }

    private static func ensureTrailingSlash(_ url: URL) -> URL {
        if url.absoluteString.hasSuffix("/") { return url }
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if let path = comps?.path, !path.hasSuffix("/") {
            comps?.path = path + "/"
        }
        return comps?.url ?? url
    }

    private static func resolveHref(_ href: String, relativeTo baseURL: URL) -> URL? {
        if let absolute = URL(string: href), absolute.scheme != nil {
            return absolute
        }
        return URL(string: href, relativeTo: baseURL)?.absoluteURL
    }

    private static func normalizeComparablePath(_ path: String) -> String {
        let decoded = path.removingPercentEncoding ?? path
        var trimmed = decoded
        while trimmed.count > 1 && trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }
}

private final class PropfindXMLParserDelegate: NSObject, XMLParserDelegate {
    struct RawItem {
        var href = ""
        var displayName = ""
        var contentLength: Int64 = 0
        var lastModified: Date?
        var isDirectory = false
    }

    private let rfc1123Formatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone(secondsFromGMT: 0)
        df.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return df
    }()

    private let isoFormatter = ISO8601DateFormatter()

    var items: [RawItem] = []
    private var currentItem: RawItem?
    private var currentText = ""
    private var insideResourceType = false

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let local = localName(elementName)
        if local == "response" {
            currentItem = RawItem()
        } else if local == "resourcetype" {
            insideResourceType = true
        } else if local == "collection" && insideResourceType {
            currentItem?.isDirectory = true
        }
        currentText = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText.append(string)
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let local = localName(elementName)
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if local == "response" {
            if let item = currentItem {
                items.append(item)
            }
            currentItem = nil
        } else if local == "resourcetype" {
            insideResourceType = false
        } else if var item = currentItem {
            switch local {
            case "href":
                item.href = text
            case "displayname":
                item.displayName = text
            case "getcontentlength":
                item.contentLength = Int64(text) ?? 0
            case "getlastmodified":
                item.lastModified = rfc1123Formatter.date(from: text)
                    ?? isoFormatter.date(from: text)
            default:
                break
            }
            currentItem = item
        }
        currentText = ""
    }

    private func localName(_ elementName: String) -> String {
        if let idx = elementName.firstIndex(of: ":") {
            return String(elementName[elementName.index(after: idx)...]).lowercased()
        }
        return elementName.lowercased()
    }
}
