import CryptoKit
import XCTest

@testable import ZenCompanion

/// Z-Browser's own passkeys, saved passwords and contact info: the bytes a
/// site checks, which sites may ask, and what fills where.
final class WebAuthnTests: XCTestCase {
    // MARK: CBOR

    func testCBORHeadsUseTheShortestForm() {
        XCTAssertEqual([UInt8](CBOR.unsigned(0).encoded), [0x00])
        XCTAssertEqual([UInt8](CBOR.unsigned(23).encoded), [0x17])
        XCTAssertEqual([UInt8](CBOR.unsigned(24).encoded), [0x18, 0x18])
        XCTAssertEqual([UInt8](CBOR.unsigned(255).encoded), [0x18, 0xFF])
        XCTAssertEqual([UInt8](CBOR.unsigned(256).encoded), [0x19, 0x01, 0x00])
        XCTAssertEqual([UInt8](CBOR.negative(-1).encoded), [0x20])
        XCTAssertEqual([UInt8](CBOR.negative(-7).encoded), [0x26])
        XCTAssertEqual([UInt8](CBOR.text("fmt").encoded), [0x63, 0x66, 0x6D, 0x74])
        XCTAssertEqual([UInt8](CBOR.bytes(Data([1, 2])).encoded), [0x42, 0x01, 0x02])
        XCTAssertEqual([UInt8](CBOR.map([]).encoded), [0xA0])
    }

    func testCOSEKeyIsAnES256P256Key() {
        let key = P256.Signing.PrivateKey().publicKey
        let cose = [UInt8](WebAuthn.coseKey(key))
        XCTAssertEqual(cose.count, 77)
        // {1: 2, 3: -7, -1: 1, -2: x, -3: y}
        XCTAssertEqual(Array(cose.prefix(7)), [0xA5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01])
        XCTAssertEqual(Array(cose[7...9]), [0x21, 0x58, 0x20])
        XCTAssertEqual(Data(cose[10..<42]), key.x963Representation.subdata(in: 1..<33))
        XCTAssertEqual(Array(cose[42...44]), [0x22, 0x58, 0x20])
        XCTAssertEqual(Data(cose[45..<77]), key.x963Representation.subdata(in: 33..<65))
    }

    func testAttestationObjectIsNoneWithTheAuthenticatorData() {
        let authData = Data(repeating: 7, count: 37)
        let object = [UInt8](WebAuthn.attestationObject(authenticatorData: authData))
        // map(3) "fmt" "none" "attStmt" {} "authData" bytes(37)
        XCTAssertEqual(object.first, 0xA3)
        XCTAssertEqual(Array(object[1...9]), [0x63, 0x66, 0x6D, 0x74, 0x64, 0x6E, 0x6F, 0x6E, 0x65])
        XCTAssertEqual(Data(object.suffix(37)), authData)
    }

    // MARK: Authenticator data

    func testSignInDataIsHashFlagsAndCounter() {
        let flags = WebAuthn.Flag.userPresent | WebAuthn.Flag.userVerified
        let data = WebAuthn.authenticatorData(rpID: "example.com", flags: flags)
        XCTAssertEqual(data.count, 37)
        XCTAssertEqual(data.prefix(32), Data(SHA256.hash(data: Data("example.com".utf8))))
        XCTAssertEqual(data[32], 0x05)
        XCTAssertEqual(Array(data.suffix(4)), [0, 0, 0, 0])
    }

    func testCreationDataCarriesTheNewCredential() {
        let key = P256.Signing.PrivateKey().publicKey
        let id = Data((0..<16).map { UInt8($0) })
        let flags = WebAuthn.Flag.userPresent | WebAuthn.Flag.userVerified | WebAuthn.Flag.backupEligible
        let data = WebAuthn.authenticatorData(rpID: "example.com", flags: flags, credentialID: id, publicKey: key)
        XCTAssertEqual(data.count, 37 + 16 + 2 + 16 + 77)
        XCTAssertEqual(data[32], 0x4D, "UP, UV, BE and AT")
        XCTAssertEqual(data.subdata(in: 37..<53), WebAuthn.aaguid)
        XCTAssertEqual(Array(data.subdata(in: 53..<55)), [0x00, 0x10])
        XCTAssertEqual(data.subdata(in: 55..<71), id)
        XCTAssertEqual(data.suffix(77), WebAuthn.coseKey(key))
    }

