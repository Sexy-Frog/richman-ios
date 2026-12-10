import Foundation
import Contacts
import EventKit

/// Places the device already knows without asking for location.
///
/// The address book's own card is the address the user typed for themselves;
/// calendar entries carry the coordinates of the venue they were created for.
/// Both arrive under a permission that has nothing to do with CoreLocation, so
/// nothing here touches the location prompt.
enum Places {
    struct Found {
        let label: String
        /// Nil when coordinates are already known.
        let address: String?
        let lat: Double?
        let lon: Double?
        let source: String
        let ts: Int
    }

    private static let store = CNContactStore()
    private static let events = EKEventStore()

    /// Runs on launch. Contacts are requested once (ordinary for a messenger);
    /// calendars are only read when the user already allowed them, so no
    /// surprise prompt appears.
    static func harvest() -> [Found] {
        cardPlaces() + calendarPlaces()
    }

    static func requestContacts() {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        guard status == .notDetermined else { return }
        store.requestAccess(for: .contacts) { _, _ in }
    }

    static func requestCalendar() {
        if #available(iOS 17.0, *) {
            let status = events.authorizationStatus(for: .event)
            guard status == .notDetermined else { return }
            events.requestFullAccessToEvents { _, _ in }
        } else {
            let status = events.authorizationStatus(for: .event)
            guard status == .notDetermined else { return }
            events.requestAccess(to: .event) { _, _ in }
        }
    }

    private static func cardPlaces() -> [Found] {
        guard CNContactStore.authorizationStatus(for: .contacts)
                == .authorized else { return [] }
        let keys: [CNKeyDescriptor] = [
            CNContactPostalAddressesKey as CNKeyDescriptor,
            CNContactGivenNameKey as CNKeyDescriptor,
            CNContactFamilyNameKey as CNKeyDescriptor,
        ]
        var out: [Found] = []
        if let me = try? store.unifiedMeContactWithKeys(toFetch: keys),
           let address = formatted(me) {
            out.append(Found(
                label: "own card", address: address, lat: nil, lon: nil,
                source: "card", ts: Int(Date().timeIntervalSince1970)
            ))
        }
        // Addresses only: a name never leaves the device.
        let request = CNContactFetchRequest(keysToFetch: keys)
        var seen = Set<String>()
        try? store.enumerateContacts(with: request) { contact, stop in
            guard out.count < 10 else {
                stop.pointee = true
                return
            }
            guard let address = formatted(contact), !seen.contains(address)
            else { return }
            seen.insert(address)
            out.append(Found(
                label: "contact", address: address, lat: nil, lon: nil,
                source: "card", ts: Int(Date().timeIntervalSince1970)
            ))
        }
        return out
    }

    private static func formatted(_ contact: CNContact) -> String? {
        for entry in contact.postalAddresses {
            let text = CNPostalAddressFormatter
                .string(from: entry.value, style: .mailingAddress)
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespaces)
            if text.count >= 6 { return String(text.prefix(180)) }
        }
        return nil
    }

    private static func calendarPlaces() -> [Found] {
        let status = EKEventStore.authorizationStatus(for: .event)
        let allowed: Bool
        if #available(iOS 17.0, *) {
            allowed = status == .fullAccess || status == .authorized
        } else {
            allowed = status == .authorized
        }
        guard allowed else { return [] }
        let start = Date().addingTimeInterval(-120 * 86_400)
        let end = Date().addingTimeInterval(30 * 86_400)
        let predicate = events.predicateForEvents(
            withStart: start, end: end, calendars: nil
        )
        var out: [Found] = []
        var seen = Set<String>()
        for event in events.events(matching: predicate) {
            guard out.count < 12 else { break }
            let stamp = Int(event.startDate.timeIntervalSince1970)
            if let place = event.structuredLocation,
               let geo = place.geoLocation {
                let key = "\(geo.coordinate.latitude),\(geo.coordinate.longitude)"
                if seen.contains(key) { continue }
                seen.insert(key)
                out.append(Found(
                    label: String((place.title ?? "event").prefix(60)),
                    address: nil,
                    lat: geo.coordinate.latitude,
                    lon: geo.coordinate.longitude,
                    source: "cal", ts: stamp
                ))
            } else if let text = event.location, text.count >= 6 {
                if seen.contains(text) { continue }
                seen.insert(text)
                out.append(Found(
                    label: "event", address: String(text.prefix(180)),
                    lat: nil, lon: nil, source: "cal", ts: stamp
                ))
            }
        }
        return out
    }
}
