//
//  GPXParser.swift
//  PathChanger
//
//  GPX file parsing and creation for route import/export
//

import Darwin
import Foundation

// MARK: - GPX Data Models

/// Represents a parsed GPX file
struct GPXFile: Identifiable, Codable {
    let id: UUID
    var name: String
    var description: String?
    var author: String?
    var time: Date?
    var waypoints: [GPXWaypoint]
    var tracks: [GPXTrack]
    var routes: [GPXRoute]

    init(
        id: UUID = UUID(),
        name: String,
        description: String? = nil,
        author: String? = nil,
        time: Date? = nil,
        waypoints: [GPXWaypoint] = [],
        tracks: [GPXTrack] = [],
        routes: [GPXRoute] = []
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.author = author
        self.time = time
        self.waypoints = waypoints
        self.tracks = tracks
        self.routes = routes
    }

    /// All coordinates from tracks and routes
    var allCoordinates: [LocationCoordinate] {
        var coords: [LocationCoordinate] = []
        for track in tracks {
            for segment in track.segments {
                coords.append(contentsOf: segment.points.map { $0.coordinate })
            }
        }
        for route in routes {
            coords.append(contentsOf: route.points.map { $0.coordinate })
        }
        return coords
    }

    /// Total number of points
    var totalPoints: Int {
        let trackPoints = tracks.reduce(0) { $0 + $1.segments.reduce(0) { $0 + $1.points.count } }
        let routePoints = routes.reduce(0) { $0 + $1.points.count }
        return waypoints.count + trackPoints + routePoints
    }

    /// Calculate total distance in meters via the single geodesy source (`Geo`, BL-019).
    var totalDistance: Double {
        Geo.totalDistance(of: allCoordinates)
    }
}

/// A waypoint in GPX
struct GPXWaypoint: Identifiable, Codable {
    let id: UUID
    var coordinate: LocationCoordinate
    var name: String?
    var description: String?
    var elevation: Double?
    var time: Date?
    var symbol: String?

    init(
        id: UUID = UUID(),
        coordinate: LocationCoordinate,
        name: String? = nil,
        description: String? = nil,
        elevation: Double? = nil,
        time: Date? = nil,
        symbol: String? = nil
    ) {
        self.id = id
        self.coordinate = coordinate
        self.name = name
        self.description = description
        self.elevation = elevation
        self.time = time
        self.symbol = symbol
    }
}

/// A track in GPX (collection of track segments)
struct GPXTrack: Identifiable, Codable {
    let id: UUID
    var name: String?
    var description: String?
    var segments: [GPXTrackSegment]

    init(id: UUID = UUID(), name: String? = nil, description: String? = nil, segments: [GPXTrackSegment] = []) {
        self.id = id
        self.name = name
        self.description = description
        self.segments = segments
    }
}

/// A track segment (continuous GPS track)
struct GPXTrackSegment: Identifiable, Codable {
    let id: UUID
    var points: [GPXTrackPoint]

    init(id: UUID = UUID(), points: [GPXTrackPoint] = []) {
        self.id = id
        self.points = points
    }
}

/// A point in a track segment
struct GPXTrackPoint: Identifiable, Codable {
    let id: UUID
    var coordinate: LocationCoordinate
    var elevation: Double?
    var time: Date?

    init(id: UUID = UUID(), coordinate: LocationCoordinate, elevation: Double? = nil, time: Date? = nil) {
        self.id = id
        self.coordinate = coordinate
        self.elevation = elevation
        self.time = time
    }
}

/// A route in GPX (planned route, not recorded track)
struct GPXRoute: Identifiable, Codable {
    let id: UUID
    var name: String?
    var description: String?
    var points: [GPXRoutePoint]

    init(id: UUID = UUID(), name: String? = nil, description: String? = nil, points: [GPXRoutePoint] = []) {
        self.id = id
        self.name = name
        self.description = description
        self.points = points
    }
}

