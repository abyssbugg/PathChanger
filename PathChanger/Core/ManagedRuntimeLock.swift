import Foundation

/// The hashed dependency lock the managed location runtime is built from
/// (`scripts/requirements-location.lock`, shipped in the app bundle).
///
/// Owner decision P1-2 (2026-11-30): the app is not sandboxed, so the runtime
/// installs only the exact, hash-checked versions in this lock
/// (`pip install --require-hashes --only-binary :all: -r <lock>`), never the
/// newest release on install day. `scripts/pymobiledevice3_lock.py` checks the
/// same file against PyPI in CI; this type is the app-side reader.
struct ManagedRuntimeLock: Equatable {
    struct Requirement: Equatable {
        /// Normalized distribution name (PEP 503: lowercase, runs of `-_.` → `-`).
        let name: String
        let version: String
        /// True when the lock line carries an environment marker, so the
        /// package may legitimately be absent on macOS.
        let isConditional: Bool
    }

    enum ParseError: Error, Equatable, CustomStringConvertible {
        case notExactPin(line: Int, text: String)
        case missingHash(line: Int, name: String)
        case malformedHash(line: Int)
        case duplicateRequirement(line: Int, name: String)
        case pymobiledevice3NotPinnedOnce
        case empty

        var description: String {
            switch self {
            case .notExactPin(let line, let text): return "line \(line): not an exact name==version pin: \(text)"
            case .missingHash(let line, let name): return "line \(line): \(name) has no sha256 hash"
            case .malformedHash(let line): return "line \(line): malformed hash"
            case .duplicateRequirement(let line, let name): return "line \(line): \(name) is listed twice under the same marker"
            case .pymobiledevice3NotPinnedOnce: return "the lock must pin pymobiledevice3 exactly once, unconditionally"
            case .empty: return "the lock has no requirements"
            }
        }
    }

    /// Installer tooling every venv carries; never part of the lock.
    static let installerTooling: Set<String> = ["pip", "setuptools", "wheel"]

    /// Prints `{"<name>": "<version>", …}` for every distribution in the interpreter's environment.
    static let installedDistributionsScript = """
    import importlib.metadata as m, json
    print(json.dumps({d.metadata["Name"]: d.version for d in m.distributions() if d.metadata["Name"]}))
    """

    static var bundledLockURL: URL? {
        Bundle.main.url(forResource: "requirements-location", withExtension: "lock")
    }

    let requirements: [Requirement]
    let pinnedPymobiledevice3Version: String

    static func normalize(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: #"[-_.]+"#, with: "-", options: .regularExpression)
    }

    /// Comment-free logical lines with `\` continuations joined, each with its first line number.
    private static func logicalLines(_ text: String) -> [(line: Int, text: String)] {
        var logical: [(line: Int, text: String)] = []
        var pending: [String] = []
        var start = 0
        for (index, raw) in text.components(separatedBy: "\n").enumerated() {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            let line = trimmed.hasPrefix("#") ? "" : trimmed
            if pending.isEmpty { start = index + 1 }
            if line.hasSuffix("\\") {
                pending.append(String(line.dropLast()).trimmingCharacters(in: .whitespaces))
                continue
            }
            pending.append(line)
            let joined = pending.filter { !$0.isEmpty }.joined(separator: " ")
            pending = []
            if !joined.isEmpty { logical.append((start, joined)) }
        }
        return logical
    }

    private static func requireSHA256Hashes(_ digests: ArraySlice<String>, line: Int) throws {
        let hash = try NSRegularExpression(pattern: #"^sha256:[0-9a-f]{64}$"#)
        for digest in digests {
            let value = digest.trimmingCharacters(in: .whitespaces)
            guard hash.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil else {
                throw ParseError.malformedHash(line: line)
            }
        }
    }

    static func parse(_ text: String) throws -> ManagedRuntimeLock {
        let logical = logicalLines(text)
        let pin = try NSRegularExpression(
            pattern: #"^([A-Za-z0-9][A-Za-z0-9._-]*)==([A-Za-z0-9.+!_-]+)\s*(;.*)?$"#
        )
        var requirements: [Requirement] = []
        var seen = Set<String>()
        for entry in logical {
            let parts = entry.text.components(separatedBy: " --hash=")
            let head = parts[0].trimmingCharacters(in: .whitespaces)
            let range = NSRange(head.startIndex..., in: head)
            guard let match = pin.firstMatch(in: head, range: range),
                  let nameRange = Range(match.range(at: 1), in: head),
                  let versionRange = Range(match.range(at: 2), in: head) else {
                throw ParseError.notExactPin(line: entry.line, text: head)
            }
            let name = String(head[nameRange])
            guard parts.count > 1 else { throw ParseError.missingHash(line: entry.line, name: name) }
            try requireSHA256Hashes(parts.dropFirst(), line: entry.line)
            // Same rule as `check-lock`: one entry per (name, marker), so a version is never ambiguous.
            let marker = Range(match.range(at: 3), in: head).map { String(head[$0]).trimmingCharacters(in: .whitespaces) } ?? ""
            guard seen.insert(normalize(name) + "\u{0}" + marker).inserted else {
                throw ParseError.duplicateRequirement(line: entry.line, name: normalize(name))
            }
            requirements.append(Requirement(
                name: normalize(name),
                version: String(head[versionRange]),
                isConditional: match.range(at: 3).location != NSNotFound
            ))
        }
        guard !requirements.isEmpty else { throw ParseError.empty }
        let pins = requirements.filter { $0.name == "pymobiledevice3" }
        guard pins.count == 1, let only = pins.first, !only.isConditional else {
            throw ParseError.pymobiledevice3NotPinnedOnce
        }
        return ManagedRuntimeLock(requirements: requirements, pinnedPymobiledevice3Version: only.version)
    }

    /// Every way an installed environment differs from the lock; empty means it matches.
    /// Compares exact name and version of every installed distribution. A conditional
    /// (marker) requirement may be absent; installer tooling is ignored.
    func differences(installed: [String: String]) -> [String] {
        var installedByName: [String: String] = [:]
        for (name, version) in installed { installedByName[Self.normalize(name)] = version }
        var locked: [String: [Requirement]] = [:]
        for requirement in requirements { locked[requirement.name, default: []].append(requirement) }

        var result: [String] = []
        for name in locked.keys.sorted() {
            let entries = locked[name] ?? []
            if let version = installedByName[name] {
                if !entries.contains(where: { $0.version == version }) {
                    let pinned = entries.map(\.version).joined(separator: " or ")
                    result.append("\(name) \(version) is installed; the lock pins \(pinned)")
                }
            } else if entries.contains(where: { !$0.isConditional }) {
                result.append("\(name) is missing; the lock pins \(entries[0].version)")
            }
        }
        for name in installedByName.keys.sorted()
        where locked[name] == nil && !Self.installerTooling.contains(name) {
            result.append("\(name) \(installedByName[name] ?? "") is installed but not in the lock")
        }
        return result
    }
}
