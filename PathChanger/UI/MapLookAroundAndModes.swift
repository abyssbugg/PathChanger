//
//  MapLookAroundAndModes.swift
//  PathChanger
//
//  Apple Maps-style map controls for SimulationView:
//  - One-tap 3D / 2D camera pitch toggle (`MapCameraState.toggled3D`)
//  - Visual Map Modes popover (`MapModePreset`, `MapModesPopoverView`) backed honestly by
//    the existing `@AppStorage` `MapStyleType` and `MapLayerConfiguration` keys
//  - Native macOS 14+ street-level Look Around (`LookAroundController`, `LookAroundOverlayCard`,
//    `LookAroundMapPinView`) via `MKLookAroundSceneRequest` and `MKLookAroundViewController`
//

import SwiftUI
import MapKit
import os

// MARK: - 3D / 2D camera toggle

extension MapCameraState {
    static let default3DPitch: Double = 45
    private static let pitchedThresholdDegrees: Double = 5
    private static let defaultFallbackDistance: Double = 1_800

    var is3DPitched: Bool {
        pitch.isFinite && pitch >= Self.pitchedThresholdDegrees
    }

    static func toggled3D(from current: MapCameraState?, fallbackRegion: MKCoordinateRegion) -> MapCameraState {
        let fallbackDistance = derivedDistance(from: fallbackRegion)
        if let current {
            let nextPitch = current.is3DPitched ? 0 : Self.default3DPitch
            let safeDistance: Double = (current.distance.isFinite && current.distance > 0)
                ? min(Self.maxDistance, max(Self.minDistance, current.distance))
                : fallbackDistance
            let safeHeading = current.heading.isFinite ? current.heading : 0
            let safeCenter = CLLocationCoordinate2DIsValid(current.centerCoordinate)
                ? current.centerCoordinate
                : fallbackRegion.center
            return MapCameraState(
                centerCoordinate: safeCenter,
                distance: safeDistance,
                heading: safeHeading,
                pitch: nextPitch
            )
        }
        return MapCameraState(
            centerCoordinate: fallbackRegion.center,
            distance: fallbackDistance,
            heading: 0,
            pitch: Self.default3DPitch
        )
    }

    private static func derivedDistance(from region: MKCoordinateRegion) -> Double {
        let delta = region.span.latitudeDelta
        let raw = (delta.isFinite && delta > 0) ? delta * 111_000 * 1.4 : Self.defaultFallbackDistance
        return min(Self.maxDistance, max(Self.minDistance, raw))
    }
}

// MARK: - Apple Maps-style Map Modes preset mapping

/// Honest visual presets backed directly by public macOS 14+ MapKit styles and the existing
/// `mapBaseStyle` / `mapShowsTraffic` / `mapShowsPlaces` preferences (no second storage key).
enum MapModePreset: String, CaseIterable, Identifiable {
    case explore
    case driving
    case satellite

    var id: String { rawValue }

    var title: String {
        switch self {
        case .explore: return L10n.text("map.modes.explore", "Explore")
        case .driving: return L10n.text("map.modes.driving", "Driving")
        case .satellite: return L10n.text("map.modes.satellite", "Satellite")
        }
    }

    static func active(style: MapStyleType, showsTraffic: Bool) -> MapModePreset {
        switch style {
        case .satellite, .hybrid:
            return .satellite
        case .standard:
            return showsTraffic ? .driving : .explore
        }
    }

    func apply(style: inout MapStyleType, showsTraffic: inout Bool) {
        switch self {
        case .explore:
            style = .standard
            showsTraffic = false
        case .driving:
            style = .standard
            showsTraffic = true
        case .satellite:
            // Preserve an existing Satellite/Hybrid selection instead of flipping Hybrid -> Imagery.
            if style == .standard {
                style = .hybrid
            }
        }
    }

    static func satelliteLabelsEnabled(style: MapStyleType) -> Bool {
        style == .hybrid
    }

    static func setSatelliteLabelsEnabled(_ enabled: Bool, style: inout MapStyleType) {
        guard style == .satellite || style == .hybrid else { return }
        style = enabled ? .hybrid : .satellite
    }
}

