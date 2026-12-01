import Foundation
import Observation
import Security

/// The reader's own details, for filling forms: name, contact and address.
struct ContactInfo: Codable, Equatable {
    var givenName = ""
    var familyName = ""
    var organization = ""
    var email = ""
    var phone = ""
    /// ISO 3166 region code, e.g. "IT". Decides the address's fields.
    var country = ""
    var line1 = ""
    var line2 = ""
    var city = ""
    var region = ""
    var postalCode = ""

    var isEmpty: Bool { self == ContactInfo(country: country) }

    var fullName: String {
        [givenName, familyName].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The values a page's fields are filled with, by the kind the page
    /// script reads from each field (see `AutofillBridge`).
    func fillValues(locale: Locale = .current) -> [String: Any] {
        var values: [String: Any] = [:]
        func put(_ key: String, _ value: String) {
            if !value.isEmpty { values[key] = value }
        }
        put("given", givenName)
        put("family", familyName)
        put("name", fullName)
        put("organization", organization)
        put("email", email)
        put("tel", phone)
        put("line1", line1)
        put("line2", line2)
        put("street", [line1, line2].filter { !$0.isEmpty }.joined(separator: "\n"))
        put("city", city)
        put("region", region)
        put("postal", postalCode)
        if !country.isEmpty {
            // A country list may hold codes or names, in English or the
            // page's language: every spelling goes, the script picks one.
            var names = [country]
            for identifier in [locale.identifier, "en"] {
                if let name = Locale(identifier: identifier).localizedString(forRegionCode: country) {
                    names.append(name)
                }
            }
            values["country"] = names
        }
        return values
    }
}

/// The parts of an address, in the order a country writes them.
enum AddressField: String, CaseIterable, Identifiable {
    case line1, line2, city, region, postalCode

    var id: String { rawValue }
}

/// How one country writes an address: its fields in order, and what it
/// calls them.
struct AddressFormat: Equatable {
    let fields: [AddressField]
    let cityLabel: String
    let regionLabel: String
    let postalLabel: String

    static func `for`(_ country: String) -> AddressFormat {
        let street: [AddressField] = [.line1, .line2]
        switch country.uppercased() {
        case "US":
            return AddressFormat(fields: street + [.city, .region, .postalCode],
                                 cityLabel: "City", regionLabel: "State", postalLabel: "ZIP code")
        case "CA":
            return AddressFormat(fields: street + [.city, .region, .postalCode],
                                 cityLabel: "City", regionLabel: "Province", postalLabel: "Postal code")
        case "AU":
            return AddressFormat(fields: street + [.city, .region, .postalCode],
                                 cityLabel: "Suburb", regionLabel: "State", postalLabel: "Postcode")
        case "GB":
            return AddressFormat(fields: street + [.city, .region, .postalCode],
                                 cityLabel: "Town or city", regionLabel: "County (optional)", postalLabel: "Postcode")
        case "IE":
            return AddressFormat(fields: street + [.city, .region, .postalCode],
                                 cityLabel: "Town or city", regionLabel: "County", postalLabel: "Eircode")
        case "IT":
            return AddressFormat(fields: street + [.postalCode, .city, .region],
                                 cityLabel: "City", regionLabel: "Province", postalLabel: "CAP")
        case "ES", "MX", "AR":
            return AddressFormat(fields: street + [.postalCode, .city, .region],
                                 cityLabel: "City", regionLabel: "Province", postalLabel: "Postal code")
        case "BR":
            return AddressFormat(fields: street + [.city, .region, .postalCode],
                                 cityLabel: "City", regionLabel: "State", postalLabel: "CEP")
        case "DE", "AT", "CH", "LI", "FR", "BE", "NL", "LU", "DK", "SE", "NO", "FI", "IS",
             "PL", "CZ", "SK", "SI", "HR", "HU", "PT", "GR", "EE", "LV", "LT", "MC", "SM", "VA":
            let postal = ["DE": "PLZ", "AT": "PLZ", "CH": "PLZ", "LI": "PLZ"][country.uppercased()] ?? "Postal code"
            return AddressFormat(fields: street + [.postalCode, .city],
                                 cityLabel: "City", regionLabel: "Region", postalLabel: postal)
        case "JP":
            return AddressFormat(fields: [.postalCode, .region, .city] + street,
                                 cityLabel: "City", regionLabel: "Prefecture", postalLabel: "Postal code")
        case "CN", "KR", "TW":
            return AddressFormat(fields: [.postalCode, .region, .city] + street,
                                 cityLabel: "City", regionLabel: "Province", postalLabel: "Postal code")
        case "IN":
            return AddressFormat(fields: street + [.city, .region, .postalCode],
                                 cityLabel: "City", regionLabel: "State", postalLabel: "PIN code")
        default:
            return AddressFormat(fields: street + [.city, .region, .postalCode],
                                 cityLabel: "City", regionLabel: "State / province / region", postalLabel: "Postal code")
        }
    }

    func label(for field: AddressField) -> String {
        switch field {
        case .line1: "Street and number"
        case .line2: "Apartment, floor, etc. (optional)"
        case .city: cityLabel
        case .region: regionLabel
        case .postalCode: postalLabel
        }
    }
}

/// The contact info, kept in the Keychain on this iPhone only. Without the
/// lock it fills like any form helper; with it, every look and every fill
/// asks for Face ID or the passcode. A password-protected backup carries it.
@MainActor
@Observable
final class ContactInfoStore {
    static let shared = ContactInfoStore()

    nonisolated static let service = "io.github.leo9481.zenbrowser.contactinfo"
    private static let account = "profile"

    private(set) var info: ContactInfo

    private init() {
        info = Self.load()
    }

    /// Reads it again, after a backup brought it back.
    func reload() {
        info = Self.load()
    }

    private static func load() -> ContactInfo {
        var info = CredentialKeychain.get(service: service, account: account)
            .flatMap { try? JSONDecoder().decode(ContactInfo.self, from: $0) } ?? ContactInfo()
        if info.country.isEmpty { info.country = Locale.current.region?.identifier ?? "" }
        return info
    }

    func save(_ info: ContactInfo) {
        self.info = info
        guard let data = try? JSONEncoder().encode(info) else { return }
        _ = CredentialKeychain.set(
            data, service: Self.service, account: Self.account,
            accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        )
    }

    func erase() {
        CredentialKeychain.delete(service: Self.service, account: Self.account)
        info = ContactInfo(country: Locale.current.region?.identifier ?? "")
    }

    /// Countries for the picker, by name in the reader's language.
    nonisolated static func countries(locale: Locale = .current) -> [(code: String, name: String)] {
        Locale.Region.isoRegions
            .map(\.identifier)
            .filter { $0.count == 2 && $0.allSatisfy(\.isLetter) }
            .compactMap { code in locale.localizedString(forRegionCode: code).map { (code, $0) } }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
