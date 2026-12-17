//
//  BoundedProcessRunnerTests.swift
//  PathChangerTests
//
//  The Diagnostics screen's subprocess boundary: a deadline, a 1 MB output cap, an
//  explicit exit status, cancellation, and never a synchronous wait on the main actor.
//

import XCTest
@testable import PathChanger

final class BoundedProcessRunnerTests: XCTestCase {

    func testZeroExitReturnsTheOutputAsSuccess() async {
        let result = await BoundedProcessRunner(timeout: 5)
            .run(executable: "/bin/sh", arguments: ["-c", "printf 'hello'; printf ' err' >&2"])
        XCTAssertEqual(result.termination, .exited(0))
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.output, "hello err")
    }

    func testNonZeroExitIsReportedAndIsNotSuccess() async {
        let result = await BoundedProcessRunner(timeout: 5)
            .run(executable: "/bin/sh", arguments: ["-c", "echo oops; exit 3"])
        XCTAssertEqual(result.termination, .exited(3))
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.output, "oops\n")
    }

    func testDeadlineStopsAHungProcess() async {
        let started = Date()
        let result = await BoundedProcessRunner(timeout: 0.5)
            .run(executable: "/bin/sleep", arguments: ["30"])
        XCTAssertEqual(result.termination, .timedOut)
        XCTAssertFalse(result.succeeded)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "the deadline must end the wait")
    }

    func testOutputOverTheCapIsRefused() async {
        let started = Date()
        // 2 MB of output, more than any pipe buffer: a runner that only reads after exit
        // deadlocks here, one that does not cap returns it all.
        let result = await BoundedProcessRunner(timeout: 10)
            .run(executable: "/bin/sh", arguments: ["-c", "head -c 2000000 /dev/zero; exec sleep 30"])
        XCTAssertEqual(result.termination, .outputLimitExceeded)
        XCTAssertFalse(result.succeeded)
        XCTAssertLessThanOrEqual(result.output.utf8.count, BoundedProcessRunner.maxOutputBytes)
        XCTAssertLessThan(Date().timeIntervalSince(started), 8, "an over-cap process must be stopped, not waited for")
    }

    func testDefaultsMatchTheOtherSubprocessBoundaries() {
        XCTAssertEqual(BoundedProcessRunner.maxOutputBytes, 1_048_576)
        XCTAssertEqual(BoundedProcessRunner.defaultTimeout, 15)
        XCTAssertEqual(BoundedProcessRunner().timeout, 15)
    }

    func testMissingExecutableIsALaunchFailure() async {
        let result = await BoundedProcessRunner(timeout: 5)
            .run(executable: "/nonexistent/tmp_rovodev_no_such_binary", arguments: [])
        guard case .launchFailed = result.termination else {
            return XCTFail("expected a launch failure, got \(result.termination)")
        }
        XCTAssertFalse(result.succeeded)
    }

    func testCancellationStopsTheProcess() async {
        let started = Date()
        let task = Task {
            await BoundedProcessRunner(timeout: 30).run(executable: "/bin/sleep", arguments: ["30"])
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        task.cancel()
        let result = await task.value
        XCTAssertEqual(result.termination, .cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "cancelling must end the wait")
    }

    func testTheEnvironmentIsTheHardenedSubprocessEnvironment() async {
        let result = await BoundedProcessRunner(timeout: 5)
            .run(executable: "/bin/sh", arguments: ["-c", "printf '%s' \"$PATH\""])
        XCTAssertEqual(result.output, ProcessEnvironment.configured()["PATH"])
    }

    /// The Diagnostics screen runs on the main actor; the runner must not wait for the
    /// process there (the old runner called `waitUntilExit()` on it and froze the window).
    @MainActor
    func testRunningFromTheMainActorDoesNotBlockIt() async {
        let runner = BoundedProcessRunner(timeout: 10)
        let task = Task { @MainActor in
            await runner.run(executable: "/bin/sleep", arguments: ["1.5"])
        }
        let before = Date()
        // This main-actor continuation can only resume once the main actor is free.
        try? await Task.sleep(nanoseconds: 50_000_000)
        let mainActorWait = Date().timeIntervalSince(before)
        XCTAssertLessThan(mainActorWait, 0.8, "the main actor was blocked for \(mainActorWait) s while the process ran")
        let result = await task.value
        XCTAssertEqual(result.termination, .exited(0))
    }

    // MARK: - Separated streams (F-08)

    /// JSON protocols and version probes parse stdout; stderr warnings must never
    /// contaminate it. `run` merges the streams for diagnostics display; the separated
    /// variant keeps them apart under the same bounds.
    func testSeparatedStreamsKeepStdoutAndStderrApart() async {
        let result = await BoundedProcessRunner(timeout: 5)
            .runSeparatingStreams(
                executable: "/bin/sh",
                arguments: ["-c", "printf 'out-data'; printf 'err-data' >&2"]
            )
        XCTAssertEqual(result.termination, .exited(0))
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.stdout, "out-data")
        XCTAssertEqual(result.stderr, "err-data")
    }

    func testSeparatedStreamsReportNonZeroExit() async {
        let result = await BoundedProcessRunner(timeout: 5)
            .runSeparatingStreams(
                executable: "/bin/sh",
                arguments: ["-c", "echo out; echo err >&2; exit 3"]
            )
        XCTAssertEqual(result.termination, .exited(3))
        XCTAssertFalse(result.succeeded)
        XCTAssertEqual(result.stdout, "out\n")
        XCTAssertEqual(result.stderr, "err\n")
    }

    func testSeparatedStreamsDeadlineStopsAHungProcess() async {
        let started = Date()
        let result = await BoundedProcessRunner(timeout: 0.5)
            .runSeparatingStreams(executable: "/bin/sleep", arguments: ["30"])
        XCTAssertEqual(result.termination, .timedOut)
        XCTAssertFalse(result.succeeded)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testSeparatedStreamsMissingExecutableIsALaunchFailure() async {
        let result = await BoundedProcessRunner(timeout: 5)
            .runSeparatingStreams(executable: "/nonexistent/tmp_rovodev_no_such_binary", arguments: [])
        guard case .launchFailed = result.termination else {
            return XCTFail("expected a launch failure, got \(result.termination)")
        }
        XCTAssertFalse(result.succeeded)
    }

    /// A chatty stderr must not deadlock or starve the stdout read: both pipes drain
    /// concurrently under the deadline.
    func testSeparatedStreamsDrainBothPipesUnderLoad() async {
        let result = await BoundedProcessRunner(timeout: 15)
            .runSeparatingStreams(
                executable: "/bin/sh",
                arguments: ["-c", "head -c 300000 /dev/zero | tr '\\0' 'o'; head -c 300000 /dev/zero | tr '\\0' 'e' >&2"]
            )
        XCTAssertEqual(result.termination, .exited(0))
        XCTAssertEqual(result.stdout.count, 300_000)
        XCTAssertEqual(result.stderr.count, 300_000)
    }
}