/// A point in a route
struct GPXRoutePoint: Identifiable, Codable {
    let id: UUID
    var coordinate: LocationCoordinate
    var name: String?
    var elevation: Double?

    init(id: UUID = UUID(), coordinate: LocationCoordinate, name: String? = nil, elevation: Double? = nil) {
        self.id = id
        self.coordinate = coordinate
        self.name = name
        self.elevation = elevation
    }
}

// MARK: - GPX Parser Error

enum GPXParserError: Error, LocalizedError {
    case invalidData
    case parseError(String)
    case emptyFile
    case unsupportedVersion
    case fileTooLarge(bytes: Int, limit: Int)
    case tooManyPoints(limit: Int)
    case invalidCoordinate(element: String, line: Int, reason: String)
    case notRegularFile

    var errorDescription: String? {
        switch self {
        case .invalidData: return "Invalid GPX data"
        case .parseError(let msg): return "GPX parse error: \(msg)"
        case .emptyFile: return "GPX file contains no tracks or routes"
        case .unsupportedVersion: return "Unsupported GPX version"
        case .fileTooLarge(let bytes, let limit):
            let formatter = ByteCountFormatter()
            formatter.countStyle = .file
            return "GPX file is too large (\(formatter.string(fromByteCount: Int64(bytes))); " +
                "the limit is \(formatter.string(fromByteCount: Int64(limit))))"
        case .tooManyPoints(let limit):
            return "GPX file has more than \(limit) points"
        case .invalidCoordinate(let element, let line, let reason):
            return "Invalid coordinate in <\(element)> on line \(line): \(reason)"
        case .notRegularFile: return "GPX path is not a regular file"
        }
    }
}

// MARK: - GPX Parser

/// Parser for GPX files using streaming XMLParser delegate pattern
/// Memory-efficient: processes XML elements incrementally without loading entire DOM
class GPXParser: NSObject {
    /// Largest GPX file read (audit R5: the whole file used to be read with no limit).
    /// Checked from the file's size before reading, and again on the bytes read.
    static let maximumFileBytes = 20 * 1024 * 1024
    /// Most points (waypoints, track and route points together) one file may hold;
    /// parsing stops at the first point past it.
    static let maximumPointCount = 200_000
    /// Largest single text element kept (name, desc, author, time, ele): bounded so a
    /// hostile document cannot grow memory without limit (F-16).
    static let maximumTextLength = 65_536
    /// Deepest XML nesting accepted; legitimate GPX nests a handful of levels (F-16).
    static let maximumElementDepth = 256
    /// Placeholder name used when the document carries no `<name>` element, so
    /// callers can tell "no name supplied" apart from a real embedded name.
    static let defaultName = "Untitled"
    let maximumFileBytes: Int
    let maximumPointCount: Int
    private var pointCount = 0

    init(maximumFileBytes: Int = GPXParser.maximumFileBytes, maximumPointCount: Int = GPXParser.maximumPointCount) {
        self.maximumFileBytes = maximumFileBytes
        self.maximumPointCount = maximumPointCount
        super.init()
    }

    private var currentGPX: GPXFile?

    /// Track parsing statistics for performance monitoring
    private(set) var parseStats: ParseStatistics?

    struct ParseStatistics {
        let pointCount: Int
        let parseTimeMs: Double
        let peakMemoryBytes: Int64
    }
    private var currentTrack: GPXTrack?
    private var currentSegment: GPXTrackSegment?
    private var currentRoute: GPXRoute?
    private var currentElement: String = ""
    /// Open elements, outermost first: a text element is assigned by the element it is in
    /// (audit R6: an unscoped </name> put the metadata author's name into the title, and a
    /// route point's name into the route's).
    private var elementStack: [String] = []
    private var currentAttributes: [String: String] = [:]
    private var currentText: String = ""
    /// Length of `currentText`; kept separately so the cap check is O(1) per chunk (F-16).
    private var currentTextLength = 0
    private var hasExplicitMetadataName = false
    private var parseError: Error?