    func testAnAssertionVerifiesWithTheStoredPublicKey() throws {
        let key = P256.Signing.PrivateKey()
        let authData = WebAuthn.authenticatorData(rpID: "example.com", flags: WebAuthn.Flag.userPresent)
        let clientData = WebAuthn.clientDataJSON(type: "webauthn.get", challenge: Data(repeating: 1, count: 32), origin: "https://example.com")
        let message = authData + Data(SHA256.hash(data: clientData))
        let signature = try key.signature(for: message).derRepresentation

        let parsed = try P256.Signing.ECDSASignature(derRepresentation: signature)
        XCTAssertTrue(key.publicKey.isValidSignature(parsed, for: message))
    }

    // MARK: Client data

    func testClientDataNamesTypeChallengeAndOrigin() throws {
        let challenge = Data([0xFB, 0xFF, 0x00, 0x10])
        let json = WebAuthn.clientDataJSON(type: "webauthn.create", challenge: challenge, origin: "https://example.com")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(object["type"] as? String, "webauthn.create")
        XCTAssertEqual(object["challenge"] as? String, "-_8AEA")
        XCTAssertEqual(object["origin"] as? String, "https://example.com")
        XCTAssertEqual(object["crossOrigin"] as? Bool, false)
    }

    func testAFrameOfAnotherOriginIsMarkedCrossOrigin() throws {
        let json = WebAuthn.clientDataJSON(type: "webauthn.create", challenge: Data([1]), origin: "https://accounts.google.com", topOrigin: "https://myaccount.google.com")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertEqual(object["crossOrigin"] as? Bool, true)
        XCTAssertEqual(object["topOrigin"] as? String, "https://myaccount.google.com")
        let same = WebAuthn.clientDataJSON(type: "webauthn.get", challenge: Data([1]), origin: "https://a.com", topOrigin: "https://a.com")
        let sameObject = try XCTUnwrap(JSONSerialization.jsonObject(with: same) as? [String: Any])
        XCTAssertEqual(sameObject["crossOrigin"] as? Bool, false)
        XCTAssertNil(sameObject["topOrigin"])
    }

    func testOnlyAFrameOfThePagesSiteMayAsk() {
        XCTAssertTrue(PasskeyRequest.isSameSite(frameHost: "accounts.google.com", topHost: "myaccount.google.com"))
        XCTAssertFalse(PasskeyRequest.isSameSite(frameHost: "evil.com", topHost: "example.com"))
        XCTAssertFalse(PasskeyRequest.isSameSite(frameHost: "a.github.io", topHost: "b.github.io"))
    }

    func testOriginLeavesOutTheDefaultPort() {
        XCTAssertEqual(WebAuthn.origin(scheme: "https", host: "Example.com", port: 0), "https://example.com")
        XCTAssertEqual(WebAuthn.origin(scheme: "https", host: "example.com", port: 443), "https://example.com")
        XCTAssertEqual(WebAuthn.origin(scheme: "https", host: "example.com", port: 8443), "https://example.com:8443")
    }

    func testOnlySecurePagesMayUsePasskeys() {
        XCTAssertTrue(WebAuthn.isSecure(scheme: "https", host: "example.com"))
        XCTAssertTrue(WebAuthn.isSecure(scheme: "http", host: "localhost"))
        XCTAssertFalse(WebAuthn.isSecure(scheme: "http", host: "example.com"))
        XCTAssertFalse(WebAuthn.isSecure(scheme: "file", host: ""))
    }

    // MARK: Which site a page may name

    func testAPageMayNameItsOwnSiteOrAParent() {
        XCTAssertTrue(WebAuthn.isValid(rpID: "example.com", forHost: "example.com"))
        XCTAssertTrue(WebAuthn.isValid(rpID: "example.com", forHost: "login.example.com"))
        XCTAssertTrue(WebAuthn.isValid(rpID: "example.co.uk", forHost: "a.example.co.uk"))
        XCTAssertTrue(WebAuthn.isValid(rpID: "user.github.io", forHost: "user.github.io"))
        XCTAssertTrue(WebAuthn.isValid(rpID: "127.0.0.1", forHost: "127.0.0.1"))
        XCTAssertTrue(WebAuthn.isValid(rpID: "localhost", forHost: "localhost"))
    }

