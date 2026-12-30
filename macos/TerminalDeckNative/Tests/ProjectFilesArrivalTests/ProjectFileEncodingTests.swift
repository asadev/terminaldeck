import Foundation
import CryptoKit
import Testing
@testable import TerminalDeckNativeCore

struct ProjectFileEncodingTests {
    private func encoded(_ bytes: Data) -> String {
        bytes.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    @Test func everyOneAndTwoByteValueRoundTrips() throws {
        for first in UInt8.min...UInt8.max {
            let one = Data([first])
            #expect(try CloudSyncBytes.unbase64(encoded(one)) == one)
            for second in UInt8.min...UInt8.max {
                let two = Data([first, second])
                #expect(try CloudSyncBytes.unbase64(encoded(two)) == two)
            }
        }
    }

    @Test func finalUnusedBitsMustBeZero() throws {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8)
        for value in 0..<64 {
            let one = String(decoding: [UInt8(65), alphabet[value]], as: UTF8.self)
            let two = String(decoding: [UInt8(65), UInt8(65), alphabet[value]], as: UTF8.self)
            if value % 16 == 0 { #expect(try CloudSyncBytes.unbase64(one).count == 1) }
            else { #expect(throws: CloudFailure.invalidRequest) { try CloudSyncBytes.unbase64(one) } }
            if value % 4 == 0 { #expect(try CloudSyncBytes.unbase64(two).count == 2) }
            else { #expect(throws: CloudFailure.invalidRequest) { try CloudSyncBytes.unbase64(two) } }
        }
    }

    @Test func malformedAndUnicodeFormsAreRefused() {
        for text in ["A", "AAAAA", "AA=", "AA==", "AAA=", " AA", "AA\n", "A+A", "A/A", "A.A", "éA", "ＡＡ", "AA😀", "AA\0", "AA\t"] {
            #expect(throws: CloudFailure.invalidRequest) { try CloudSyncBytes.unbase64(text) }
        }
    }

    @Test func hashAndEncoderKeepTheEstablishedWireBytes() throws {
        #expect(CloudSyncBytes.hash(Data()) == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(CloudSyncBytes.hash(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        for length in Array(0...256) + [4095, 4096, 4097, 65535] {
            let bytes = Data((0..<length).map { UInt8(truncatingIfNeeded: $0) })
            #expect(CloudSyncBytes.base64(bytes) == encoded(bytes))
            #expect(CloudSyncBytes.hash(bytes) == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        }
    }

    @Test func emptyAndLongLengthsRoundTrip() throws {
        for length in [0, 1, 2, 3, 4, 63, 64, 65, 255, 256, 257, 4095, 4096, 4097, 65535] {
            let bytes = Data((0..<length).map { UInt8(truncatingIfNeeded: $0) })
            #expect(try CloudSyncBytes.unbase64(encoded(bytes)) == bytes)
        }
    }
}