extension MapLayerConfiguration {
    /// Shared availability note used by both Settings and the on-map Map Modes popover when
    /// Satellite imagery has Labels switched off.
    static var satelliteLayerUnavailableNote: String {
        L10n.text(
            "map.modes.satelliteLayerRequiresLabels",
            "Enable Labels to show traffic or places on Satellite"
        )
    }
}

// MARK: - Native macOS 14+ Look Around controller

enum LookAroundNearbySearch {
    /// Bounded expanding rings (in meters) used when an off-road coordinate (house, building, yard)
    /// has no Look Around scene at the exact point but the adjacent street does.
    static let ringRadiiMeters: [Double] = [45, 90, 160]
    private static let cardinalBearings: [Double] = [0, 90, 180, 270]
    private static let diagonalBearings: [Double] = [45, 135, 225, 315]

    static func probeRings(around center: LocationCoordinate) -> [[LocationCoordinate]] {
        guard center.isValid else { return [] }
        return ringRadiiMeters.enumerated().map { index, meters in
            let bearings = index.isMultiple(of: 2) ? cardinalBearings : diagonalBearings
            return bearings.compactMap { bearing in
                let candidate = Geo.move(from: center, distanceMeters: meters, bearingDegrees: bearing)
                return candidate.isValid ? candidate : nil
            }
        }
    }

    private struct RingProbeOutcome<Value: Sendable>: Sendable {
        let coordinate: LocationCoordinate
        let result: Result<Value?, Error>
    }

    private enum RingEvaluation<Value> {
        case hit(LocationCoordinate, Value)
        case miss(firstError: Error?)
        case allFailed(Error)
        case cancelled(Error)
    }

    private struct RingAccumulator<Value> {
        private var sawNil = false
        private var firstError: Error?

        mutating func record(_ item: RingProbeOutcome<Value>) -> RingEvaluation<Value>? {
            switch item.result {
            case .success(let value?):
                return .hit(item.coordinate, value)
            case .success(nil):
                sawNil = true
                return nil
            case .failure(let error) where error is CancellationError:
                return .cancelled(error)
            case .failure(let error):
                firstError = firstError ?? error
                return nil
            }
        }

        func finish() -> RingEvaluation<Value> {
            if let firstError, !sawNil { return .allFailed(firstError) }
            return .miss(firstError: firstError)
        }
    }