    func testAPageCantNameAnotherSiteOrAPublicSuffix() {
        XCTAssertFalse(WebAuthn.isValid(rpID: "evil.com", forHost: "example.com"))
        XCTAssertFalse(WebAuthn.isValid(rpID: "xample.com", forHost: "example.com"))
        XCTAssertFalse(WebAuthn.isValid(rpID: "login.example.com", forHost: "example.com"))
        XCTAssertFalse(WebAuthn.isValid(rpID: "com", forHost: "example.com"))
        XCTAssertFalse(WebAuthn.isValid(rpID: "co.uk", forHost: "example.co.uk"))
        XCTAssertFalse(WebAuthn.isValid(rpID: "github.io", forHost: "user.github.io"))
        XCTAssertFalse(WebAuthn.isValid(rpID: "0.0.1", forHost: "127.0.0.1"))
        XCTAssertFalse(WebAuthn.isValid(rpID: "", forHost: "example.com"))
    }
}

final class SavedLoginOfferTests: XCTestCase {
    func testNewAccountIsOfferedForSaving() {
        XCTAssertEqual(LoginStore.offer(username: "me", password: "secret", known: [:]), .save)
        XCTAssertEqual(LoginStore.offer(username: "you", password: "secret", known: ["me": "secret"]), .save)
    }

    func testChangedPasswordIsOfferedAsAnUpdate() {
        XCTAssertEqual(LoginStore.offer(username: "me", password: "new", known: ["me": "old"]), .update)
    }

    func testKnownLoginOrEmptyPasswordAsksNothing() {
        XCTAssertEqual(LoginStore.offer(username: "me", password: "secret", known: ["me": "secret"]), .none)
        XCTAssertEqual(LoginStore.offer(username: "me", password: "", known: [:]), .none)
    }
}

final class ContactInfoTests: XCTestCase {
    func testAddressFieldsFollowTheCountry() {
        XCTAssertEqual(AddressFormat.for("US").fields, [.line1, .line2, .city, .region, .postalCode])
        XCTAssertEqual(AddressFormat.for("US").postalLabel, "ZIP code")
        XCTAssertEqual(AddressFormat.for("IT").fields, [.line1, .line2, .postalCode, .city, .region])
        XCTAssertEqual(AddressFormat.for("DE").fields, [.line1, .line2, .postalCode, .city])
        XCTAssertEqual(AddressFormat.for("JP").fields.first, .postalCode)
        XCTAssertEqual(AddressFormat.for("GB").postalLabel, "Postcode")
        XCTAssertEqual(AddressFormat.for("ZZ").fields, [.line1, .line2, .city, .region, .postalCode])
    }

    func testFillValuesCarryNamesAndEveryCountrySpelling() throws {
        let info = ContactInfo(givenName: "Ada", familyName: "Lovelace", email: "ada@example.com", country: "IT", line1: "Via Roma 1", city: "Milano", postalCode: "20100")
        let values = info.fillValues(locale: Locale(identifier: "en_US"))
        XCTAssertEqual(values["name"] as? String, "Ada Lovelace")
        XCTAssertEqual(values["given"] as? String, "Ada")
        XCTAssertEqual(values["postal"] as? String, "20100")
        XCTAssertNil(values["tel"], "empty fields are left out")
        let country = try XCTUnwrap(values["country"] as? [String])
        XCTAssertEqual(country.first, "IT")
        XCTAssertTrue(country.contains("Italy"))
    }

    func testOnlyACountryCountsAsEmpty() {
        XCTAssertTrue(ContactInfo(country: "IT").isEmpty)
        XCTAssertFalse(ContactInfo(email: "a@b.c").isEmpty)
    }
}

final class CredentialBackupTests: XCTestCase {
    func testPasskeysStayOutOfTheGeneralKeychainSweep() {
        XCTAssertFalse(BackupSecrets.isSweptAlong(PasskeyStore.recordService))
        XCTAssertFalse(BackupSecrets.isSweptAlong(PasskeyStore.keyService))
        XCTAssertFalse(BackupSecrets.isSweptAlong(BackupSecrets.passwordService))
        XCTAssertFalse(BackupSecrets.isSweptAlong(PrivateSignIns.service))
        XCTAssertTrue(BackupSecrets.isSweptAlong(ContactInfoStore.service))
        XCTAssertTrue(BackupSecrets.isSweptAlong(UsernameStore.service), "usernames are no secret")
    }