/// AUDIT-02 (external audit 2026-12-13): the USB check sliced merged stdout+stderr from the first "[" to the last
/// "]", so a "]" before the first "[" trapped (Range requires lowerBound <= upperBound) and ended the app. The check
/// now reads standard output of a clean exit only, through the bracket-aware scanner it shares with DeviceManager.
@MainActor
final class UsbmuxListUSBCheckTests: XCTestCase {
    private let usbPhone = #"[{"UniqueDeviceID": "00000000-0000000000000000", "ConnectionType": "USB"}]"#

    private func result(_ termination: BoundedProcessResult.Termination = .exited(0),
                        stdout: String, stderr: String = "") -> BoundedSeparatedProcessResult {
        BoundedSeparatedProcessResult(termination: termination, stdout: stdout, stderr: stderr)
    }

    func testBracketsOutOfOrderReportNoUSBInsteadOfTrapping() {
        for stdout in ["] [", "]", "[", "noise ] then [ more", "]]][[[", ""] {
            XCTAssertFalse(TunneldManager.usbmuxListReportsUSB(result(stdout: stdout), for: nil), stdout)
        }
    }

    func testStandardErrorNeverReachesTheParse() {
        XCTAssertTrue(TunneldManager.usbmuxListReportsUSB(
            result(stdout: usbPhone, stderr: "WARNING ] retrying [ usbmuxd"), for: nil))
        XCTAssertFalse(TunneldManager.usbmuxListReportsUSB(result(stdout: "", stderr: usbPhone), for: nil),
                       "a list that only appears on standard error is not usbmux's answer")
    }