    /// Runs bounded expanding-ring probes under a single overall deadline (so exact + all rings
    /// can never stall past `overallTimeoutSeconds`), using a generic async lookup for testability.
    static func resolve<Value: Sendable>(
        around center: LocationCoordinate,
        overallTimeoutSeconds: TimeInterval = 12,
        fetch: @escaping @Sendable (LocationCoordinate) async throws -> Value?
    ) async throws -> (LocationCoordinate, Value)? {
        guard let nanos = LookAroundCancellableBridge.timeoutNanoseconds(for: overallTimeoutSeconds) else {
            return try await resolveUnbounded(around: center, fetch: fetch)
        }
        return try await withThrowingTaskGroup(of: (LocationCoordinate, Value)?.self) { group in
            group.addTask { try await resolveUnbounded(around: center, fetch: fetch) }
            group.addTask {
                try await Task.sleep(nanoseconds: nanos)
                throw LookAroundLookupTimeoutError()
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    private static func resolveUnbounded<Value: Sendable>(
        around center: LocationCoordinate,
        fetch: @escaping @Sendable (LocationCoordinate) async throws -> Value?
    ) async throws -> (LocationCoordinate, Value)? {
        if let exact = try await fetch(center) { return (center, exact) }
        var firstError: Error?
        for ring in probeRings(around: center) {
            try Task.checkCancellation()
            let evaluation = await probeRing(ring, fetch: fetch)
            try Task.checkCancellation()
            switch evaluation {
            case .hit(let coord, let value):
                return (coord, value)
            case .allFailed(let error), .cancelled(let error):
                throw error
            case .miss(let ringError):
                if firstError == nil { firstError = ringError }
            }
        }
        if let firstError { throw firstError }
        return nil
    }

    private static func probeRing<Value: Sendable>(
        _ ring: [LocationCoordinate],
        fetch: @escaping @Sendable (LocationCoordinate) async throws -> Value?
    ) async -> RingEvaluation<Value> {
        await withTaskGroup(of: RingProbeOutcome<Value>.self) { group in
            for candidate in ring {
                group.addTask { await fetchCandidate(candidate, fetch: fetch) }
            }
            var accumulator = RingAccumulator<Value>()
            for await item in group {
                if let terminal = accumulator.record(item) {
                    group.cancelAll()
                    return terminal
                }
            }
            return accumulator.finish()
        }
    }

    private static func fetchCandidate<Value: Sendable>(
        _ candidate: LocationCoordinate,
        fetch: @escaping @Sendable (LocationCoordinate) async throws -> Value?
    ) async -> RingProbeOutcome<Value> {
        do {
            return RingProbeOutcome(coordinate: candidate, result: .success(try await fetch(candidate)))
        } catch {
            return RingProbeOutcome(coordinate: candidate, result: .failure(error))
        }
    }
}

struct LookAroundLookupTimeoutError: LocalizedError, Sendable {
    var errorDescription: String? {
        L10n.text("map.lookAround.timeout", "Look Around timed out. Try again.")
    }
}

private final class UncheckedSendableBox<Wrapped>: @unchecked Sendable {
    let value: Wrapped
    init(_ value: Wrapped) { self.value = value }
}

/// Bridges a callback API whose `cancel()` may not invoke its completion handler (such as
/// Apple MapKit's `MKLookAroundSceneRequest` on macOS, where `cancel()` silently drops the
/// completion handler and hangs Swift's synthesized `async var scene` forever).
/// Guarantees one-shot continuation resumption on completion, task cancellation, or timeout,
/// and serializes `onCancel` strictly after `start` returns (never before or concurrently).
enum LookAroundCancellableBridge {
    private enum StartPhase: Sendable {
        case notStarted
        case starting
        case started
    }

    private struct CompletionAction<Value: Sendable>: Sendable {
        let continuation: CheckedContinuation<Value?, Error>?
        let timeoutTask: Task<Void, Never>?
        let shouldCancel: Bool
    }

    private struct GateState<Value: Sendable>: Sendable {
        var continuation: CheckedContinuation<Value?, Error>?
        var finished = false
        var phase: StartPhase = .notStarted
        var pendingCancel = false
        var timeoutTask: Task<Void, Never>?

        mutating func finish(invokeCancel: Bool) -> CompletionAction<Value> {
            guard !finished else {
                return CompletionAction(continuation: nil, timeoutTask: nil, shouldCancel: false)
            }
            finished = true
            let current = continuation
            continuation = nil
            let pendingTimer = timeoutTask
            timeoutTask = nil
            let shouldCancelNow: Bool
            if invokeCancel {
                shouldCancelNow = phase == .started
                if phase == .starting { pendingCancel = true }
            } else {
                shouldCancelNow = false
            }
            return CompletionAction(continuation: current, timeoutTask: pendingTimer, shouldCancel: shouldCancelNow)
        }
    }

    private static let maxTimeoutSeconds: TimeInterval = 86_400

    static func timeoutNanoseconds(for timeoutSeconds: TimeInterval) -> UInt64? {
        guard timeoutSeconds.isFinite && timeoutSeconds > 0 else { return nil }
        return UInt64(max(1, (min(timeoutSeconds, maxTimeoutSeconds) * 1_000_000_000).rounded()))
    }

    static func run<Value: Sendable>(
        timeoutSeconds: TimeInterval = 10,
        onTimeoutCancelled: (@Sendable () -> Void)? = nil,
        start: @escaping (@escaping @Sendable (Result<Value?, Error>) -> Void) -> Void,
        onCancel: @escaping @Sendable () -> Void
    ) async throws -> Value? {
        let state = OSAllocatedUnfairLock(initialState: GateState<Value>())

        @Sendable func complete(_ result: Result<Value?, Error>, invokeCancel: Bool = false) {
            let action = state.withLock { $0.finish(invokeCancel: invokeCancel) }
            action.timeoutTask?.cancel()
            if action.shouldCancel { onCancel() }
            action.continuation?.resume(with: result)
        }

        let timerNanos = timeoutNanoseconds(for: timeoutSeconds)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let alreadyFinished: Bool = state.withLock { slot in
                    if slot.finished { return true }
                    slot.continuation = continuation
                    slot.phase = .starting
                    return false
                }
                if alreadyFinished {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let timerNanos {
                    let timer = Task {
                        try? await Task.sleep(nanoseconds: timerNanos)
                        if Task.isCancelled {
                            onTimeoutCancelled?()
                            return
                        }
                        complete(.failure(LookAroundLookupTimeoutError()), invokeCancel: true)
                    }
                    let alreadyDone: Bool = state.withLock { slot in
                        if slot.finished { return true }
                        slot.timeoutTask = timer
                        return false
                    }
                    if alreadyDone { timer.cancel() }
                }
                start { result in complete(result) }
                let deferredCancel: Bool = state.withLock { slot in
                    slot.phase = .started
                    let pending = slot.pendingCancel
                    slot.pendingCancel = false
                    return pending
                }
                if deferredCancel { onCancel() }
            }
        } onCancel: {
            complete(.failure(CancellationError()), invokeCancel: true)
        }
    }
}

protocol LookAroundSceneFetching: Sendable {
    func fetchScene(at coordinate: LocationCoordinate) async throws -> MKLookAroundScene?
}

struct MapKitLookAroundSceneFetcher: LookAroundSceneFetching {
    let timeoutSeconds: TimeInterval

    init(timeoutSeconds: TimeInterval = 10) {
        self.timeoutSeconds = timeoutSeconds
    }

    func fetchScene(at coordinate: LocationCoordinate) async throws -> MKLookAroundScene? {
        let requestBox = UncheckedSendableBox(MKLookAroundSceneRequest(coordinate: coordinate.clLocationCoordinate2D))
        return try await LookAroundCancellableBridge.run(
            timeoutSeconds: timeoutSeconds,
            start: { finish in
                requestBox.value.getSceneWithCompletionHandler { scene, error in
                    if let error {
                        finish(.failure(error))
                    } else {
                        finish(.success(scene))
                    }
                }
            },
            onCancel: {
                requestBox.value.cancel()
            }
        )
    }
}

enum LookAroundPhase: Equatable {
    case idle
    case loading(LocationCoordinate)
    case available(LocationCoordinate, MKLookAroundScene)
    case unavailable(LocationCoordinate)
    case failed(LocationCoordinate, String)

    static func == (lhs: LookAroundPhase, rhs: LookAroundPhase) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle):
            return true
        case (.loading(let left), .loading(let right)):
            return left == right
        case (.available(let leftCoord, let leftScene), .available(let rightCoord, let rightScene)):
            return leftCoord == rightCoord && ObjectIdentifier(leftScene) == ObjectIdentifier(rightScene)
        case (.unavailable(let left), .unavailable(let right)):
            return left == right
        case (.failed(let leftCoord, let leftMsg), .failed(let rightCoord, let rightMsg)):
            return leftCoord == rightCoord && leftMsg == rightMsg
        default:
            return false
        }
    }

    var isVisible: Bool {
        if case .idle = self { return false }
        return true
    }

    var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    var activeCoordinate: LocationCoordinate? {
        switch self {
        case .loading(let coord), .available(let coord, _):
            return coord
        case .idle, .unavailable, .failed:
            return nil
        }
    }
}

