//
//  RouteLibraryPersistenceTests.swift
//  PathChangerTests
//
//  F-16: route-library storage location, atomic persistence, corruption handling,
//  and off-main GPX import. Every test uses throwaway temp storage; nothing here may
//  touch the real ~/Documents or ~/Library containers.
//

import XCTest
@testable import PathChanger

/// A Bool written from a background thread and read on the main actor.
private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool?
    var value: Bool? { lock.lock(); defer { lock.unlock() }; return stored }
    func set(_ value: Bool) { lock.lock(); stored = value; lock.unlock() }
}

// MARK: - Storage location resolution

/// `resolveStorageLocation` picks the canonical routes file: Application Support by
/// default, migrating a legacy `~/Documents/PathChanger/routes.json` without losing it.
final class RouteLibraryStorageLocationTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("lui-routes-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
        tempRoot = nil
        try super.tearDownWithError()
    }

    private var appSupport: URL { tempRoot.appendingPathComponent("appSupport/routes.json") }
    private var legacy: URL { tempRoot.appendingPathComponent("documents/PathChanger/routes.json") }

    private func makeFile(_ url: URL, contents: String = "[]") throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
    }

    func testApplicationSupportIsUsedWhenNothingExistsYet() {
        let resolved = RouteLibraryManager.resolveStorageLocation(
            appSupport: appSupport, legacy: legacy, fileManager: .default)
        XCTAssertEqual(resolved, appSupport)
        XCTAssertFalse(FileManager.default.fileExists(atPath: appSupport.path))
    }

    func testALegacyDocumentsStoreIsMigratedWithoutLoss() throws {
        try makeFile(legacy, contents: "[{\"legacy\":true}]")
        let resolved = RouteLibraryManager.resolveStorageLocation(
            appSupport: appSupport, legacy: legacy, fileManager: .default)
        XCTAssertEqual(resolved, appSupport)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path),
                       "the legacy file moved, it was not copied over")
        XCTAssertEqual(try String(contentsOf: appSupport, encoding: .utf8), "[{\"legacy\":true}]")
    }

    func testAnExistingApplicationSupportStoreWinsAndLegacyIsUntouched() throws {
        try makeFile(appSupport, contents: "[{\"new\":true}]")
        try makeFile(legacy, contents: "[{\"old\":true}]")
        let resolved = RouteLibraryManager.resolveStorageLocation(
            appSupport: appSupport, legacy: legacy, fileManager: .default)
        XCTAssertEqual(resolved, appSupport)
        XCTAssertEqual(try String(contentsOf: appSupport, encoding: .utf8), "[{\"new\":true}]")
        XCTAssertEqual(try String(contentsOf: legacy, encoding: .utf8), "[{\"old\":true}]")
    }

    func testAnUnmigratableLegacyStoreKeepsServingFromItsOwnLocation() throws {
        // Legacy data exists but Application Support cannot be created — a file sits
        // where its directory should be, so move and copy both fail. The library must
        // keep using the location the data already lives in rather than silently
        // start empty.
        try makeFile(legacy, contents: "[{\"legacy\":true}]")
        try makeFile(appSupport.deletingLastPathComponent(), contents: "not a directory")
        let resolved = RouteLibraryManager.resolveStorageLocation(
            appSupport: appSupport, legacy: legacy, fileManager: .default)
        XCTAssertEqual(resolved, legacy,
                       "when migration is impossible the data's own location wins")
        XCTAssertEqual(try String(contentsOf: legacy, encoding: .utf8), "[{\"legacy\":true}]")
    }
}

// MARK: - Persistence behavior

