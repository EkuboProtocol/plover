import Foundation
import WalletKit

enum PolyseedTests {
    // Public fixtures from tevador/polyseed tests/tests.c at 77fb6baa35.
    // Expected mnemonics were computed independently with Python hashlib using
    // pbkdf2_dummy1 and pbkdf2_dummy2's exact bytes, then standard Electrum
    // English encoding. The English vector also runs through wallet RPC.
    static let english = "raven tail swear infant grief assist regular lamp duck valid someone little harsh puppy airport language"
    // Monero's query_key returns the mnemonic for its canonical spend key.
    // The public PBKDF2 vector, reduced modulo the Ed25519 subgroup order
    // as a little-endian integer, then encoded with the same English list.
    static let englishCanonical = "egotistic hamburger hesitate february alpine spiders also directed salads eluded ourselves lesson reheat gasp always website gigantic website incur mechanic dating upwards vapidly vary eluded"
    private static let spanish = "eje fin parte célebre tabú pestaña lienzo puma prisión hora regalo lengua existir lápiz lote sonoro"

    static func run() throws {
        let first = try Polyseed.recover(english)
        let second = try Polyseed.recover(spanish)
        guard first.mnemonic == "technical aplomb mailed bays habitat love examine lofty oars kiosk bite fixate reinvest gather amaze website gigantic website incur mechanic dating ruling tubes brunt examine",
              first.birthday.timeIntervalSince1970 == 1_638_397_746,
              second.mnemonic == "bumper foggy shipped lower setup rabbits remedy airport surfer tycoon edited midst fonts annoyed cocoa anxiety feel cause plotting magically spying yellow boldly itinerary boldly",
              second.birthday.timeIntervalSince1970 == 3_116_314_998 else {
            throw Mismatch.vector
        }
        let mixed = english.uppercased().replacingOccurrences(of: " ", with: "\n\t ")
        guard try Polyseed.recover(mixed).mnemonic == first.mnemonic,
              try Polyseed.recover(spanish.decomposedStringWithCanonicalMapping).mnemonic == second.mnemonic,
              !String(reflecting: first).contains("technical") else {
            throw Mismatch.normalization
        }
        for invalid in [
            english.replacingOccurrences(of: "raven", with: "tail"),
            english + " tail",
            english + "\0extra",
            "not a mnemonic",
            String(repeating: "x", count: 360) + english
        ] {
            do {
                _ = try Polyseed.recover(invalid)
                throw Mismatch.malformed
            } catch Polyseed.Failure.invalidPhrase {}
        }
        // Library-encrypted version of the English fixture, password "example".
        do {
            _ = try Polyseed.recover("borrow mango explain affair what glory cactus despair glare erode vicious tape suit security spend island")
            throw Mismatch.encryption
        } catch Polyseed.Failure.encrypted {}
    }

    private enum Mismatch: Error { case vector, normalization, malformed, encryption }
}
