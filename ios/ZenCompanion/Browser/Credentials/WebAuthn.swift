import CryptoKit
import Foundation

/// The byte formats of WebAuthn (passkeys) that Z-Browser answers itself.
///
/// iOS lets only browsers that hold Apple's web-browser entitlement use the
/// system's passkeys in a web view, and a sideloaded app can't hold it. So
/// Z-Browser is its own authenticator: it makes the keys, keeps them on this
/// iPhone and answers the page's `navigator.credentials` calls with the same
/// bytes any passkey manager sends. Attestation is always "none", which every
/// consumer site accepts.
enum WebAuthn {
    /// Authenticator data flags (WebAuthn §6.1).
    enum Flag {
        static let userPresent: UInt8 = 0x01
        static let userVerified: UInt8 = 0x04
        static let backupEligible: UInt8 = 0x08
        static let backedUp: UInt8 = 0x10
        static let attestedData: UInt8 = 0x40
    }

    /// ES256 (ECDSA P-256 with SHA-256), the only algorithm offered.
    static let es256 = -7

    /// All zeros: no attestation, so no model to name.
    static let aaguid = Data(count: 16)

    // MARK: Authenticator data

    /// `rpIdHash | flags | signCount`, plus the new credential on creation.
    static func authenticatorData(
        rpID: String,
        flags: UInt8,
        signCount: UInt32 = 0,
        credentialID: Data? = nil,
        publicKey: P256.Signing.PublicKey? = nil
    ) -> Data {
        var data = Data(SHA256.hash(data: Data(rpID.utf8)))
        var flags = flags
        if credentialID != nil, publicKey != nil { flags |= Flag.attestedData }
        data.append(flags)
        data.append(contentsOf: withUnsafeBytes(of: signCount.bigEndian, Array.init))
        if let credentialID, let publicKey {
            data.append(aaguid)
            data.append(contentsOf: withUnsafeBytes(of: UInt16(credentialID.count).bigEndian, Array.init))
            data.append(credentialID)
            data.append(coseKey(publicKey))
        }
        return data
    }

    /// The public key as a COSE_Key map: kty EC2, alg ES256, crv P-256, x, y.
    static func coseKey(_ key: P256.Signing.PublicKey) -> Data {
        // x963 is 0x04 | x (32) | y (32).
        let point = key.x963Representation
        let x = point.subdata(in: 1..<33)
        let y = point.subdata(in: 33..<65)
        return CBOR.map([
            (.unsigned(1), .unsigned(2)),
            (.unsigned(3), .negative(Int64(es256))),
            (.negative(-1), .unsigned(1)),
            (.negative(-2), .bytes(x)),
            (.negative(-3), .bytes(y)),
        ]).encoded
    }

    /// `{fmt: "none", attStmt: {}, authData}`, keys in canonical CBOR order.
    static func attestationObject(authenticatorData: Data) -> Data {
        CBOR.map([
            (.text("fmt"), .text("none")),
            (.text("attStmt"), .map([])),
            (.text("authData"), .bytes(authenticatorData)),
        ]).encoded
    }

    // MARK: Client data

    /// The JSON the site checks: what was asked, its challenge, and the
    /// origin, which comes from the address the browser loaded and never
    /// from the page.
    /// [topOrigin] is the page's origin for a request from a frame inside it;
    /// a frame of another origin is marked cross-origin, as browsers do.
    static func clientDataJSON(type: String, challenge: Data, origin: String, topOrigin: String? = nil) -> Data {
        var json = "{\"type\":\"\(type)\",\"challenge\":\"\(challenge.base64URLNoPad)\","
            + "\"origin\":\"\(jsonEscaped(origin))\","
        if let topOrigin, topOrigin != origin {
            json += "\"crossOrigin\":true,\"topOrigin\":\"\(jsonEscaped(topOrigin))\"}"
        } else {
            json += "\"crossOrigin\":false}"
        }
        return Data(json.utf8)
    }

    private static func jsonEscaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// `https://host` with the port only when it isn't the scheme's default,
    /// as the WebAuthn origin is serialized.
    static func origin(scheme: String, host: String, port: Int) -> String {
        let scheme = scheme.lowercased()
        let host = host.lowercased()
        let isDefault = port == 0 || (scheme == "https" && port == 443) || (scheme == "http" && port == 80)
        return isDefault ? "\(scheme)://\(host)" : "\(scheme)://\(host):\(port)"
    }

    /// Passkeys need a secure page: https, or http on this device itself.
    static func isSecure(scheme: String, host: String) -> Bool {
        let scheme = scheme.lowercased()
        let host = host.lowercased()
        if scheme == "https" { return !host.isEmpty }
        return scheme == "http" && (host == "localhost" || host.hasSuffix(".localhost") || host == "127.0.0.1")
    }

    // MARK: Relying party

