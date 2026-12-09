//
//  RouteLibrary.swift
//  PathChanger
//
//  Route library management with persistence
//

import Foundation
import SwiftUI

// MARK: - Saved Route

/// A saved route in the library
struct SavedRoute: Identifiable, Codable {
    let id: UUID
    var name: String
    var description: String?
    var coordinates: [LocationCoordinate]
    var distance: Double
    var isFavorite: Bool
    var lastUsed: Date?
    var createdAt: Date
    var color: RouteColor

    init(
        id: UUID = UUID(),
        name: String,
        description: String? = nil,
        coordinates: [LocationCoordinate],
        isFavorite: Bool = false,
        color: RouteColor = .blue
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.coordinates = coordinates
        self.distance = Self.calculateDistance(coordinates)
        self.isFavorite = isFavorite
        self.lastUsed = nil
        self.createdAt = Date()
        self.color = color
    }

    var formattedDistance: String {
        if distance >= 1000 {
            return String(format: "%.1f km", distance / 1000)
        } else {
            return String(format: "%.0f m", distance)
        }
    }

    var pointCount: Int { coordinates.count }

    private static func calculateDistance(_ coords: [LocationCoordinate]) -> Double {
        Geo.totalDistance(of: coords)
    }
}

// MARK: - Route Color

enum RouteColor: String, CaseIterable, Codable, Identifiable {
    case blue, red, green, orange, purple, yellow, cyan, pink

    var id: String { rawValue }

    var color: Color {
        switch self {
        case .blue: return .blue
        case .red: return .red
        case .green: return .green
        case .orange: return .orange
        case .purple: return .purple
        case .yellow: return .yellow
        case .cyan: return .cyan
        case .pink: return .pink
        }
    }
}

// MARK: - Route Library Manager

/// Errors that can occur in RouteLibrary operations
enum RouteLibraryError: Error, LocalizedError {
    case routeNotFound
    case saveFailed(Error)
    case loadFailed(Error)
    case importFailed(Error)
    case exportFailed(Error)
    case emptyRoute

    var errorDescription: String? {
        switch self {
        case .routeNotFound: return "Route not found in library"
        case .saveFailed(let error): return "Failed to save routes: \(error.localizedDescription)"
        case .loadFailed(let error): return "Failed to load routes: \(error.localizedDescription)"
        case .importFailed(let error): return "Failed to import GPX: \(error.localizedDescription)"
        case .exportFailed(let error): return "Failed to export route: \(error.localizedDescription)"
        case .emptyRoute: return "Route has no coordinates"
        }
    }
}

/// Reads and writes the library's JSON file. Called off the main actor (AUD2-10c).
enum RouteLibraryStorage {
    enum LoadResult: @unchecked Sendable {
        case loaded([SavedRoute])
        case corrupt(Error)
    }

    static func load(from url: URL) -> LoadResult {
        do {
            let data = try Data(contentsOf: url)
            return .loaded(try JSONDecoder().decode([SavedRoute].self, from: data))
        } catch {
            // An undecodable store is moved aside for recovery and reported; the next
            // save writes a fresh file while the corrupt bytes stay available (F-16).
            let preserved = url.deletingPathExtension().appendingPathExtension("corrupt")
            try? FileManager.default.removeItem(at: preserved)
            try? FileManager.default.moveItem(at: url, to: preserved)
            return .corrupt(error)
        }
    }

    static func save(_ routes: [SavedRoute], to url: URL) throws {
        let data = try JSONEncoder().encode(routes)
        try data.write(to: url, options: .atomic)
    }
}

@MainActor
class RouteLibraryManager: ObservableObject {
    @Published var routes: [SavedRoute] = []
    @Published var recentRoutes: [SavedRoute] = []
    @Published var favoriteRoutes: [SavedRoute] = []
    @Published var isLoading: Bool = false
    @Published var lastError: RouteLibraryError?

    /// Clear the last error (call after displaying error to user)
    func clearError() {
        lastError = nil
    }

    let storageURL: URL
    private let maxRecent: Int = 10

    /// AUD2-10c: false until the stored library has been read. The JSON is decoded and
    /// written off the main actor (a 4 MB library took 83 ms to load and 106 ms to save
    /// on it), so a library that exists on disk arrives shortly after `init`.
    @Published private(set) var hasLoadedRoutes = false
    /// The load and every save, in order: each save waits for the one before it.
    private var storageTask: Task<Void, Never>?
    /// A change made before the load finished; it is saved once the load has merged.
    private var saveRequestedBeforeLoad = false
    private var saveGeneration = 0

    /// Reads and parses a GPX file; injectable so tests observe the calling thread.
    typealias GPXFileParser = @Sendable (URL) throws -> GPXFile
    /// Parses GPX bytes; injectable like `GPXFileParser`.
    typealias GPXDataParser = @Sendable (Data) throws -> GPXFile

