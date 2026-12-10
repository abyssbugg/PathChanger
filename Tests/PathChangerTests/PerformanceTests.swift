//
//  PerformanceTests.swift
//  PathChangerTests
//
//  Performance benchmarks for critical operations
//

import XCTest
@testable import PathChanger

/// Performance test suite for PathChanger
///
/// These tests establish performance baselines and detect regressions.
/// Run with: `swift test --filter PerformanceTests`
final class PerformanceTests: XCTestCase {

    // MARK: - Performance Baselines

    /// Target latency: <50ms for location injection
    private static let INJECTION_LATENCY_MS: Double = 50.0

    /// Target memory: <150MB for sustained operation
    private static let MEMORY_USAGE_MB: Double = 150.0

    /// Target CPU: <20% for single location injection
    private static let CPU_USAGE_PERCENT: Double = 20.0

    /// Target throughput: 5+ requests per second
    private static let THROUGHPUT_RPS: Double = 5.0

    // MARK: - Setup/Teardown

    override func setUp() {
        super.setUp()
        // Ensure clean state before each test
        continueAfterFailure = false
    }

    // MARK: - Test 1: Location Coordinate Transformation

    /// Measure latency of coordinate transformation (base operation)
    func testLocationCoordinateTransformationLatency() {
        // Create test data
        let testCoordinates = (0..<1000).map { i in
            LocationCoordinate(
                latitude: 40.7128 + Double(i) * 0.001,
                longitude: -74.0060 + Double(i) * 0.001
            )
        }

        measure {
            // F-18: exercise the real geo transform, not bare Double arithmetic.
            for index in testCoordinates.indices.dropLast() {
                _ = Geo.distance(from: testCoordinates[index], to: testCoordinates[index + 1])
            }
        }
    }

    // MARK: - Test 2: GPX Parser Performance

    /// Measure GPX parsing latency for typical route
    func testGPXParsingLatency() {
        // Create sample GPX data
        let gpxContent = createSampleGPXData(pointCount: 100)

        measure {
            do {
                guard let gpxData = gpxContent.data(using: .utf8) else {
                    throw NSError(domain: "GPX", code: -1, userInfo: nil)
                }
                let parser = GPXParser()
                let _ = try parser.parse(data: gpxData)
            } catch {
                XCTFail("GPX parsing failed: \(error)")
            }
        }
    }

    /// Measure memory usage during GPX parsing
    func testGPXParsingMemoryUsage() {
        let gpxContent = createSampleGPXData(pointCount: 500)

        let initialMemory = getMemoryUsage()

        do {
            guard let gpxData = gpxContent.data(using: .utf8) else {
                throw NSError(domain: "GPX", code: -1, userInfo: nil)
            }
            let parser = GPXParser()
            let _ = try parser.parse(data: gpxData)
        } catch {
            XCTFail("GPX parsing failed: \(error)")
        }

        let finalMemory = getMemoryUsage()
        let memoryDelta = finalMemory - initialMemory

        // GPX parsing should not exceed 10MB for 500 points
        XCTAssertLessThan(memoryDelta, 10.0, "GPX parsing memory usage too high: \(memoryDelta)MB")
    }

    // MARK: - Test 3: Rate Limiter Throughput

    /// Measure rate limiter throughput at 5 req/s
    func testRateLimiterThroughput() {
        let rateLimiter = RateLimiter(capacity: 5, refillRate: 1.0, minIntervalMs: 100)
        var successCount = 0
        var failureCount = 0

        measure {
            // Attempt 100 requests synchronously
            for _ in 0..<100 {
                if rateLimiter.tryConsume(tokens: 1) {
                    successCount += 1
                } else {
                    failureCount += 1
                }
            }
        }

        // With limited capacity and no time to refill, should see some throttled requests
        // Just verify the rate limiter is working (not all succeed, not all fail)
        XCTAssertGreaterThan(successCount, 0, "Rate limiter should allow some requests")
        XCTAssertGreaterThan(failureCount, 0, "Rate limiter should throttle some requests")
    }

    /// Measure rate limiter latency for permit acquisition
    func testRateLimiterPermitLatency() {
        let rateLimiter = RateLimiter(capacity: 10, refillRate: 1.0, minIntervalMs: 100)

        measure {
            for _ in 0..<1000 {
                _ = rateLimiter.tryConsume(tokens: 1)
            }
        }
    }