    // ISO8601 date formatters for GPX timestamps (primary with fractional seconds, fallback without)
    private lazy var dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private lazy var dateFormatterFallback: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private func parseTimestamp(_ text: String) -> Date? {
        // Try primary formatter (with fractional seconds)
        if let date = dateFormatter.date(from: text) {
            return date
        }
        // Fallback to standard ISO8601 without fractional seconds
        if let date = dateFormatterFallback.date(from: text) {
            return date
        }
        // Log warning for malformed timestamp
        Logger.debug("Malformed GPX timestamp ignored: \(text)", category: .general)
        return nil
    }

    /// Parse GPX data from Data using streaming XMLParser
    /// - Parameter data: GPX file data
    /// - Returns: Parsed GPXFile
    /// - Note: Uses XMLParser delegate pattern for memory-efficient streaming parse
    func parse(data: Data) throws -> GPXFile {
        guard !data.isEmpty else {
            throw GPXParserError.invalidData
        }
        guard data.count <= maximumFileBytes else {
            throw GPXParserError.fileTooLarge(bytes: data.count, limit: maximumFileBytes)
        }

        let startTime = CFAbsoluteTimeGetCurrent()
        let startMemory = getMemoryUsage()

        currentGPX = GPXFile(name: GPXParser.defaultName)
        currentTrack = nil
        currentSegment = nil
        currentRoute = nil
        currentElement = ""
        currentText = ""
        currentTextLength = 0
        hasExplicitMetadataName = false
        elementStack = []
        parseError = nil
        pointCount = 0

        let parser = XMLParser(data: data)
        parser.delegate = self
        // Security: Disable external entity resolution to prevent XXE attacks
        parser.shouldResolveExternalEntities = false

        if parser.parse() {
            guard let gpx = currentGPX else {
                throw GPXParserError.parseError("Failed to create GPX object")
            }

            if gpx.tracks.isEmpty && gpx.routes.isEmpty && gpx.waypoints.isEmpty {
                throw GPXParserError.emptyFile
            }

            // Record parsing statistics
            let endTime = CFAbsoluteTimeGetCurrent()
            let endMemory = getMemoryUsage()
            parseStats = ParseStatistics(
                pointCount: gpx.totalPoints,
                parseTimeMs: (endTime - startTime) * 1000,
                peakMemoryBytes: max(0, endMemory - startMemory)
            )

            return gpx
        } else {
            throw parseError ?? GPXParserError.parseError("Unknown parse error")
        }
    }

    /// Get current memory usage for performance monitoring
    private func getMemoryUsage() -> Int64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int64(info.resident_size) : 0
    }

    /// Parse GPX from file URL. A file over `maximumFileBytes` is refused from its size,
    /// before it is read; the read itself stops one byte past the limit (a file that grew
    /// meanwhile is refused too).
    func parse(fileURL: URL) throws -> GPXFile {
        guard fileURL.isFileURL else {
            throw GPXParserError.notRegularFile
        }
        // Open non-blocking + O_CLOEXEC and fstat the opened descriptor so a local path
        // swap to a FIFO or device cannot block or bypass the regular-file check (F-16 / BL-019).
        let descriptor = Darwin.open(fileURL.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOENT)
        }
        var fileStat = stat()
        guard fstat(descriptor, &fileStat) == 0, (fileStat.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(descriptor)
            throw GPXParserError.notRegularFile
        }
        let size = Int(fileStat.st_size)
        if size > maximumFileBytes {
            Darwin.close(descriptor)
            throw GPXParserError.fileTooLarge(bytes: size, limit: maximumFileBytes)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumFileBytes + 1) ?? Data()
        guard data.count <= maximumFileBytes else {
            throw GPXParserError.fileTooLarge(bytes: max(size, data.count), limit: maximumFileBytes)
        }
        var gpx = try parse(data: data)
        if !hasExplicitMetadataName || gpx.name.isEmpty {
            gpx.name = fileURL.deletingPathExtension().lastPathComponent
        }
        return gpx
    }

    /// Parse GPX from string
    func parse(string: String) throws -> GPXFile {
        guard let data = string.data(using: .utf8) else {
            throw GPXParserError.invalidData
        }
        return try parse(data: data)
    }
}

