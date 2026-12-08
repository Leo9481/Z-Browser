import CoreLocation
import Foundation
import MapKit

/// The time zone where a VPN server's traffic comes out, for pages' clocks
/// (`FingerprintShield`): a page that sees a Vienna address and a Rome clock
/// knows the address isn't where the reader is.
///
/// WireGuard configs don't say where the server is, so the browser asks:
/// - Proton's location service (the one its apps use), through the tunnel,
///   answers with the server's coordinates. It sees the VPN's address only.
/// - Apple's maps turn the coordinates into a time zone. That request goes
///   out from the app like the system's own map lookups, with the server's
///   place, not the reader's.
enum VPNTimeZone {
    static let locationURL = URL(string: "https://api.protonvpn.ch/vpn/location")!

    /// The coordinates in Proton's answer: `{"Lat": 48.2, "Long": 16.37, …}`.
    static func coordinate(from data: Data) -> CLLocationCoordinate2D? {
        struct Answer: Decodable {
            let lat: Double
            let long: Double
            enum CodingKeys: String, CodingKey {
                case lat = "Lat"
                case long = "Long"
            }
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { return nil }
        let coordinate = CLLocationCoordinate2D(latitude: answer.lat, longitude: answer.long)
        return CLLocationCoordinate2DIsValid(coordinate) ? coordinate : nil
    }

    /// The zone's identifier (like "Europe/Vienna"), or nil if either
    /// question went unanswered.
    static func lookUp(through configuration: URLSessionConfiguration) async -> String? {
        configuration.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let answer = try? await session.data(from: locationURL),
              (answer.1 as? HTTPURLResponse)?.statusCode == 200,
              let coordinate = coordinate(from: answer.0) else { return nil }
        return await timeZone(at: coordinate)?.identifier
    }

    private static func timeZone(at coordinate: CLLocationCoordinate2D) async -> TimeZone? {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        if #available(iOS 26, *) {
            guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
            return try? await request.mapItems.first?.timeZone
        } else {
            return try? await CLGeocoder().reverseGeocodeLocation(location).first?.timeZone
        }
    }
}