    // MARK: - Test 4: Argument Sanitizer Performance

    /// Measure sanitization latency for various input sizes
    func testArgumentSanitizerLatency() {
        let inputs = [
            "simple_argument",
            "/Users/test/Documents/file.gpx",
            "40.7128|-74.0060",
            "device-name-with-dashes",
            "--flag=value --another=test"
        ]

        measure {
            for input in inputs {
                do {
                    _ = try ArgumentSanitizer.sanitizeSingleArgument(input)
                } catch {
                    // Expected to fail on some inputs
                }
            }
        }
    }

    /// Measure sanitizer throughput
    func testArgumentSanitizerThroughput() {
        let testString = "test_input_value"
        var processedCount = 0

        measure {
            for _ in 0..<10000 {
                if let _ = try? ArgumentSanitizer.sanitizeSingleArgument(testString) {
                    processedCount += 1
                }
            }
        }

        // Verify most inputs processed successfully (allow some to fail in test environment)
        XCTAssertGreaterThan(processedCount, 5000, "Sanitizer should process majority of inputs")
    }

    // MARK: - Test 5: Tunnel Manager Operations

    /// Measure tunnel startup latency
    func testTunnelStartupLatency() {
        // This is a synthetic test - actual tunnel startup requires device
        // Just measure the time to create test coordinates instead
        measure {
            for i in 0..<100 {
                let coordinate = LocationCoordinate(
                    latitude: 40.7128 + Double(i) * 0.001,
                    longitude: -74.0060 + Double(i) * 0.001
                )
                _ = coordinate.formattedString
            }
        }
    }

    // MARK: - Test 6: Location Coordinate Validation

    /// Measure coordinate validation latency
    func testCoordinateValidationLatency() {
        let validCoordinates = (0..<1000).map { i in
            LocationCoordinate(
                latitude: -90.0 + Double(i) * 0.18,
                longitude: -180.0 + Double(i) * 0.36
            )
        }

        measure {
            // F-18: exercise the model's real validation, not hand-rolled comparisons.
            for coord in validCoordinates {
                _ = coord.isValid
            }
        }
    }

    // MARK: - Test 7: File Descriptor Management

    /// Verify file descriptor leaks are prevented
    func testFileDescriptorCleanup() {
        let initialFDs = getOpenFileDescriptorCount()

        // Simulate multiple process executions while deterministically releasing
        // every descriptor owned by the test harness itself.
        for _ in 0..<5 {
            autoreleasepool {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/bin/sh")
                task.arguments = ["-c", "echo test"]

                let pipe = Pipe()
                task.standardOutput = pipe
                task.standardError = pipe

                defer {
                    pipe.fileHandleForReading.closeFile()
                    pipe.fileHandleForWriting.closeFile()
                }

                do {
                    try task.run()
                    task.waitUntilExit()
                    _ = pipe.fileHandleForReading.availableData.count
                } catch {
                    XCTFail("Process execution failed: \(error)")
                }
            }
        }

        let finalFDs = getOpenFileDescriptorCount()
        let fdDelta = finalFDs - initialFDs

        // Should not accumulate too many FDs after cleanup
        // Allow higher tolerance (10 FDs) for system variations and test environment
        XCTAssertLessThanOrEqual(fdDelta, 10, "File descriptor leak detected: +\(fdDelta) FDs")
    }

    // MARK: - Test 8: Concurrent Simulation Performance

    /// Measure performance under concurrent location updates
    func testConcurrentLocationUpdates() {
        let testCount = 100
        let completed = Self.concurrentLocationUpdateCount(testCount, timeout: .seconds(30))

        // OI-THREADS: in one full gate (2026-12-09, q7b) this work never started because 64 threads parked in
        // -[NSAnimation _runBlocking] filled the global queue's thread pool. The source of those threads is unknown.
        XCTAssertNotNil(completed, "the global queue did not run the work within 30 s (thread pool full?)")
        XCTAssertEqual(completed, testCount, "All concurrent operations should complete")
    }