@MainActor
final class LookAroundController: ObservableObject {
    @Published private(set) var phase: LookAroundPhase = .idle
    @Published private(set) var isExpanded: Bool = false
    @Published internal(set) var openInMapsError: String?

    private let fetcher: any LookAroundSceneFetching
    private var requestTask: Task<Void, Never>?
    private var requestGeneration: UInt64 = 0
    /// Number of controller tasks still executing (including cancelled/superseded tasks until
    /// their cleanup completes), exposed internally for deterministic test synchronization.
    private(set) var activeTaskCount = 0

    init(fetcher: any LookAroundSceneFetching = MapKitLookAroundSceneFetcher()) {
        self.fetcher = fetcher
    }

    deinit {
        requestTask?.cancel()
    }

    static func targetCoordinate(
        applied: LocationCoordinate?,
        desired: LocationCoordinate?,
        visibleRegion: MKCoordinateRegion
    ) -> LocationCoordinate {
        if let applied, Self.region(visibleRegion, contains: applied) {
            return applied
        }
        if let desired, Self.region(visibleRegion, contains: desired) {
            return desired
        }
        return LocationCoordinate(
            latitude: visibleRegion.center.latitude,
            longitude: visibleRegion.center.longitude
        )
    }

    private static func region(_ region: MKCoordinateRegion, contains coordinate: LocationCoordinate) -> Bool {
        guard coordinate.isValid,
              region.center.latitude.isFinite, region.center.longitude.isFinite,
              region.span.latitudeDelta.isFinite, region.span.longitudeDelta.isFinite,
              region.span.latitudeDelta > 0, region.span.longitudeDelta > 0 else {
            return false
        }
        let halfLat = region.span.latitudeDelta * 0.5
        let halfLon = region.span.longitudeDelta * 0.5
        let latDelta = abs(coordinate.latitude - region.center.latitude)
        let lonDelta = abs(Geo.normalizedLongitude(coordinate.longitude - region.center.longitude))
        return latDelta <= halfLat && lonDelta <= halfLon
    }