@MainActor
final class RouteLibraryPersistenceTests: XCTestCase {
    private var storageURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        storageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lui-routes-\(UUID().uuidString)/routes.json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: storageURL.deletingLastPathComponent())
        storageURL = nil
        try super.tearDownWithError()
    }

    private func sampleRoute(_ name: String) -> SavedRoute {
        SavedRoute(name: name, coordinates: [
            LocationCoordinate(latitude: 35.0, longitude: 139.0),
            LocationCoordinate(latitude: 35.1, longitude: 139.1),
        ])
    }

    func testTheTestHostStoreStaysInsideTheTemporaryDirectory() {
        // F-18/F-16: under the test host the default storage is a throwaway temp file —
        // never ~/Documents and never ~/Library.
        let manager = RouteLibraryManager()
        XCTAssertTrue(manager.storageURL.path.hasPrefix(FileManager.default.temporaryDirectory.path),
                      "test-host storage must live under the temp directory, got \(manager.storageURL.path)")
        XCTAssertFalse(manager.storageURL.path.contains("/Documents/"))
        XCTAssertFalse(manager.storageURL.path.contains("/Library/"))
    }

    func testRoutesRoundTripThroughTheStorageFile() async {
        let first = RouteLibraryManager(storageURL: storageURL)
        first.addRoute(sampleRoute("Loop"))
        await first.waitUntilStored()
        XCTAssertTrue(FileManager.default.fileExists(atPath: storageURL.path))

        let second = RouteLibraryManager(storageURL: storageURL)
        await second.waitUntilStored()
        XCTAssertEqual(second.routes.map(\.name), ["Loop"])
        XCTAssertNil(second.lastError)
    }

    func testACorruptStoreIsPreservedAsideInsteadOfSilentlyOverwritten() async throws {
        try FileManager.default.createDirectory(
            at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let garbage = Data("this is not json".utf8)
        try garbage.write(to: storageURL)

        let manager = RouteLibraryManager(storageURL: storageURL)
        await manager.waitUntilStored()
        XCTAssertTrue(manager.routes.isEmpty)
        XCTAssertNotNil(manager.lastError, "the load failure is reported, not silent")

        // The corrupt bytes moved aside: the canonical path is free for a fresh save.
        XCTAssertFalse(FileManager.default.fileExists(atPath: storageURL.path))
        let preserved = storageURL.deletingPathExtension().path + ".corrupt"
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: preserved)), garbage,
                       "the undecodable file's bytes are preserved for recovery")

        // A later save writes a valid file; the preserved copy stays untouched.
        manager.addRoute(sampleRoute("Recovered"))
        await manager.waitUntilStored()
        XCTAssertTrue(FileManager.default.fileExists(atPath: storageURL.path))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: preserved)), garbage)
        let reloaded = RouteLibraryManager(storageURL: storageURL)
        await reloaded.waitUntilStored()
        XCTAssertEqual(reloaded.routes.map(\.name), ["Recovered"])
        XCTAssertNil(reloaded.lastError)
    }

    func testAFailedAtomicSavePreservesThePreviouslyWrittenData() async throws {
        let manager = RouteLibraryManager(storageURL: storageURL)
        manager.addRoute(sampleRoute("First"))
        await manager.waitUntilStored()
        let goodBytes = try Data(contentsOf: storageURL)

        // Make the directory unwritable so the next save must fail.
        let directory = storageURL.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        }

        manager.addRoute(sampleRoute("Second"))
        await manager.waitUntilStored()
        XCTAssertNotNil(manager.lastError, "the failed save is reported")

        // Restore and reload: the earlier good file is still what is on disk.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        XCTAssertEqual(try Data(contentsOf: storageURL), goodBytes,
                       "a failed save must not truncate or corrupt the previous file")
        let reloaded = RouteLibraryManager(storageURL: storageURL)
        await reloaded.waitUntilStored()
        XCTAssertEqual(reloaded.routes.map(\.name), ["First"])
    }
}

// MARK: - Off-main GPX import