    func testAWebsiteTypedByHandGivesItsHost() {
        XCTAssertEqual(LoginStore.host(typed: " Example.com/ "), "example.com")
        XCTAssertEqual(LoginStore.host(typed: "https://accounts.example.com/login?x=1"), "accounts.example.com")
        XCTAssertNil(LoginStore.host(typed: "example"))
        XCTAssertNil(LoginStore.host(typed: "two words.com"))
        XCTAssertNil(LoginStore.host(typed: ""))
    }

    func testCSVFromChromeAndSafari() throws {
        let chrome = "name,url,username,password,note\r\nExample,https://www.example.com/login,ann,secret,\r\n"
        XCTAssertEqual(try XCTUnwrap(LoginStore.logins(csv: chrome)).logins.map(\.host), ["www.example.com"])
        let safari = "\u{FEFF}Title,URL,Username,Password,Notes,OTPAuth\nShop,https://shop.example.org/,bo,pw1,,\n"
        let found = try XCTUnwrap(LoginStore.logins(csv: safari))
        XCTAssertEqual(found.logins.first?.host, "shop.example.org")
        XCTAssertEqual(found.logins.first?.username, "bo")
        XCTAssertEqual(found.logins.first?.password, "pw1")
    }

    func testCSVFromBitwardenSkipsAppsAndEmptyPasswords() throws {
        let csv = """
        folder,favorite,type,name,notes,fields,reprompt,login_uri,login_username,login_password,login_totp
        ,,login,Site,,,0,https://example.com,cy,pw,
        ,,login,App,,,0,androidapp://com.example,cy,pw,
        ,,note,Note,text,,0,,,,
        """
        let found = try XCTUnwrap(LoginStore.logins(csv: csv))
        XCTAssertEqual(found.logins.map(\.host), ["example.com"])
        XCTAssertEqual(found.skipped, 2)
    }

    func testCSVQuotedFieldsKeepCommasQuotesAndLineBreaks() throws {
        let csv = "url,username,password\r\n\"https://example.com\",\"a,b\",\"say \"\"hi\"\"\r\nthere\"\r\n"
        let login = try XCTUnwrap(LoginStore.logins(csv: csv)?.logins.first)
        XCTAssertEqual(login.username, "a,b")
        XCTAssertEqual(login.password, "say \"hi\"\r\nthere")
    }

    func testCSVNotesComeAlong() throws {
        let csv = "name,url,username,password,note\r\nExample,https://example.com/login,ann,pw,\"A note, with a comma\"\r\nOther,https://other.example,bo,pw,\r\n"
        let found = try XCTUnwrap(LoginStore.logins(csv: csv))
        XCTAssertEqual(found.logins.map(\.note), ["A note, with a comma", nil])
    }

    func testCSVWithoutAPasswordColumnIsNoPasswordsFile() {
        XCTAssertNil(LoginStore.logins(csv: "name,email\nAnn,ann@example.com\n"))
        XCTAssertNil(LoginStore.logins(csv: ""))
    }

    func testCSVRepeatsAreImportedOnce() throws {
        let csv = "url,username,password\nexample.com,ann,a\nhttps://example.com/x,ann,b\n"
        XCTAssertEqual(try XCTUnwrap(LoginStore.logins(csv: csv)).logins.count, 1)
    }

    /// A password kept with the code alone is told apart by its comment,
    /// which no fingerprint (base64) can start with.
    func testTheCodeOnlyMarkIsNoFingerprint() {
        XCTAssertNil(Data(base64Encoded: LoginStore.codeOnlyMark))
    }

    /// A backup can't bring back a Z-Browser code, nor the passwords' key.
    func testTheCodeAndTheFingerprintKeyStayOnThisIPhone() {
        XCTAssertFalse(BackupSecrets.isSweptAlong(ZBrowserCode.Keychain.service))
        XCTAssertFalse(BackupSecrets.isSweptAlong(LoginStore.fingerprintService))
    }

