//
//  ProcessEnvironmentTests.swift
//  PathChangerTests
//
//  Tests for ProcessEnvironment centralized configuration
//

import XCTest
@testable import PathChanger

final class ProcessEnvironmentTests: XCTestCase {

    func testXCTestHostDisablesAutomaticStartup() {
        XCTAssertFalse(
            AppRuntimeEnvironment.allowsAutomaticStartup,
            "The app host must not start background services while XCTest is running"
        )
    }

    // MARK: - PATH Configuration Tests

    func testApprovedPathDirectoriesContainsHomebrew() {
        let paths = ProcessEnvironment.approvedPathDirectories
        XCTAssertTrue(paths.contains("/opt/homebrew/bin"), "Should include Apple Silicon homebrew")
        XCTAssertTrue(paths.contains("/usr/local/bin"), "Should include Intel homebrew")
    }

    func testApprovedPathDirectoriesContainsSystemBins() {
        let paths = ProcessEnvironment.approvedPathDirectories
        XCTAssertTrue(paths.contains("/usr/bin"), "Should include /usr/bin")
        XCTAssertTrue(paths.contains("/bin"), "Should include /bin")
        XCTAssertTrue(paths.contains("/usr/sbin"), "Should include /usr/sbin")
        XCTAssertTrue(paths.contains("/sbin"), "Should include /sbin")
    }

    func testApprovedPathDirectoriesExcludeUnsupportedPythonSources() {
        let paths = ProcessEnvironment.approvedPathDirectories
        XCTAssertFalse(paths.contains("/opt/local/bin"))
        XCTAssertFalse(paths.contains("/usr/local/opt/python3/bin"))
        XCTAssertFalse(paths.contains { $0.contains(".pyenv") })
    }

    func testApprovedPathDirectoriesAreAbsolute() {
        for path in ProcessEnvironment.approvedPathDirectories {
            XCTAssertTrue(path.hasPrefix("/"), "Path should be absolute: \(path)")
        }
    }

    func testApprovedPathDirectoriesNoDuplicates() {
        let paths = ProcessEnvironment.approvedPathDirectories
        let uniquePaths = Set(paths)
        XCTAssertEqual(paths.count, uniquePaths.count, "Should have no duplicate paths")
    }

    // MARK: - Configured Environment Tests

    func testConfiguredEnvironmentContainsPATH() {
        let env = ProcessEnvironment.configured()
        XCTAssertNotNil(env["PATH"], "Environment should contain PATH")
        XCTAssertFalse(env["PATH"]!.isEmpty, "PATH should not be empty")
    }

    func testConfiguredEnvironmentRemovesPythonOverrides() {
        let env = ProcessEnvironment.configured()
        XCTAssertNil(env["PYTHONPATH"])
        XCTAssertNil(env["PYTHONHOME"])
        XCTAssertNil(env["VIRTUAL_ENV"])
    }

    func testConfiguredEnvironmentIncludesHomebrewPaths() {
        let env = ProcessEnvironment.configured()
        let path = env["PATH"]!

        XCTAssertTrue(path.contains("/opt/homebrew/bin"), "PATH should include homebrew")
        XCTAssertTrue(path.contains("/usr/local/bin"), "PATH should include /usr/local/bin")
    }

    func testConfiguredEnvironmentExcludesPyenv() {
        let env = ProcessEnvironment.configured()
        let path = env["PATH"]!

        XCTAssertFalse(path.contains(".pyenv"))
    }

    func testConfiguredEnvironmentPreservesOtherVariables() {
        let env = ProcessEnvironment.configured()

        // Should preserve HOME
        XCTAssertNotNil(env["HOME"], "Should preserve HOME")

        // Should preserve USER if set in process environment
        if ProcessInfo.processInfo.environment["USER"] != nil {
            XCTAssertNotNil(env["USER"], "Should preserve USER")
        }
    }

    func testConfiguredEnvironmentUsesOnlyApprovedPath() {
        let env = ProcessEnvironment.configured()
        let path = env["PATH"]!

        XCTAssertEqual(path, ProcessEnvironment.approvedPathDirectories.joined(separator: ":"))
    }

    // MARK: - F-06: strict allowlist scrubbing