    nonisolated static let gpxFileParser: GPXFileParser = { url in
        try GPXParser().parse(fileURL: url)
    }
    nonisolated static let gpxDataParser: GPXDataParser = { data in
        try GPXParser().parse(data: data)
    }

    /// Picks the routes file's location: Application Support by default, migrating a
    /// legacy `~/Documents/PathChanger/routes.json` into it without losing the data
    /// (F-16). If the legacy file cannot be moved or copied, the library keeps serving
    /// from the location the data already lives in rather than silently starting empty.
    nonisolated static func resolveStorageLocation(appSupport: URL, legacy: URL, fileManager: FileManager) -> URL {
        var legacyIsDirectory: ObjCBool = false
        let appSupportExists = fileManager.fileExists(atPath: appSupport.path)
        let legacyExists = fileManager.fileExists(atPath: legacy.path, isDirectory: &legacyIsDirectory)
        guard legacyExists, !legacyIsDirectory.boolValue, !appSupportExists else {
            return appSupport
        }
        do {
            try fileManager.createDirectory(
                at: appSupport.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fileManager.moveItem(at: legacy, to: appSupport)
            return appSupport
        } catch {
            do {
                try fileManager.copyItem(at: legacy, to: appSupport)
                try? fileManager.removeItem(at: legacy)
                return appSupport
            } catch {
                return legacy
            }
        }
    }

    /// - Parameter storageURL: where routes persist. Nil picks the user's real
    ///   Application Support store — except under the test host, which gets a
    ///   per-instance temp file so tests never read or write real user data (F-18).
    ///   A legacy `~/Documents` store is migrated forward, never silently dropped (F-16).
    init(storageURL: URL? = nil) {
        if let storageURL {
            self.storageURL = storageURL
        } else if AppRuntimeEnvironment.isHostingTests {
            self.storageURL = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "PathChangerTests-routes-\(UUID().uuidString)/routes.json",
                    isDirectory: false
                )
        } else {
            let appSupport = FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("PathChanger/routes.json")
            let legacy = FileManager.default
                .urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("PathChanger/routes.json")
            self.storageURL = Self.resolveStorageLocation(
                appSupport: appSupport, legacy: legacy, fileManager: .default)
        }

        // Ensure directory exists
        let directory = self.storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        loadRoutes()
    }

    // MARK: - CRUD Operations

    func addRoute(_ route: SavedRoute) {
        routes.append(route)
        updateDerivedLists()
        saveRoutes()
    }

    /// Update an existing route. Returns true if the route was found and updated.
    @discardableResult
    func updateRoute(_ route: SavedRoute) -> Bool {
        guard let index = routes.firstIndex(where: { $0.id == route.id }) else {
            lastError = .routeNotFound
            return false
        }
        routes[index] = route
        updateDerivedLists()
        saveRoutes()
        return true
    }

    /// Delete a route. Returns true if the route was found and deleted.
    @discardableResult
    func deleteRoute(_ route: SavedRoute) -> Bool {
        let initialCount = routes.count
        routes.removeAll { $0.id == route.id }
        if routes.count == initialCount {
            lastError = .routeNotFound
            return false
        }
        updateDerivedLists()
        saveRoutes()
        return true
    }

    func deleteRoutes(at offsets: IndexSet) {
        routes.remove(atOffsets: offsets)
        updateDerivedLists()
        saveRoutes()
    }

    /// Toggle a route's favorite status. Returns true if the route was found.
    @discardableResult
    func toggleFavorite(_ route: SavedRoute) -> Bool {
        guard let index = routes.firstIndex(where: { $0.id == route.id }) else {
            lastError = .routeNotFound
            return false
        }
        routes[index].isFavorite.toggle()
        updateDerivedLists()
        saveRoutes()
        return true
    }

    /// Mark a route as recently used. Returns true if the route was found.
    @discardableResult
    func markAsUsed(_ route: SavedRoute) -> Bool {
        guard let index = routes.firstIndex(where: { $0.id == route.id }) else {
            lastError = .routeNotFound
            return false
        }
        routes[index].lastUsed = Date()
        updateDerivedLists()
        saveRoutes()
        return true
    }

    // MARK: - Import/Export