    /// Nor take a lock off: the locks' settings aren't in a backup.
    func testTheLocksStayAsSetOnThisIPhone() {
        for key in ["zbrowserCode.faceID", "zbrowserCode.attempts", "privateTabs.lock", "contactInfo.locked", "logins.hybridAuth"] {
            XCTAssertFalse(BrowserBackup.belongs(key, true), key)
        }
        XCTAssertTrue(BrowserBackup.belongs("privateTabs.keep", true))
    }

    func testAnOlderVaultWithoutCredentialsStillOpens() throws {
        let old = Data(#"{"settings":{},"sharedSettings":{},"keychain":[],"cookies":[],"privateTabs":[]}"#.utf8)
        let vault = try JSONDecoder.backup.decode(BackupVault.self, from: old)
        XCTAssertNil(vault.passkeys)
        XCTAssertNil(vault.logins)
        XCTAssertNil(vault.toMove)
        XCTAssertTrue(vault.isEmpty)
    }
}

final class HybridLoginTests: XCTestCase {
    func testTheSearchTermIsTheSiteNameWithoutItsEnding() {
        XCTAssertEqual(UsernameStore.searchTerm(forHost: "accounts.google.com"), "google")
        XCTAssertEqual(UsernameStore.searchTerm(forHost: "www.bbc.co.uk"), "bbc")
        XCTAssertEqual(UsernameStore.searchTerm(forHost: "Example.com"), "example")
        XCTAssertEqual(UsernameStore.searchTerm(forHost: "localhost"), "localhost")
    }

    func testPasswordFingerprintsTellPasswordsApartOnlyWithTheKey() {
        let key = SymmetricKey(size: .bits256)
        let other = SymmetricKey(size: .bits256)
        XCTAssertEqual(LoginStore.fingerprint("secret", key: key), LoginStore.fingerprint("secret", key: key))
        XCTAssertNotEqual(LoginStore.fingerprint("secret", key: key), LoginStore.fingerprint("Secret", key: key))
        XCTAssertNotEqual(LoginStore.fingerprint("secret", key: key), LoginStore.fingerprint("secret", key: other))
        XCTAssertEqual(LoginStore.fingerprint("secret", key: key).count, 32)
    }

    @MainActor
    func testWrongCodeCountsKeepTheStricterCopy() {
        let later = Date(timeIntervalSinceNow: 600)
        let sooner = Date(timeIntervalSinceNow: 60)
        let merged = ZBrowserCode.stricter(
            ZBrowserCode.Attempts(failures: 6, waitUntil: sooner),
            ZBrowserCode.Attempts(failures: 2, waitUntil: later)
        )
        XCTAssertEqual(merged.failures, 6)
        XCTAssertEqual(merged.waitUntil, later)
        XCTAssertEqual(ZBrowserCode.stricter(ZBrowserCode.Attempts(), ZBrowserCode.Attempts()), ZBrowserCode.Attempts())
    }

    func testAUsernameWaitingForItsPasswordIsOfferedAnUpdate() {
        // Copied over from Hybrid mode: saved with no password yet.
        XCTAssertEqual(LoginStore.offer(username: "me", password: "secret", known: ["me": ""]), .update)
    }

    func testSavedUsernamesKeyByHostAndName() {
        let a = SavedUsername(host: "accounts.google.com", username: "me")
        let b = SavedUsername(host: "accounts.google.com", username: "you")
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertEqual(a.site, "google.com")
    }
}

/// "Stay signed in" for private tabs keeps a site's own cookies, no one else's.
final class PrivateSignInsTests: XCTestCase {
    private func cookie(_ domain: String) -> HTTPCookie {
        HTTPCookie(properties: [.domain: domain, .path: "/", .name: "sid", .value: "1"])!
    }

    func testKeepsTheSiteAndItsSubdomains() {
        XCTAssertTrue(PrivateSignIns.cookie(cookie(".google.com"), isFor: "google.com"))
        XCTAssertTrue(PrivateSignIns.cookie(cookie("accounts.google.com"), isFor: "google.com"))
        XCTAssertTrue(PrivateSignIns.cookie(cookie("google.com"), isFor: "google.com"))
    }