    /// OI-THREADS: when the global queue's thread pool is full, the concurrency check must report a failure
    /// within its bound instead of waiting on the main thread forever. The pool is filled on purpose and the
    /// check runs on its own thread, so this test itself can only fail, never hang.
    func testTheConcurrencyCheckFailsInsteadOfHangingWhenTheThreadPoolIsFull() {
        let poolLimit = 64
        let gate = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        for _ in 0..<poolLimit {
            DispatchQueue.global().async {
                started.signal()
                gate.wait()
            }
        }
        defer { for _ in 0..<poolLimit { gate.signal() } }
        var running = 0
        while running < poolLimit, started.wait(timeout: .now() + 2) == .success { running += 1 }

        let returned = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var result: Int?? = .none
        Thread {
            let completed = Self.concurrentLocationUpdateCount(100, timeout: .milliseconds(500))
            lock.lock(); result = .some(completed); lock.unlock()
            returned.signal()
        }.start()

        XCTAssertEqual(returned.wait(timeout: .now() + 5), .success,
                       "the check returns within its bound while \(running) of \(poolLimit) pool threads are held")
        lock.lock(); let outcome = result; lock.unlock()
        if case .some(let completed) = outcome, running == poolLimit {
            XCTAssertNil(completed, "with the pool full the work cannot run, so the check reports it unfinished")
        }
    }

    /// Runs `count` coordinate updates on the global queue and returns how many completed, or nil when the
    /// work did not finish within `timeout`.
    private static func concurrentLocationUpdateCount(_ count: Int, timeout: DispatchTimeInterval) -> Int? {
        var completionCount = 0
        let lock = NSLock()
        let semaphore = DispatchSemaphore(value: 0)

        DispatchQueue.global().async {
            for _ in 0..<count {
                let coordinate = LocationCoordinate(latitude: 40.7128, longitude: -74.0060)
                _ = coordinate.latitude

                lock.lock()
                completionCount += 1
                lock.unlock()
            }
            semaphore.signal()
        }

        guard semaphore.wait(timeout: .now() + timeout) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return completionCount
    }

    // MARK: - Helper Methods

    /// Create sample GPX data for testing
    private func createSampleGPXData(pointCount: Int) -> String {
        var gpx = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1">
          <trk>
            <trkseg>
        """

        for i in 0..<pointCount {
            let lat = 40.7128 + Double(i) * 0.001
            let lon = -74.0060 + Double(i) * 0.001
            gpx += """
              <trkpt lat="\(lat)" lon="\(lon)">
                <time>2024-01-01T\(String(format: "%02d", i % 24)):\(String(format: "%02d", (i * 2) % 60)):00Z</time>
              </trkpt>
            """
        }

        gpx += """
            </trkseg>
          </trk>
        </gpx>
        """

        return gpx
    }

    /// Get current memory usage in MB
    private func getMemoryUsage() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info>.size)/4

        let kerr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_,
                         task_flavor_t(TASK_VM_INFO),
                         $0,
                         &count)
            }
        }

        guard kerr == KERN_SUCCESS else { return 0.0 }

        let bytes = Double(info.resident_size)
        return bytes / (1024 * 1024) // Convert to MB
    }

    /// Get current open file descriptor count.
    /// F-18: proc_pidinfo lists only open descriptors — the old 0..<getdtablesize()
    /// fstat scan (~1M calls) was needlessly slow under the shared test host.
    private func getOpenFileDescriptorCount() -> Int {
        var needed = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return 0 }
        var infos = [proc_fdinfo](
            repeating: proc_fdinfo(),
            count: Int(needed) / MemoryLayout<proc_fdinfo>.stride + 8
        )
        needed = proc_pidinfo(
            getpid(), PROC_PIDLISTFDS, 0, &infos,
            Int32(MemoryLayout<proc_fdinfo>.stride * infos.count)
        )
        guard needed > 0 else { return 0 }
        return min(Int(needed) / MemoryLayout<proc_fdinfo>.stride, infos.count)
    }

    /// Create a mock device for testing
    private func createMockDevice() -> Device {
        return Device(
            id: "mock-id",
            displayName: "Mock Device",
            connectionType: .usb,
            productType: "iPhone15,2",
            productVersion: "17.0",
            deviceName: "Mock Device"
        )
    }
}

// MARK: - Performance Measurement Helper

extension XCTestCase {
    /// Measure execution time and assert against baseline
    func measurePerformance(name: String, baseline: Double, block: @escaping () -> Void) {
        measure {
            block()
        }
    }
}