    /// Hosting services where every customer gets a subdomain, and public
    /// suffixes the country rule in `BrowsingData.site` misses: one owner
    /// must not reach the passkeys, passwords or usernames of another
    /// through the shared parent.
    static let sharedHostingSuffixes: Set<String> = [
        "gouv.fr", "gob.mx", "gob.es", "gob.ar", "gob.pe", "gub.uy", "govt.nz", "gv.at",
        "me.uk", "ltd.uk", "plc.uk", "nhs.uk", "police.uk", "sch.uk", "nic.in", "gov.in",
        "myshopify.com", "googleapis.com", "github.dev", "codeberg.page", "readthedocs.io",
        "pythonanywhere.com", "deno.dev", "railway.app", "web.core.windows.net",
        "github.io", "gitlab.io", "vercel.app", "netlify.app", "pages.dev", "workers.dev",
        "herokuapp.com", "blogspot.com", "web.app", "firebaseapp.com", "appspot.com",
        "azurewebsites.net", "cloudfront.net", "glitch.me", "onrender.com", "fly.dev",
        "repl.co", "replit.app", "surge.sh", "wordpress.com", "tumblr.com", "neocities.org",
        "s3.amazonaws.com", "translate.goog", "ngrok.io", "ngrok-free.app",
    ]

    /// The part of a host that one owner controls (its registrable domain),
    /// counting shared hosting services as public.
    static func registrableDomain(of host: String) -> String? {
        let host = host.lowercased()
        // The longest suffix wins (`web.core.windows.net` over a shorter one).
        if let suffix = sharedHostingSuffixes.filter({ host.hasSuffix("." + $0) }).max(by: { $0.count < $1.count }) {
            let rest = host.dropLast(suffix.count + 1)
            guard let owner = rest.split(separator: ".").last else { return nil }
            return "\(owner).\(suffix)"
        }
        if sharedHostingSuffixes.contains(host) { return nil }
        return BrowsingData.site(of: host)
    }

    /// Whether a password or username saved on [savedHost] may be offered
    /// on a page of [host]: anywhere in the page owner's registrable domain,
    /// and on a page that is itself a shared suffix (`github.io`) only when
    /// saved on that very host.
    static func offers(savedHost: String, onHost host: String) -> Bool {
        let host = host.lowercased()
        let saved = savedHost.lowercased()
        guard !host.isEmpty else { return false }
        guard let owner = registrableDomain(of: host) else { return saved == host }
        return BrowsingData.host(saved, isIn: owner)
    }

    /// The origin of the page at [url], as `location.origin` reports it.
    static func origin(of url: URL?) -> String? {
        guard let url, let scheme = url.scheme, let host = url.host, !host.isEmpty else { return nil }
        return origin(scheme: scheme, host: host, port: url.port ?? 0)
    }

    /// The relying party a page may name (WebAuthn §5.1.3): the page's own
    /// host, or a parent of it that is still the same owner's domain. An IP
    /// address can only name itself.
    static func isValid(rpID: String, forHost host: String) -> Bool {
        let rpID = rpID.lowercased()
        let host = host.lowercased()
        guard !rpID.isEmpty, !rpID.hasPrefix("."), !rpID.hasSuffix(".") else { return false }
        if rpID == host { return isIPAddress(host) || host == "localhost" || registrableDomain(of: host) != nil }
        guard !isIPAddress(host), host.hasSuffix("." + rpID) else { return false }
        guard let owned = registrableDomain(of: host) else { return false }
        return rpID == owned || rpID.hasSuffix("." + owned)
    }

    private static func isIPAddress(_ host: String) -> Bool {
        host.contains(":") || host.split(separator: ".").allSatisfy { Int($0) != nil }
    }
}

// MARK: - CBOR

/// Just enough CBOR (RFC 8949) to write what an authenticator sends.
indirect enum CBOR {
    case unsigned(UInt64)
    /// A negative integer, as itself (-7, not 6).
    case negative(Int64)
    case bytes(Data)
    case text(String)
    case map([(CBOR, CBOR)])

    var encoded: Data {
        switch self {
        case .unsigned(let value):
            return Self.head(major: 0, value)
        case .negative(let value):
            return Self.head(major: 1, UInt64(-1 - value))
        case .bytes(let data):
            return Self.head(major: 2, UInt64(data.count)) + data
        case .text(let text):
            let utf8 = Data(text.utf8)
            return Self.head(major: 3, UInt64(utf8.count)) + utf8
        case .map(let pairs):
            var data = Self.head(major: 5, UInt64(pairs.count))
            for (key, value) in pairs {
                data.append(key.encoded)
                data.append(value.encoded)
            }
            return data
        }
    }

    private static func head(major: UInt8, _ value: UInt64) -> Data {
        let type = major << 5
        switch value {
        case 0..<24:
            return Data([type | UInt8(value)])
        case 24...0xFF:
            return Data([type | 24, UInt8(value)])
        case 0x100...0xFFFF:
            return Data([type | 25]) + Data(withUnsafeBytes(of: UInt16(value).bigEndian, Array.init))
        case 0x10000...0xFFFF_FFFF:
            return Data([type | 26]) + Data(withUnsafeBytes(of: UInt32(value).bigEndian, Array.init))
        default:
            return Data([type | 27]) + Data(withUnsafeBytes(of: value.bigEndian, Array.init))
        }
    }
}