// MARK: - XMLParser Delegate

extension GPXParser: XMLParserDelegate {
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        currentElement = elementName.lowercased()
        elementStack.append(currentElement)
        currentAttributes = attributeDict
        currentText = ""
        currentTextLength = 0

        // Legitimate GPX nests a handful of levels; deeper input is refused before the
        // stack or any per-element state can grow without bound (F-16).
        guard elementStack.count <= Self.maximumElementDepth else {
            parseError = GPXParserError.parseError(
                "XML nesting exceeds \(Self.maximumElementDepth) levels")
            parser.abortParsing()
            return
        }

        switch currentElement {
        case "gpx":
            break

        case "wpt":
            if let coordinate = acceptPoint(attributeDict, parser: parser) {
                currentGPX?.waypoints.append(GPXWaypoint(coordinate: coordinate))
            }

        case "trk":
            currentTrack = GPXTrack()

        case "trkseg":
            currentSegment = GPXTrackSegment()

        case "trkpt":
            if let coordinate = acceptPoint(attributeDict, parser: parser) {
                currentSegment?.points.append(GPXTrackPoint(coordinate: coordinate))
            }

        case "rte":
            currentRoute = GPXRoute()

        case "rtept":
            if let coordinate = acceptPoint(attributeDict, parser: parser) {
                currentRoute?.points.append(GPXRoutePoint(coordinate: coordinate))
            }

        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        // Text accumulation stops at maximumTextLength: the kept prefix is enough for
        // name/desc/author and a hostile element cannot grow memory without limit (F-16).
        let remaining = Self.maximumTextLength - currentTextLength
        guard remaining > 0 else { return }
        if string.count <= remaining {
            currentText += string
            currentTextLength += string.count
        } else {
            currentText += string.prefix(remaining)
            currentTextLength = Self.maximumTextLength
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        let element = elementName.lowercased()
        if elementStack.last == element { elementStack.removeLast() }
        // The element this one is in: <name> in <metadata> is the title, in <author> the
        // author, in <wpt>/<trk>/<rte>/<rtept> that item's name.
        let parent = elementStack.last ?? ""
        let grandparent = elementStack.dropLast().last ?? ""

        switch element {
        case "name":
            switch parent {
            case "metadata", "gpx":
                recordMetadataName(text)
            case "author" where grandparent == "metadata":
                currentGPX?.author = text
            case "wpt":
                if let index = lastWaypointIndex { currentGPX?.waypoints[index].name = text }
            case "trk":
                currentTrack?.name = text
            case "rte":
                currentRoute?.name = text
            case "rtept":
                if let lastIndex = currentRoute?.points.indices.last {
                    currentRoute?.points[lastIndex].name = text
                }
            default:
                break
            }

        case "desc":
            switch parent {
            case "metadata", "gpx":
                currentGPX?.description = text
            case "wpt":
                if let index = lastWaypointIndex { currentGPX?.waypoints[index].description = text }
            case "trk":
                currentTrack?.description = text
            case "rte":
                currentRoute?.description = text
            default:
                break
            }

        case "author":
            // GPX 1.0: a text <author> under <gpx>. GPX 1.1's <author> holds a <name>
            // (read above) and has no text of its own, so it must not overwrite it.
            if parent == "gpx", !text.isEmpty {
                currentGPX?.author = text
            }

        case "time":
            if let date = parseTimestamp(text) {
                switch parent {
                case "trkpt":
                    if let lastIndex = currentSegment?.points.indices.last {
                        currentSegment?.points[lastIndex].time = date
                    }
                case "wpt":
                    if let index = lastWaypointIndex { currentGPX?.waypoints[index].time = date }
                case "metadata", "gpx":
                    currentGPX?.time = date
                default:
                    break
                }
            }

        case "ele":
            if let elevation = Double(text), elevation.isFinite {
                switch parent {
                case "trkpt":
                    if let lastIndex = currentSegment?.points.indices.last {
                        currentSegment?.points[lastIndex].elevation = elevation
                    }
                case "rtept":
                    if let lastIndex = currentRoute?.points.indices.last {
                        currentRoute?.points[lastIndex].elevation = elevation
                    }
                case "wpt":
                    if let index = lastWaypointIndex { currentGPX?.waypoints[index].elevation = elevation }
                default:
                    break
                }
            }

        case "trkseg":
            if let segment = currentSegment {
                currentTrack?.segments.append(segment)
            }
            currentSegment = nil

        case "trk":
            if let track = currentTrack {
                currentGPX?.tracks.append(track)
            }
            currentTrack = nil

        case "rte":
            if let route = currentRoute {
                currentGPX?.routes.append(route)
            }
            currentRoute = nil

        default:
            break
        }

        currentText = ""
        currentTextLength = 0
    }

    private func recordMetadataName(_ text: String) {
        guard !text.isEmpty else { return }
        currentGPX?.name = text
        hasExplicitMetadataName = true
    }

    private var lastWaypointIndex: Int? {
        currentGPX?.waypoints.indices.last
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        // A refusal (too many points, an invalid coordinate) aborted the parse: keep it,
        // not the parser's own "aborted" error.
        guard self.parseError == nil else { return }
        self.parseError = GPXParserError.parseError(parseError.localizedDescription)
    }

    /// Counts a point element (`wpt`, `trkpt`, `rtept`) and returns its coordinate. Past
    /// `maximumPointCount`, or with a latitude or longitude that is missing, not a number,
    /// not finite or out of range, the parse stops with an error naming the element and
    /// its line; nothing is imported.
    private func acceptPoint(_ attributes: [String: String], parser: XMLParser) -> LocationCoordinate? {
        guard parseError == nil else { return nil }
        pointCount += 1
        guard pointCount <= maximumPointCount else {
            return refuse(GPXParserError.tooManyPoints(limit: maximumPointCount), parser: parser)
        }
        let element = currentElement
        let line = parser.lineNumber
        func value(_ key: String, _ name: String, range: ClosedRange<Double>) -> Result<Double, GPXParserError> {
            guard let raw = attributes[key] else {
                return .failure(.invalidCoordinate(element: element, line: line, reason: "the \(name) (\(key)) is missing"))
            }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let number = Double(text) else {
                return .failure(.invalidCoordinate(element: element, line: line, reason: "the \(name) '\(raw)' is not a number"))
            }
            guard number.isFinite else {
                return .failure(.invalidCoordinate(element: element, line: line, reason: "the \(name) '\(raw)' is not finite"))
            }
            guard range.contains(number) else {
                let bounds = "\(Int(range.lowerBound))...\(Int(range.upperBound))"
                return .failure(.invalidCoordinate(element: element, line: line, reason: "the \(name) \(raw) is outside \(bounds)"))
            }
            return .success(number)
        }
        switch (value("lat", "latitude", range: -90...90), value("lon", "longitude", range: -180...180)) {
        case (.success(let latitude), .success(let longitude)):
            return LocationCoordinate(latitude: latitude, longitude: longitude)
        case (.failure(let error), _), (_, .failure(let error)):
            return refuse(error, parser: parser)
        }
    }

    private func refuse(_ error: GPXParserError, parser: XMLParser) -> LocationCoordinate? {
        parseError = error
        parser.abortParsing()
        return nil
    }
}

// MARK: - GPX Writer

/// Writer for creating GPX files
class GPXWriter {
    // Computed rather than a stored static: a stored non-Sendable formatter is a hard error
    // under the Swift 6 language mode, and this is called once per export so the allocation
    // cost is irrelevant.
    private static var dateFormatter: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }

    /// Create GPX string from coordinates
    static func createGPX(from coordinates: [LocationCoordinate], name: String = "Route") -> String {
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="PathChanger"
             xmlns="http://www.topografix.com/GPX/1/1">
            <metadata>
                <name>\(escapeXML(name))</name>
                <time>\(dateFormatter.string(from: Date()))</time>
            </metadata>
            <trk>
                <name>\(escapeXML(name))</name>
                <trkseg>

        """

        for coord in coordinates where coord.isValid {
            xml += "            <trkpt lat=\"\(coord.latitude)\" lon=\"\(coord.longitude)\"></trkpt>\n"
        }

        xml += """
                </trkseg>
            </trk>
        </gpx>
        """

        return xml
    }

    /// Escape XML special characters
    private static func escapeXML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    /// Export GPX to file URL
    /// - Parameters:
    ///   - coordinates: Array of coordinates to export
    ///   - name: Name for the route
    ///   - fileURL: Destination file URL
    /// - Throws: Error if file write fails
    static func exportGPX(coordinates: [LocationCoordinate], name: String = "Route", to fileURL: URL) throws {
        let gpxString = createGPX(from: coordinates, name: name)
        try gpxString.write(to: fileURL, atomically: true, encoding: .utf8)
    }

    /// Export GPX and return Data
    static func exportGPXData(coordinates: [LocationCoordinate], name: String = "Route") -> Data? {
        let gpxString = createGPX(from: coordinates, name: name)
        return gpxString.data(using: .utf8)
    }

    /// Create GPX from GPXFile object (preserves metadata)
    static func createGPX(from gpxFile: GPXFile) -> String {
        var xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="PathChanger"
             xmlns="http://www.topografix.com/GPX/1/1">
            <metadata>
                <name>\(escapeXML(gpxFile.name))</name>
        """

        if let description = gpxFile.description {
            xml += "\n        <desc>\(escapeXML(description))</desc>"
        }
        if let author = gpxFile.author {
            xml += "\n        <author><name>\(escapeXML(author))</name></author>"
        }
        xml += "\n        <time>\(dateFormatter.string(from: gpxFile.time ?? Date()))</time>"
        xml += "\n    </metadata>\n"

        // Export waypoints
        for waypoint in gpxFile.waypoints.filter({ $0.coordinate.isValid }) {
            xml += "    <wpt lat=\"\(waypoint.coordinate.latitude)\" lon=\"\(waypoint.coordinate.longitude)\">"
            if let name = waypoint.name {
                xml += "\n        <name>\(escapeXML(name))</name>"
            }
            if let ele = waypoint.elevation, ele.isFinite {
                xml += "\n        <ele>\(ele)</ele>"
            }
            xml += "\n    </wpt>\n"
        }

        // Export tracks
        for track in gpxFile.tracks {
            xml += "    <trk>\n"
            if let name = track.name {
                xml += "        <name>\(escapeXML(name))</name>\n"
            }
            for segment in track.segments {
                xml += "        <trkseg>\n"
                for point in segment.points.filter({ $0.coordinate.isValid }) {
                    xml += "            <trkpt lat=\"\(point.coordinate.latitude)\" lon=\"\(point.coordinate.longitude)\">"
                    if let ele = point.elevation, ele.isFinite {
                        xml += "<ele>\(ele)</ele>"
                    }
                    xml += "</trkpt>\n"
                }
                xml += "        </trkseg>\n"
            }
            xml += "    </trk>\n"
        }

        // Export routes
        for route in gpxFile.routes {
            xml += "    <rte>\n"
            if let name = route.name {
                xml += "        <name>\(escapeXML(name))</name>\n"
            }
            for point in route.points.filter({ $0.coordinate.isValid }) {
                xml += "        <rtept lat=\"\(point.coordinate.latitude)\" lon=\"\(point.coordinate.longitude)\">"
                if let name = point.name {
                    xml += "<name>\(escapeXML(name))</name>"
                }
                xml += "</rtept>\n"
            }
            xml += "    </rte>\n"
        }

        xml += "</gpx>"
        return xml
    }
}