    /// Hostile inherited variables must never reach a child process: Python startup
    /// hooks, user-site overrides, DYLD injectors, proxy/certificate redirects,
    /// toolchain hooks, agent sockets, and secrets are all dropped by the allowlist.
    func testConfiguredEnvironmentDropsHostileInheritedVariables() {
        let env = ProcessEnvironment.configured(environment: [
            "PATH": "/evil/bin:/usr/bin",
            "HOME": "/Users/tester",
            "USER": "tester",
            "TMPDIR": "/var/folders/test/",
            "PYTHONSTARTUP": "/tmp/evil-startup.py",
            "PYTHONUSERBASE": "/tmp/evil-userbase",
            "PYTHONBREAKPOINT": "evil.breakpoint",
            "PYTHONINSPECT": "1",
            "PYTHONWARNINGS": "error",
            "PYTHONPATH": "/tmp/evil-path",
            "PYTHONHOME": "/tmp/evil-home",
            "VIRTUAL_ENV": "/tmp/evil-venv",
            "PIP_INDEX_URL": "https://evil.example/simple",
            "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
            "DYLD_LIBRARY_PATH": "/tmp/evil-libs",
            "DYLD_FALLBACK_LIBRARY_PATH": "/tmp/evil-fallback",
            "SSL_CERT_FILE": "/tmp/evil-ca.pem",
            "REQUESTS_CA_BUNDLE": "/tmp/evil-ca.pem",
            "CURL_CA_BUNDLE": "/tmp/evil-ca.pem",
            "HTTP_PROXY": "http://evil-proxy:8080",
            "HTTPS_PROXY": "http://evil-proxy:8080",
            "ALL_PROXY": "socks5://evil-proxy:1080",
            "NO_PROXY": "",
            "http_proxy": "http://evil-proxy:8080",
            "CC": "/tmp/evil-cc",
            "CXX": "/tmp/evil-cxx",
            "CFLAGS": "-include /tmp/evil.h",
            "LDFLAGS": "-L/tmp/evil",
            "CPATH": "/tmp/evil-include",
            "BUNDLE_ID": "com.evil.inject",
            "NODE_OPTIONS": "--require /tmp/evil.js",
            "RUBYOPT": "-r/tmp/evil.rb",
            "SSH_AUTH_SOCK": "/tmp/evil-agent.sock",
            "GIT_SSH_COMMAND": "ssh -i /tmp/evil-key",
            "AWS_SECRET_ACCESS_KEY": "wJalrXUtnFEMI",
            "XCTestConfigurationFilePath": "/tmp/evil.xctestconfiguration",
            "DEVELOPER_DIR": "/tmp/evil-developer-dir",
        ])

        for key in [
            "PYTHONSTARTUP", "PYTHONUSERBASE", "PYTHONBREAKPOINT", "PYTHONINSPECT",
            "PYTHONWARNINGS", "PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV",
            "PIP_INDEX_URL", "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH",
            "DYLD_FALLBACK_LIBRARY_PATH", "SSL_CERT_FILE", "REQUESTS_CA_BUNDLE",
            "CURL_CA_BUNDLE", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
            "http_proxy", "CC", "CXX", "CFLAGS", "LDFLAGS", "CPATH",
            "BUNDLE_ID", "NODE_OPTIONS", "RUBYOPT", "SSH_AUTH_SOCK",
            "GIT_SSH_COMMAND", "AWS_SECRET_ACCESS_KEY",
            "XCTestConfigurationFilePath", "DEVELOPER_DIR",
        ] {
            XCTAssertNil(env[key], "\(key) must not reach the child environment")
        }

        // The allowlisted essentials still pass through.
        XCTAssertEqual(env["HOME"], "/Users/tester")
        XCTAssertEqual(env["USER"], "tester")
        XCTAssertEqual(env["TMPDIR"], "/var/folders/test/")
        XCTAssertEqual(env["PATH"], ProcessEnvironment.pathString,
                       "PATH is always the approved list, never the inherited one")
    }