@MainActor
final class RouteLibraryImportTests: XCTestCase {
    private var storageURL: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        storageURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("lui-routes-\(UUID().uuidString)/routes.json")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: storageURL.deletingLastPathComponent())
        storageURL = nil
        try super.tearDownWithError()
    }

    private func gpxFileURL(_ gpx: String = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1"><trk><trkseg>
          <trkpt lat="35.0" lon="139.0"></trkpt>
          <trkpt lat="35.1" lon="139.1"></trkpt>
        </trkseg></trk></gpx>
        """) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("lui-gpx-\(UUID().uuidString).gpx")
        try Data(gpx.utf8).write(to: url)
        return url
    }

    func testTheFileImportParsesOffTheMainActor() async throws {
        let manager = RouteLibraryManager(storageURL: storageURL)
        let url = try gpxFileURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let onMain = LockedFlag()
        let route = try await manager.importGPX(from: url) { fileURL in
            onMain.set(Thread.isMainThread)
            return try GPXParser().parse(fileURL: fileURL)
        }
        XCTAssertEqual(onMain.value, false, "the GPX file is read and parsed off the main actor")
        XCTAssertEqual(route.coordinates.count, 2)
        XCTAssertEqual(manager.routes.map(\.name), [route.name])
    }

    func testTheDefaultImportParsesTheRealFile() async throws {
        let manager = RouteLibraryManager(storageURL: storageURL)
        let url = try gpxFileURL()
        defer { try? FileManager.default.removeItem(at: url) }
        let route = try await manager.importGPX(from: url)
        XCTAssertEqual(route.coordinates.count, 2)
        XCTAssertEqual(manager.routes.count, 1)
    }

    func testTheDataImportParsesOffTheMainActor() async throws {
        let manager = RouteLibraryManager(storageURL: storageURL)
        let gpx = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1"><trk><trkseg>
          <trkpt lat="1.0" lon="2.0"></trkpt>
          <trkpt lat="3.0" lon="4.0"></trkpt>
        </trkseg></trk></gpx>
        """
        let onMain = LockedFlag()
        let route = try await manager.importGPX(from: Data(gpx.utf8), name: "Data route") { data in
            onMain.set(Thread.isMainThread)
            return try GPXParser().parse(data: data)
        }
        XCTAssertEqual(onMain.value, false, "GPX data is parsed off the main actor")
        XCTAssertEqual(route.name, "Data route")
        XCTAssertEqual(route.coordinates.count, 2)
    }

    func testACancelledImportAddsNothing() async throws {
        let manager = RouteLibraryManager(storageURL: storageURL)
        let url = try gpxFileURL()
        defer { try? FileManager.default.removeItem(at: url) }

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let gpx = try GPXParser().parse(string: """
            <?xml version="1.0" encoding="UTF-8"?>
            <gpx version="1.1"><trk><trkseg>
              <trkpt lat="1.0" lon="2.0"></trkpt>
              <trkpt lat="3.0" lon="4.0"></trkpt>
            </trkseg></trk></gpx>
            """)
        let importing = Task { @MainActor in
            try await manager.importGPX(from: url) { _ in
                entered.signal()
                // Bounded: a cancelled parse must not deadlock the test.
                _ = release.wait(timeout: .now() + 10)
                return gpx
            }
        }
        let didEnter = await Task.detached { entered.wait(timeout: .now() + 10) == .success }.value
        XCTAssertTrue(didEnter, "the reader ran")
        importing.cancel()
        release.signal()
        do {
            _ = try await importing.value
            XCTFail("a cancelled import throws")
        } catch is CancellationError {
            // expected
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        XCTAssertTrue(manager.routes.isEmpty, "nothing was added")
    }

    func testAFailedImportReportsTheErrorAndAddsNothing() async throws {
        let manager = RouteLibraryManager(storageURL: storageURL)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("lui-missing-\(UUID().uuidString).gpx")
        do {
            _ = try await manager.importGPX(from: url)
            XCTFail("a missing file throws")
        } catch {
            XCTAssertNotNil(manager.lastError)
        }
        XCTAssertTrue(manager.routes.isEmpty)
    }
}
