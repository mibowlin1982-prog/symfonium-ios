import Foundation

/// Parses WebDAV `PROPFIND` `multistatus` XML responses into `[RemoteFileEntry]`.
/// Supports both `D:`-prefixed and unprefixed `DAV:` namespaces and percent-decodes UTF-8/CJK `href` paths.
public struct PropfindXMLParser: Sendable {
    public init() {}

    /// Parses a WebDAV `PROPFIND` XML payload.
    /// - Parameters:
    ///   - data: Raw XML response body.
    ///   - requestPath: The path that was queried (used to exclude the directory itself on `Depth: 1`).
    ///   - excludeRequestPath: When `true`, omits the entry matching `requestPath`.
    public func parse(
        data: Data,
        requestPath: String,
        excludeRequestPath: Bool = true
    ) throws -> [RemoteFileEntry] {
        let delegate = ParserDelegate(
            requestPath: RemotePathUtilities.normalizePath(requestPath),
            excludeRequestPath: excludeRequestPath
        )
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = false
        parser.delegate = delegate

        guard parser.parse() else {
            let description = parser.parserError?.localizedDescription ?? "Malformed WebDAV XML"
            throw RemoteProviderError.parseError(description)
        }

        return delegate.entries
    }
}

private final class ParserDelegate: NSObject, XMLParserDelegate {
    private struct PendingResponse {
        var href: String = ""
        var displayName: String = ""
        var contentLength: Int64?
        var lastModified: Date?
        var contentType: String?
        var etag: String?
        var isDirectory: Bool = false
    }

    private let normalizedRequestPath: String
    private let excludeRequestPath: Bool
    private(set) var entries: [RemoteFileEntry] = []

    private var currentResponse: PendingResponse?
    private var elementStack: [String] = []
    private var currentText: String = ""
    private var insideResourceType = false

    init(requestPath: String, excludeRequestPath: Bool) {
        self.normalizedRequestPath = requestPath
        self.excludeRequestPath = excludeRequestPath
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = Self.localName(elementName)
        elementStack.append(name)
        currentText = ""

        if name == "response" {
            currentResponse = PendingResponse()
        } else if name == "resourcetype" {
            insideResourceType = true
        } else if name == "collection", insideResourceType {
            currentResponse?.isDirectory = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = Self.localName(elementName)
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)

        if var response = currentResponse {
            switch name {
            case "href":
                response.href = trimmed
            case "displayname":
                response.displayName = trimmed
            case "getcontentlength":
                response.contentLength = Int64(trimmed)
            case "getlastmodified":
                response.lastModified = Self.parseHTTPDate(trimmed)
            case "getcontenttype":
                response.contentType = trimmed.isEmpty ? nil : trimmed
            case "getetag":
                response.etag = trimmed.isEmpty ? nil : trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            case "resourcetype":
                insideResourceType = false
            case "response":
                if let entry = buildEntry(from: response) {
                    if !excludeRequestPath || entry.path != normalizedRequestPath {
                        entries.append(entry)
                    }
                }
                currentResponse = nil
                elementStack.removeLast()
                currentText = ""
                return
            default:
                break
            }
            currentResponse = response
        }

        if !elementStack.isEmpty {
            elementStack.removeLast()
        }
        currentText = ""
    }

    private func buildEntry(from response: PendingResponse) -> RemoteFileEntry? {
        guard !response.href.isEmpty else { return nil }

        let extractedPath: String
        if let url = URL(string: response.href), url.scheme != nil {
            extractedPath = RemotePathUtilities.percentDecodePath(url.path)
        } else if let schemeRange = response.href.range(of: "://") {
            let afterScheme = response.href[schemeRange.upperBound...]
            if let slashIndex = afterScheme.firstIndex(of: "/") {
                extractedPath = RemotePathUtilities.percentDecodePath(String(afterScheme[slashIndex...]))
            } else {
                extractedPath = "/"
            }
        } else {
            extractedPath = RemotePathUtilities.percentDecodePath(response.href)
        }

        let normalizedPath = RemotePathUtilities.normalizePath(extractedPath)
        let fallbackName = (normalizedPath as NSString).lastPathComponent
        let entryName = response.displayName.isEmpty
            ? (fallbackName.isEmpty ? "/" : fallbackName)
            : response.displayName

        return RemoteFileEntry(
            name: entryName,
            path: normalizedPath,
            isDirectory: response.isDirectory,
            size: response.isDirectory ? nil : response.contentLength,
            modifiedAt: response.lastModified,
            contentType: response.contentType,
            etag: response.etag
        )
    }

    private static func localName(_ elementName: String) -> String {
        if let colonIndex = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: colonIndex)...]).lowercased()
        }
        return elementName.lowercased()
    }

    private static func parseHTTPDate(_ value: String) -> Date? {
        guard !value.isEmpty else { return nil }

        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy"
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: value) {
                return date
            }
        }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = isoFormatter.date(from: value) {
            return date
        }
        isoFormatter.formatOptions = [.withInternetDateTime]
        return isoFormatter.date(from: value)
    }
}