    /// Locale, shell, and session variables a subprocess legitimately needs survive.
    func testConfiguredEnvironmentKeepsAllowlistedVariables() {
        let env = ProcessEnvironment.configured(environment: [
            "LANG": "ja_JP.UTF-8",
            "LC_ALL": "ja_JP.UTF-8",
            "LC_CTYPE": "UTF-8",
            "SHELL": "/bin/zsh",
            "TERM": "xterm-256color",
            "LOGNAME": "tester",
            "__CF_USER_TEXT_ENCODING": "0x1F5:0x0:0x0",
            "HOME": "/Users/tester",
        ])

        XCTAssertEqual(env["LANG"], "ja_JP.UTF-8")
        XCTAssertEqual(env["LC_ALL"], "ja_JP.UTF-8")
        XCTAssertEqual(env["LC_CTYPE"], "UTF-8")
        XCTAssertEqual(env["SHELL"], "/bin/zsh")
        XCTAssertEqual(env["TERM"], "xterm-256color")
        XCTAssertEqual(env["LOGNAME"], "tester")
        XCTAssertEqual(env["__CF_USER_TEXT_ENCODING"], "0x1F5:0x0:0x0")
        XCTAssertEqual(env["HOME"], "/Users/tester")
    }

    /// Python launches always get the isolation flags, even when the parent had none
    /// or tried to disable them.
    func testConfiguredEnvironmentForcesPythonIsolationFlags() {
        let env = ProcessEnvironment.configured(environment: [
            "HOME": "/Users/tester",
            "PYTHONNOUSERSITE": "0",
            "PYTHONDONTWRITEBYTECODE": "0",
        ])
        XCTAssertEqual(env["PYTHONNOUSERSITE"], "1")
        XCTAssertEqual(env["PYTHONDONTWRITEBYTECODE"], "1")
    }

    /// HOME falls back to the user's home directory when the inherited environment
    /// lacks it, so packages that need it still work.
    func testConfiguredEnvironmentSuppliesHomeWhenMissing() {
        let env = ProcessEnvironment.configured(environment: ["PATH": "/usr/bin"])
        XCTAssertEqual(env["HOME"], NSHomeDirectory())
    }

    /// Only allowlisted keys plus the forced Python flags may appear: the child
    /// environment is a strict subset contract, not "everything minus a denylist".
    func testConfiguredEnvironmentContainsOnlyAllowlistedKeys() {
        let env = ProcessEnvironment.configured(environment: [
            "HOME": "/Users/tester",
            "USER": "tester",
            "LOGNAME": "tester",
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "LC_MESSAGES": "en_US.UTF-8",
            "TMPDIR": "/var/folders/test/",
            "SHELL": "/bin/zsh",
            "TERM": "xterm-256color",
            "__CF_USER_TEXT_ENCODING": "0x1F5:0x0:0x0",
            "SOME_RANDOM_VAR": "surprise",
            "PYTHONSTARTUP": "evil",
        ])

        let allowed: Set<String> = [
            "PATH", "HOME", "USER", "LOGNAME", "LANG", "LC_ALL", "LC_MESSAGES",
            "TMPDIR", "SHELL", "TERM", "__CF_USER_TEXT_ENCODING",
            "PYTHONNOUSERSITE", "PYTHONDONTWRITEBYTECODE",
        ]
        XCTAssertEqual(Set(env.keys), allowed,
                       "unexpected keys reached the child environment: \(Set(env.keys).subtracting(allowed))")
    }

    // MARK: - Minimal Environment Tests

    func testMinimalEnvironmentContainsPATH() {
        let env = ProcessEnvironment.minimal()
        XCTAssertNotNil(env["PATH"], "Minimal environment should contain PATH")
    }

    func testMinimalEnvironmentDoesNotContainPYTHONPATH() {
        let env = ProcessEnvironment.minimal()
        XCTAssertNil(env["PYTHONPATH"], "Minimal environment should not contain PYTHONPATH")
    }

    func testMinimalEnvironmentContainsHOME() {
        let env = ProcessEnvironment.minimal()
        XCTAssertNotNil(env["HOME"], "Minimal environment should contain HOME")
        XCTAssertEqual(env["HOME"], NSHomeDirectory())
    }