    func requestLookAround(at coordinate: LocationCoordinate) {
        requestTask?.cancel()
        requestGeneration &+= 1
        openInMapsError = nil
        let generation = requestGeneration
        guard coordinate.isValid else {
            isExpanded = false
            phase = .unavailable(coordinate)
            return
        }
        phase = .loading(coordinate)
        let fetcher = self.fetcher
        activeTaskCount += 1
        requestTask = Task { [weak self] in
            defer {
                if let self {
                    self.activeTaskCount -= 1
                    if self.requestGeneration == generation {
                        self.requestTask = nil
                    }
                }
            }
            do {
                let match = try await LookAroundNearbySearch.resolve(around: coordinate) { candidate in
                    try await fetcher.fetchScene(at: candidate)
                }
                guard let self, !Task.isCancelled, self.requestGeneration == generation else { return }
                if let match {
                    self.phase = .available(match.0, match.1)
                } else {
                    self.isExpanded = false
                    self.phase = .unavailable(coordinate)
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled, self.requestGeneration == generation else { return }
                self.isExpanded = false
                self.phase = .failed(coordinate, error.localizedDescription)
            }
        }
    }

    func toggleExpanded() {
        guard case .available = phase else {
            isExpanded = false
            return
        }
        isExpanded.toggle()
    }

    func dismiss() {
        requestGeneration &+= 1
        requestTask?.cancel()
        requestTask = nil
        isExpanded = false
        openInMapsError = nil
        phase = .idle
    }
}

// MARK: - Map Modes popover UI (Screenshot 2)

struct MapModesPopoverView: View {
    @Binding var mapStyle: MapStyleType
    @Binding var mapElevation3D: Bool
    @Binding var mapShowsTraffic: Bool
    @Binding var mapShowsPlaces: Bool
    @Binding var isKeepingCentered: Bool
    let onClose: () -> Void

    private var activePreset: MapModePreset {
        MapModePreset.active(style: mapStyle, showsTraffic: mapShowsTraffic)
    }