    func importGPX(from url: URL, parser: @escaping GPXFileParser = RouteLibraryManager.gpxFileParser) async throws -> SavedRoute {
        isLoading = true
        lastError = nil
        defer { isLoading = false }

        do {
            // Read and parse off the main actor inside a balanced security scope, so a
            // large file never stalls the UI and a sandboxed pick stays readable (F-16).
            let gpx = try await Task.detached(priority: .userInitiated) {
                let accessed = url.startAccessingSecurityScopedResource()
                defer {
                    if accessed {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                return try parser(url)
            }.value
            try Task.checkCancellation()
            let coords = gpx.allCoordinates

            guard !coords.isEmpty else {
                let error = GPXParserError.emptyFile
                lastError = .importFailed(error)
                throw error
            }

            let route = SavedRoute(
                name: gpx.name,
                description: gpx.description,
                coordinates: coords
            )

            addRoute(route)
            return route
        } catch let error as RouteLibraryError {
            lastError = error
            throw error
        } catch {
            lastError = .importFailed(error)
            throw error
        }
    }

    func importGPX(from data: Data, name: String, parser: @escaping GPXDataParser = RouteLibraryManager.gpxDataParser) async throws -> SavedRoute {
        isLoading = true
        lastError = nil
        defer { isLoading = false }

        do {
            let gpx = try await Task.detached(priority: .userInitiated) {
                try parser(data)
            }.value
            try Task.checkCancellation()
            let coords = gpx.allCoordinates

            guard !coords.isEmpty else {
                let error = GPXParserError.emptyFile
                lastError = .importFailed(error)
                throw error
            }

            let route = SavedRoute(
                name: (gpx.name.isEmpty || gpx.name == GPXParser.defaultName) ? name : gpx.name,
                description: gpx.description,
                coordinates: coords
            )

            addRoute(route)
            return route
        } catch let error as RouteLibraryError {
            lastError = error
            throw error
        } catch {
            lastError = .importFailed(error)
            throw error
        }
    }

    func exportGPX(route: SavedRoute) -> String {
        GPXWriter.createGPX(from: route.coordinates, name: route.name)
    }

    func exportToFile(route: SavedRoute, to url: URL) throws {
        lastError = nil
        do {
            let gpx = exportGPX(route: route)
            try gpx.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            lastError = .exportFailed(error)
            throw error
        }
    }

    // MARK: - Persistence

    private func loadRoutes() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else {
            hasLoadedRoutes = true
            return
        }
        let url = storageURL
        storageTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result = RouteLibraryStorage.load(from: url)
            await self?.finishLoading(result)
        }
    }

    private func finishLoading(_ result: RouteLibraryStorage.LoadResult) {
        let loaded: [SavedRoute]
        switch result {
        case .loaded(let routes):
            loaded = routes
        case .corrupt(let error):
            lastError = .loadFailed(error)
            loaded = []
        }
        // Routes added while the library loaded (an import, say) are kept after the stored ones.
        let loadedIDs = Set(loaded.map(\.id))
        routes = loaded + routes.filter { !loadedIDs.contains($0.id) }
        updateDerivedLists()
        hasLoadedRoutes = true
        if saveRequestedBeforeLoad {
            saveRequestedBeforeLoad = false
            saveRoutes()
        }
    }

    /// Writes a snapshot of the library off the main actor, after any earlier save. Nothing
    /// is written before the load finished, so a save can never replace an unread library.
    private func saveRoutes() {
        guard hasLoadedRoutes else {
            saveRequestedBeforeLoad = true
            return
        }
        saveGeneration &+= 1
        let generation = saveGeneration
        let snapshot = routes
        let url = storageURL
        let previous = storageTask
        storageTask = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            // A newer save writes a newer snapshot; this one is skipped.
            if let latest = await self?.saveGeneration, latest != generation { return }
            do {
                try RouteLibraryStorage.save(snapshot, to: url)
            } catch {
                await self?.reportSaveFailure(error)
            }
        }
    }

    private func reportSaveFailure(_ error: Error) {
        lastError = .saveFailed(error)
    }

    /// Waits until the library has loaded and every requested save has been written.
    func waitUntilStored() async {
        while let task = storageTask {
            await task.value
            if storageTask == task { return }
        }
    }

    private func updateDerivedLists() {
        favoriteRoutes = routes.filter { $0.isFavorite }
        recentRoutes = routes
            .filter { $0.lastUsed != nil }
            .sorted { ($0.lastUsed ?? .distantPast) > ($1.lastUsed ?? .distantPast) }
            .prefix(maxRecent)
            .map { $0 }
    }

    // MARK: - Sample Routes

    func addSampleRoutes() {
        let samples: [(String, [(Double, Double)])] = [
            ("Tokyo Imperial Palace Loop", [
                (35.6841, 139.7530), (35.6845, 139.7555), (35.6838, 139.7580),
                (35.6815, 139.7590), (35.6795, 139.7575), (35.6788, 139.7545),
                (35.6800, 139.7520), (35.6820, 139.7515), (35.6841, 139.7530)
            ]),
            ("Central Park North Loop", [
                (40.7829, -73.9654), (40.7860, -73.9620), (40.7890, -73.9600),
                (40.7920, -73.9620), (40.7935, -73.9654), (40.7920, -73.9688),
                (40.7890, -73.9700), (40.7860, -73.9688), (40.7829, -73.9654)
            ]),
            ("San Francisco Embarcadero", [
                (37.7956, -122.3933), (37.7940, -122.3900), (37.7920, -122.3880),
                (37.7900, -122.3870), (37.7880, -122.3880), (37.7865, -122.3900)
            ])
        ]

        for (name, points) in samples {
            let coords = points.map { LocationCoordinate(latitude: $0.0, longitude: $0.1) }
            let route = SavedRoute(name: name, coordinates: coords)
            addRoute(route)
        }
    }
}