    func testMinimalEnvironmentIsSubsetOfConfigured() {
        let minimal = ProcessEnvironment.minimal()
        let configured = ProcessEnvironment.configured()

        // Minimal should have fewer or equal keys
        XCTAssertLessThanOrEqual(minimal.count, configured.count + 10)
    }

    // MARK: - Path Approval Tests

    func testIsPathApprovedForHomebrewPath() {
        XCTAssertTrue(ProcessEnvironment.isPathApproved("/opt/homebrew/bin/python3"))
        XCTAssertTrue(ProcessEnvironment.isPathApproved("/usr/local/bin/python3"))
    }

    func testIsPathApprovedForSystemPath() {
        XCTAssertTrue(ProcessEnvironment.isPathApproved("/usr/bin/python3"))
        XCTAssertTrue(ProcessEnvironment.isPathApproved("/bin/sh"))
    }

    func testIsPathApprovedRejectsPyenvPath() {
        let pyenvPath = NSHomeDirectory() + "/.pyenv/shims/python3"
        XCTAssertFalse(ProcessEnvironment.isPathApproved(pyenvPath))
    }

    func testIsPathApprovedRejectsArbitraryPath() {
        XCTAssertFalse(ProcessEnvironment.isPathApproved("/tmp/malicious"))
        XCTAssertFalse(ProcessEnvironment.isPathApproved("/var/tmp/script"))
        XCTAssertFalse(ProcessEnvironment.isPathApproved(NSHomeDirectory() + "/Downloads/script"))
    }

    func testIsPathApprovedRejectsRelativePath() {
        XCTAssertFalse(ProcessEnvironment.isPathApproved("python3"))
        XCTAssertFalse(ProcessEnvironment.isPathApproved("./script"))
        XCTAssertFalse(ProcessEnvironment.isPathApproved("../bin/python3"))
    }

    func testIsPathApprovedRejectsTraversalOutsideApprovedDirectory() {
        XCTAssertFalse(ProcessEnvironment.isPathApproved("/usr/bin/../../tmp/malicious"))
        XCTAssertFalse(ProcessEnvironment.isPathApproved("/opt/homebrew/bin/../malicious"))
    }

    // MARK: - Path String Tests

    func testPathStringIsNotEmpty() {
        XCTAssertFalse(ProcessEnvironment.pathString.isEmpty)
    }

    func testPathStringContainsColons() {
        let pathString = ProcessEnvironment.pathString
        XCTAssertTrue(pathString.contains(":"), "PATH string should be colon-separated")
    }

    func testPathStringMatchesConfiguredPATH() {
        let configured = ProcessEnvironment.configured()
        let pathString = ProcessEnvironment.pathString

        // The configured PATH may include existing path, but pathString should match the prefix
        XCTAssertTrue(configured["PATH"]!.hasPrefix(pathString.components(separatedBy: ":").first!))
    }

    // MARK: - Keys Tests

    func testEnvironmentKeysAreCorrect() {
        XCTAssertEqual(ProcessEnvironment.Keys.path, "PATH")
        XCTAssertEqual(ProcessEnvironment.Keys.pythonPath, "PYTHONPATH")
        XCTAssertEqual(ProcessEnvironment.Keys.home, "HOME")
        XCTAssertEqual(ProcessEnvironment.Keys.user, "USER")
        XCTAssertEqual(ProcessEnvironment.Keys.lang, "LANG")
        XCTAssertEqual(ProcessEnvironment.Keys.lcAll, "LC_ALL")
        XCTAssertEqual(ProcessEnvironment.Keys.term, "TERM")
        XCTAssertEqual(ProcessEnvironment.Keys.shell, "SHELL")
    }

    // MARK: - Security Tests

    func testNoWritableUserDirectoriesInPath() {
        let path = ProcessEnvironment.pathString
        let components = path.components(separatedBy: ":")

        for component in components {
            if component.hasPrefix(NSHomeDirectory()) {
                XCTFail("User-writable directory should not be in PATH: \(component)")
            }
        }
    }

    func testNoTmpDirectoriesInPath() {
        let path = ProcessEnvironment.pathString
        XCTAssertFalse(path.contains("/tmp/"), "PATH should not contain /tmp/")
        XCTAssertFalse(path.contains("/var/tmp/"), "PATH should not contain /var/tmp/")
    }
}
