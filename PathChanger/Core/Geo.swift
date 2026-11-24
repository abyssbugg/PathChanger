//
//  Geo.swift
//  PathChanger
//
//  Single source of truth for spherical geodesic math.
//
//  Before this existed the haversine formula was implemented six times across
//  RouteInterpolator, RouteLibrary, CloudSync, MovementPhysics (twice) and
//  RouteStateManager, each with its own copy of the Earth radius. Callers now share one
//  implementation and one constant.
//
//  These are deliberately unguarded primitives: they perform no coordinate validation so
//  that callers can apply the validation policy appropriate to their context (for example
//  `RouteInterpolator` returns 0 for invalid input, whereas `RouteRecorder` assumes it has
//  already filtered). Validate before calling if the result matters.
//
//  Note: `MapService` and `GPXParser` use `CLLocation.distance(from:)` instead, which is
//  ellipsoidal rather than spherical and therefore returns slightly different values for
//  the same pair of points. Unifying those two is tracked separately.
//

import Foundation

enum Geo {

    /// Mean Earth radius in meters. Sourced from `AppConstants` so the value is declared once.
    static var earthRadiusMeters: Double {
        AppConstants.Simulation.earthRadiusMeters
    }

    /// Great-circle distance between two coordinates, in meters (haversine).
    /// A non-finite coordinate is infinitely far, not zero: NaN comparisons are all
    /// false, so returning NaN (or a clamped 0) would read as "same point" to callers.
    static func distance(from: LocationCoordinate, to: LocationCoordinate) -> Double {
        guard from.latitude.isFinite, from.longitude.isFinite,
              to.latitude.isFinite, to.longitude.isFinite else {
            return .infinity
        }
        let lat1 = from.latitude * .pi / 180
        let lat2 = to.latitude * .pi / 180
        let deltaLat = (to.latitude - from.latitude) * .pi / 180
        let deltaLon = (to.longitude - from.longitude) * .pi / 180

        var haversineTerm = sin(deltaLat / 2) * sin(deltaLat / 2)
            + cos(lat1) * cos(lat2) * sin(deltaLon / 2) * sin(deltaLon / 2)
        // Rounding can push the term a hair past 1.0 (near-antipodal points), which
        // makes sqrt(1 - term) NaN and the whole distance NaN.
        haversineTerm = min(1, max(0, haversineTerm))
        let angularDistance = 2 * atan2(sqrt(haversineTerm), sqrt(1 - haversineTerm))

        return earthRadiusMeters * angularDistance
    }

    /// Total great-circle length of a polyline, in meters.
    static func totalDistance(of coordinates: [LocationCoordinate]) -> Double {
        guard coordinates.count > 1 else { return 0 }

        var total: Double = 0
        for index in 1..<coordinates.count {
            total += distance(from: coordinates[index - 1], to: coordinates[index])
        }
        return total
    }

    /// Initial bearing from one coordinate to another, normalized to 0..<360 degrees.
    static func bearing(from: LocationCoordinate, to: LocationCoordinate) -> Double {
        let lat1 = from.latitude * .pi / 180
        let lat2 = to.latitude * .pi / 180
        let deltaLon = (to.longitude - from.longitude) * .pi / 180

        let yComponent = sin(deltaLon) * cos(lat2)
        let xComponent = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(deltaLon)

        return normalizedDegrees(atan2(yComponent, xComponent) * 180 / .pi)
    }

    /// Project a coordinate along a bearing for a given distance.
    static func move(
        from: LocationCoordinate,
        distanceMeters: Double,
        bearingDegrees: Double
    ) -> LocationCoordinate {
        let angularDistance = distanceMeters / earthRadiusMeters
        let bearing = normalizedDegrees(bearingDegrees) * .pi / 180

        let lat1 = from.latitude * .pi / 180
        let lon1 = from.longitude * .pi / 180

        // asin's domain is [-1, 1]; rounding can push the argument a hair outside it.
        let sinLat2 = sin(lat1) * cos(angularDistance) + cos(lat1) * sin(angularDistance) * cos(bearing)
        let lat2 = asin(min(1, max(-1, sinLat2)))
        let lon2 = lon1 + atan2(
            sin(bearing) * sin(angularDistance) * cos(lat1),
            cos(angularDistance) - sin(lat1) * sin(lat2)
        )

        return LocationCoordinate(
            latitude: lat2 * 180 / .pi,
            longitude: normalizedLongitude(lon2 * 180 / .pi)
        )
    }

    /// The point `fraction` (0...1) of the way from one coordinate to another, latitude
    /// and longitude interpolated linearly along the shorter way round: a leg across the
    /// 180° meridian goes over it, not back through 0°. The longitude is normalized into
    /// -180...180. A leg spanning less than 180° of longitude gives exactly the plain
    /// linear interpolation.
    static func interpolate(
        from start: LocationCoordinate,
        to end: LocationCoordinate,
        fraction: Double
    ) -> LocationCoordinate {
        var deltaLon = end.longitude - start.longitude
        if deltaLon > 180 {
            deltaLon -= 360
        } else if deltaLon < -180 {
            deltaLon += 360
        }
        return LocationCoordinate(
            latitude: start.latitude + (end.latitude - start.latitude) * fraction,
            longitude: normalizedLongitude(start.longitude + deltaLon * fraction)
        )
    }

    /// Normalize an angle in degrees to 0..<360.
    static func normalizedDegrees(_ degrees: Double) -> Double {
        let remainder = degrees.truncatingRemainder(dividingBy: 360)
        return remainder < 0 ? remainder + 360 : remainder
    }

    /// Normalize a longitude into -180...180. A longitude already in range (180 and -180
    /// included) is returned unchanged.
    static func normalizedLongitude(_ longitude: Double) -> Double {
        guard longitude.isFinite, !(-180...180).contains(longitude) else { return longitude }
        return normalizedDegrees(longitude + 180) - 180
    }
}