    private var satelliteLabelsBinding: Binding<Bool> {
        Binding(
            get: { MapModePreset.satelliteLabelsEnabled(style: mapStyle) },
            set: { enabled in
                var style = mapStyle
                MapModePreset.setSatelliteLabelsEnabled(enabled, style: &style)
                mapStyle = style
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(L10n.text("map.modes.title", "Map Modes"))
                    .font(Organic.body(14, weight: .bold))
                    .foregroundStyle(Organic.neutral800)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Organic.neutral700)
                        .frame(width: 24, height: 24)
                        .background(Organic.neutral200)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help(L10n.Action.close)
                .accessibilityLabel(L10n.Action.close)
            }

            HStack(spacing: 10) {
                ForEach(MapModePreset.allCases) { preset in
                    presetCard(preset)
                }
            }

            VStack(spacing: 0) {
                if activePreset == .satellite {
                    toggleRow(
                        title: L10n.text("map.modes.labels", "Labels"),
                        subtitle: nil,
                        isOn: satelliteLabelsBinding,
                        disabled: false
                    )
                    Divider().overlay(Organic.neutral300)
                }
                toggleRow(
                    title: L10n.text("map.modes.traffic", "Traffic"),
                    subtitle: MapLayerConfiguration.supportsTraffic(mapStyle)
                        ? nil
                        : MapLayerConfiguration.satelliteLayerUnavailableNote,
                    isOn: $mapShowsTraffic,
                    disabled: !MapLayerConfiguration.supportsTraffic(mapStyle)
                )
                Divider().overlay(Organic.neutral300)
                toggleRow(
                    title: L10n.text("map.modes.places", "Places"),
                    subtitle: MapLayerConfiguration.supportsPlaces(mapStyle)
                        ? nil
                        : MapLayerConfiguration.satelliteLayerUnavailableNote,
                    isOn: $mapShowsPlaces,
                    disabled: !MapLayerConfiguration.supportsPlaces(mapStyle)
                )
                Divider().overlay(Organic.neutral300)
                toggleRow(
                    title: L10n.text("map.modes.terrain3D", "3D terrain"),
                    subtitle: nil,
                    isOn: $mapElevation3D,
                    disabled: false
                )
                Divider().overlay(Organic.neutral300)
                toggleRow(
                    title: L10n.text("map.modes.keepCentered", "Keep location centered"),
                    subtitle: nil,
                    isOn: $isKeepingCentered,
                    disabled: false
                )
            }
            .background(Organic.neutral100)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(Organic.neutral300, lineWidth: 1)
            )