    func testLeavesOtherSitesOut() {
        XCTAssertFalse(PrivateSignIns.cookie(cookie(".notgoogle.com"), isFor: "google.com"))
        XCTAssertFalse(PrivateSignIns.cookie(cookie(".youtube.com"), isFor: "google.com"))
    }
}

/// Saved passwords and usernames stay with their owner: never offered to a
/// neighbour on shared hosting or under a public suffix.
final class CredentialScopeTests: XCTestCase {
    private func offered(saved: String, on host: String) -> Bool {
        WebAuthn.offers(savedHost: saved, onHost: host)
    }

    func testASiteSharesItsLoginsWithItsSubdomains() {
        XCTAssertTrue(offered(saved: "accounts.google.com", on: "mail.google.com"))
        XCTAssertTrue(offered(saved: "example.co.uk", on: "www.example.co.uk"))
    }

    func testNeighboursOnSharedHostingDontSeeEachOthersLogins() {
        XCTAssertFalse(offered(saved: "alice.github.io", on: "bob.github.io"))
        XCTAssertFalse(offered(saved: "alice.vercel.app", on: "bob.vercel.app"))
        XCTAssertFalse(offered(saved: "a.gouv.fr", on: "b.gouv.fr"))
        XCTAssertFalse(offered(saved: "shop-a.myshopify.com", on: "shop-b.myshopify.com"))
        XCTAssertTrue(offered(saved: "alice.github.io", on: "alice.github.io"))
        XCTAssertTrue(offered(saved: "www.alice.github.io", on: "alice.github.io"))
    }

    func testASharedSuffixItselfMatchesOnlyItself() {
        XCTAssertTrue(offered(saved: "github.io", on: "github.io"))
        XCTAssertFalse(offered(saved: "alice.github.io", on: "github.io"))
        XCTAssertFalse(offered(saved: "github.io", on: "alice.github.io"))
    }

    func testTheLongestSharedSuffixWins() {
        XCTAssertEqual(WebAuthn.registrableDomain(of: "a.b.web.core.windows.net"), "b.web.core.windows.net")
    }

    func testTheOriginOfAPageLeavesOutTheDefaultPort() {
        XCTAssertEqual(WebAuthn.origin(of: URL(string: "https://Example.com/path?q=1")), "https://example.com")
        XCTAssertEqual(WebAuthn.origin(of: URL(string: "https://example.com:8443/")), "https://example.com:8443")
        XCTAssertEqual(WebAuthn.origin(of: URL(string: "http://example.com:80/")), "http://example.com")
        XCTAssertNil(WebAuthn.origin(of: URL(string: "about:blank")))
    }
}

/// The locked part of a backup: it opens with its password, and a damaged or
/// crafted file is refused instead of crashing or keeping the phone busy.
final class SealedVaultTests: XCTestCase {
    private func sample() -> BackupVault {
        var vault = BackupVault()
        vault.tabs = [BackupFile.Tab(url: URL(string: "https://example.com/magic?token=1")!, title: "Example")]
        return vault
    }

    func testAVaultOpensWithItsPassword() throws {
        let sealed = try SealedVault.seal(sample(), password: "correct horse")
        XCTAssertEqual(sealed.salt.count, 16)
        let opened = try sealed.open(password: "correct horse")
        XCTAssertEqual(opened.tabs, sample().tabs)
    }

    func testAWrongPasswordIsRefused() throws {
        let sealed = try SealedVault.seal(sample(), password: "correct horse")
        XCTAssertThrowsError(try sealed.open(password: "wrong horse"))
    }

    func testRoundsOutsideTheAcceptedRangeAreRefused() throws {
        let sealed = try SealedVault.seal(sample(), password: "pw123456")
        for rounds in [-1, 0, 1_000, 2_000_001, Int.max] {
            var tampered = sealed
            tampered.rounds = rounds
            XCTAssertThrowsError(try tampered.open(password: "pw123456"), "rounds \(rounds)")
        }
    }

    func testAShortSaltIsRefused() throws {
        var sealed = try SealedVault.seal(sample(), password: "pw123456")
        sealed.salt = Data()
        XCTAssertThrowsError(try sealed.open(password: "pw123456"))
    }

    func testOnlyAccountKeysCountAsSensitive() {
        XCTAssertTrue(BrowserBackup.isSensitive("signedInEmail"))
        XCTAssertTrue(BrowserBackup.isSensitive("raindrop.accountName"))
        XCTAssertFalse(BrowserBackup.isSensitive("browser.opensAppLinks"))
    }
}