    func testAFailedRunReportsNoUSB() {
        for termination: BoundedProcessResult.Termination in [.exited(1), .timedOut, .outputLimitExceeded, .cancelled,
                                                              .launchFailed("missing")] {
            XCTAssertFalse(TunneldManager.usbmuxListReportsUSB(result(termination, stdout: usbPhone), for: nil),
                           "\(termination)")
        }
    }

    func testTheListIsReadAsBefore() {
        let check = { (stdout: String, device: String?) in
            TunneldManager.usbmuxListReportsUSB(self.result(stdout: stdout), for: device)
        }
        XCTAssertTrue(check(usbPhone, "00000000-0000000000000000"))
        XCTAssertFalse(check(usbPhone, "00000000-0000000000000001"))
        XCTAssertTrue(check("log line [1/2]\n" + usbPhone + "\ndone", nil), "noise around the list on stdout")
        XCTAssertTrue(check(#"[{"Identifier": "00000000-0000000000000000", "ConnectionType": "usb"}]"#,
                            "00000000-0000000000000000"))
        XCTAssertFalse(check(#"[{"UniqueDeviceID": "00000000-0000000000000000", "ConnectionType": "Network"}]"#, nil))
        XCTAssertFalse(check("[]", nil))
    }

    /// PR 11 review: an empty array printed before the list does not hide the phone the list names.
    func testAnEmptyArrayBeforeTheListDoesNotHideTheUSBPhone() {
        XCTAssertTrue(TunneldManager.usbmuxListReportsUSB(result(stdout: "[]\n" + usbPhone), for: nil))
        XCTAssertTrue(TunneldManager.usbmuxListReportsUSB(result(stdout: "[]\n" + usbPhone),
                                                          for: "00000000-0000000000000000"))
    }

    /// PR 11 review: the scanner both managers share finds every array of objects on its own, in order, so
    /// TunneldManager no longer calls DeviceManager's parser.
    func testTheSharedScannerFindsEveryObjectArrayInOrder() {
        let arrays = JSONObjectArrayScanner.arrays(in: "x [1/2] [] y " + usbPhone + #" [{"a": "]"}]"#)
        XCTAssertEqual(arrays.map(\.count), [0, 1, 1])
        XCTAssertEqual(JSONObjectArrayScanner.first(in: "noise " + usbPhone)?.count, 1)
        XCTAssertNil(JSONObjectArrayScanner.first(in: "] no array ["))
    }

    /// PR 11 review: a failed probe is told apart from a phone usbmux does not list, with its reason and the last line
    /// of its error output, and only an oversized output is a security event.
    func testAFailedUSBProbeExplainsItself() {
        XCTAssertEqual(TunneldManager.usbmuxProbe(result(stdout: usbPhone), for: nil), .usb)
        XCTAssertEqual(TunneldManager.usbmuxProbe(result(stdout: "[]"), for: nil), .notListed)
        let failed = TunneldManager.usbmuxProbe(result(.exited(1), stdout: usbPhone, stderr: "first\nlast line\n"), for: nil)
        guard case .failed(let reason) = failed else { return XCTFail("a failed run is a failed probe: \(failed)") }
        XCTAssertTrue(reason.contains("exited with status 1") && reason.contains("last line") && !reason.contains("first"),
                      reason)
        XCTAssertNil(TunneldManager.usbmuxSecurityEvent(result(.exited(1), stdout: "")))
        XCTAssertNil(TunneldManager.usbmuxSecurityEvent(result(stdout: usbPhone)))
        XCTAssertEqual(TunneldManager.usbmuxSecurityEvent(result(.outputLimitExceeded, stdout: "")),
                       "[SECURITY] usbmux list output exceeded the limit")
    }

    /// PR 11 review: a USB Start refused by a failed check says the check failed, never that USB is not visible.
    func testAFailedUSBCheckRefusesStartWithItsOwnMessage() {
        XCTAssertNil(TunneldManager.usbStartRefusal(.usb))
        let notListed = TunneldManager.usbStartRefusal(.notListed) ?? ""
        let failed = TunneldManager.usbStartRefusal(.failed("usbmux list timed out")) ?? ""
        XCTAssertTrue(notListed.hasPrefix("USB is not visible to this Mac."), notListed)
        XCTAssertTrue(failed.hasPrefix("This Mac could not check USB"), failed)
        XCTAssertFalse(failed.contains("not visible"), failed)
    }
}