            Text(L10n.text("map.modes.footnote", "Apple MapKit on macOS provides Explore, Driving traffic, and Satellite layers."))
                .font(Organic.body(10.5))
                .foregroundStyle(Organic.neutral700)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 288)
        .background(Organic.bg)
    }

    private func presetCard(_ preset: MapModePreset) -> some View {
        let selected = activePreset == preset
        return Button {
            var style = mapStyle
            var traffic = mapShowsTraffic
            preset.apply(style: &style, showsTraffic: &traffic)
            mapStyle = style
            mapShowsTraffic = traffic
        } label: {
            VStack(spacing: 6) {
                MapModeThumbnail(preset: preset)
                    .frame(width: 78, height: 64)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(selected ? Organic.accent600 : Organic.neutral300, lineWidth: selected ? 2.5 : 1)
                    )
                Text(preset.title)
                    .font(Organic.body(11.5, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Organic.accent700 : Organic.neutral800)
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("map.mode.\(preset.rawValue)")
    }

    private func toggleRow(
        title: String,
        subtitle: String?,
        isOn: Binding<Bool>,
        disabled: Bool
    ) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(Organic.body(12.5, weight: .medium))
                    .foregroundStyle(Organic.neutral800)
                if let subtitle {
                    Text(subtitle)
                        .font(Organic.body(10))
                        .foregroundStyle(Organic.neutral700)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(disabled)
                .accessibilityLabel(title)
                .accessibilityHint(subtitle ?? "")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }
}

private struct MapModeThumbnail: View {
    let preset: MapModePreset

    var body: some View {
        ZStack {
            switch preset {
            case .explore:
                Color(red: 0.23, green: 0.28, blue: 0.34)
                Canvas { context, size in
                    let park = Path(roundedRect: CGRect(x: 6, y: 8, width: 22, height: 22), cornerRadius: 4)
                    context.fill(park, with: .color(Color(red: 0.24, green: 0.45, blue: 0.36)))
                    var road = Path()
                    road.move(to: CGPoint(x: 0, y: size.height * 0.72))
                    road.addLine(to: CGPoint(x: size.width, y: size.height * 0.26))
                    context.stroke(road, with: .color(Color(red: 0.14, green: 0.17, blue: 0.22)), lineWidth: 7)
                    var side = Path()
                    side.move(to: CGPoint(x: size.width * 0.42, y: 0))
                    side.addLine(to: CGPoint(x: size.width * 0.68, y: size.height))
                    context.stroke(side, with: .color(Color(red: 0.38, green: 0.45, blue: 0.54)), lineWidth: 4)
                }
            case .driving:
                Color(red: 0.22, green: 0.26, blue: 0.32)
                Canvas { context, size in
                    var highway = Path()
                    highway.move(to: CGPoint(x: size.width * 0.14, y: size.height))
                    highway.addLine(to: CGPoint(x: size.width * 0.78, y: 0))
                    context.stroke(highway, with: .color(Color(red: 0.85, green: 0.22, blue: 0.24)), lineWidth: 7)
                    var fastLane = Path()
                    fastLane.move(to: CGPoint(x: size.width * 0.52, y: size.height))
                    fastLane.addLine(to: CGPoint(x: size.width * 0.96, y: size.height * 0.38))
                    context.stroke(fastLane, with: .color(Color(red: 0.94, green: 0.74, blue: 0.20)), lineWidth: 5)
                }
            case .satellite:
                LinearGradient(
                    colors: [Color(red: 0.20, green: 0.31, blue: 0.19), Color(red: 0.34, green: 0.41, blue: 0.27)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                Canvas { context, size in
                    var road = Path()
                    road.move(to: CGPoint(x: 0, y: size.height * 0.25))
                    road.addLine(to: CGPoint(x: size.width, y: size.height * 0.78))
                    context.stroke(road, with: .color(Color(red: 0.68, green: 0.69, blue: 0.65)), lineWidth: 6)
                    let block = Path(roundedRect: CGRect(x: 42, y: 12, width: 18, height: 12), cornerRadius: 2)
                    context.fill(block, with: .color(Color(red: 0.76, green: 0.74, blue: 0.69)))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Look Around floating preview card & map pin (Screenshot 3)

struct LookAroundOverlayCard: View {
    @ObservedObject var controller: LookAroundController
    var maxCardSize: CGSize = CGSize(width: 540, height: 340)
    var onRefreshAtMapCenter: (() -> Void)?

    var body: some View {
        Group {
            switch controller.phase {
            case .idle:
                EmptyView()
            case .loading:
                statusPill(
                    text: L10n.text("map.lookAround.loading", "Loading Look Around…"),
                    showsSpinner: true
                )
            case .unavailable:
                statusPill(
                    text: L10n.text("map.lookAround.unavailable", "Look Around isn't available here"),
                    showsSpinner: false
                )
            case .failed(_, let message):
                statusPill(
                    text: message.isEmpty
                        ? L10n.text("map.lookAround.unavailable", "Look Around isn't available here")
                        : message,
                    showsSpinner: false
                )
            case .available(let coordinate, let scene):
                availableCard(coordinate: coordinate, scene: scene)
            }
        }
        .onExitCommand { controller.dismiss() }
    }

    /// Edge-to-edge upper-split card dimensions: fills the offered width cleanly without
    /// pillarboxing while keeping a lower map strip visible underneath (taking priority over
    /// overlapping trailing controls when expanded or on compact heights until dismissed).
    static func cardSize(in available: CGSize, isExpanded: Bool) -> CGSize {
        let width = max(240, available.width)
        let fraction: CGFloat = isExpanded ? 0.65 : 0.40
        let minHeight: CGFloat = isExpanded ? 260 : 180
        let maxHeight: CGFloat = isExpanded ? 480 : 280
        let targetHeight = min(max(minHeight, available.height * fraction), maxHeight)
        return CGSize(width: width, height: max(160, min(available.height, targetHeight)))
    }

    private func availableCard(coordinate: LocationCoordinate, scene: MKLookAroundScene) -> some View {
        let size = Self.cardSize(in: maxCardSize, isExpanded: controller.isExpanded)
        return ZStack(alignment: .top) {
            InteractiveLookAroundView(scene: scene)
                .frame(width: size.width, height: size.height)

            HStack {
                cardIconButton(
                    systemName: controller.isExpanded
                        ? "arrow.down.right.and.arrow.up.left"
                        : "arrow.up.left.and.arrow.down.right",
                    label: controller.isExpanded
                        ? L10n.text("map.lookAround.collapse", "Collapse Look Around")
                        : L10n.text("map.lookAround.expand", "Expand Look Around"),
                    identifier: "map.lookAround.expand"
                ) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        controller.toggleExpanded()
                    }
                }

                Spacer()

                cardIconButton(
                    systemName: "arrow.up.forward.app",
                    label: L10n.text("map.lookAround.openInMaps", "Open in Maps"),
                    identifier: "map.lookAround.openInMaps"
                ) { controller.openInAppleMaps(coordinate) }

                if let onRefreshAtMapCenter {
                    cardIconButton(
                        systemName: "arrow.clockwise",
                        label: L10n.text("map.lookAround.refresh", "Look around here"),
                        identifier: "map.lookAround.refresh",
                        action: onRefreshAtMapCenter
                    )
                }

                Button { controller.dismiss() } label: {
                    Text(L10n.text("map.lookAround.done", "Done"))
                        .font(Organic.body(12, weight: .semibold))
                        .foregroundStyle(Organic.neutral800)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Organic.neutral100.opacity(0.9))
                        .clipShape(Capsule(style: .circular))
                        .overlay(Capsule(style: .circular).stroke(Organic.neutral300, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("map.lookAround.done")
            }
            .padding(10)
        }
        .overlay(alignment: .bottom) {
            if let error = controller.openInMapsError {
                LookAroundOpenErrorBanner(message: error) { controller.openInMapsError = nil }.padding(10)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Organic.neutral300, lineWidth: 1))
        .shadow(color: Organic.shadow.opacity(0.24), radius: 14, y: 6)
        .accessibilityIdentifier("map.lookAround.card")
    }

    private func cardIconButton(
        systemName: String,
        label: String,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Organic.neutral800)
                .frame(width: 30, height: 30)
                .background(Organic.neutral100.opacity(0.9))
                .clipShape(Circle())
                .overlay(Circle().stroke(Organic.neutral300, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }

    private func statusPill(text: String, showsSpinner: Bool) -> some View {
        HStack(spacing: 8) {
            if showsSpinner {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: "binoculars.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Organic.neutral700)
                    .accessibilityHidden(true)
            }
            Text(text)
                .font(Organic.body(12, weight: .medium))
                .foregroundStyle(Organic.neutral800)
                .lineLimit(2)
            if !showsSpinner, let onRefreshAtMapCenter {
                Button(action: onRefreshAtMapCenter) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Organic.neutral700)
                        .frame(width: 22, height: 22)
                        .background(Organic.neutral200)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .help(L10n.text("map.lookAround.refresh", "Look around here"))
                .accessibilityLabel(L10n.text("map.lookAround.refresh", "Look around here"))
                .accessibilityIdentifier("map.lookAround.refresh")
            }
            Button {
                controller.dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(Organic.neutral700)
                    .frame(width: 20, height: 20)
                    .background(Organic.neutral200)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .help(L10n.Action.close)
            .accessibilityLabel(L10n.Action.close)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Organic.neutral100.opacity(0.95))
        .clipShape(Capsule(style: .circular))
        .overlay(Capsule(style: .circular).stroke(Organic.neutral300, lineWidth: 1))
        .shadow(color: Organic.shadow.opacity(0.14), radius: 8, y: 3)
        .accessibilityIdentifier("map.lookAround.status")
        .frame(maxWidth: maxCardSize.width, alignment: .trailing)
    }
}

struct LookAroundMapPinView: View {
    var body: some View {
        ZStack {
            Circle()
                .fill(Organic.accent600)
                .frame(width: 30, height: 30)
                .overlay(Circle().stroke(Organic.neutral100, lineWidth: 2.5))
                .shadow(color: Organic.shadow.opacity(0.25), radius: 5, y: 2)
            Image(systemName: "binoculars.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Organic.neutral100)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text("map.lookAround.pin", "Look Around location"))
    }
}
