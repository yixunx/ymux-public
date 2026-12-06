import XCTest
#if canImport(CryptoKit)
import CryptoKit
#endif
@testable import YmuxCore

/// `PortableSHA256` stands in for CryptoKit on Linux; these run on both platforms.
final class PortableSHA256Tests: XCTestCase {
    private func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

    func testStandardVectors() {
        // FIPS 180-4 examples and the empty message.
        XCTAssertEqual(hex(PortableSHA256.hash(data: Data())), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        XCTAssertEqual(hex(PortableSHA256.hash(data: Data("abc".utf8))), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertEqual(hex(PortableSHA256.hash(data: Data("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq".utf8))),
                       "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1")
        XCTAssertEqual(hex(PortableSHA256.hash(data: Data(repeating: UInt8(ascii: "a"), count: 1_000_000))),
                       "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    func testPaddingBoundaries() {
        // Lengths around one block (55, 56 and 64 bytes) change how the length is padded.
        XCTAssertEqual(hex(PortableSHA256.hash(data: Data(repeating: 0x61, count: 55))), "9f4390f8d30c2dd92ec9f095b65e2b9ae9b0a925a5258e241c9f1e910f734318")
        XCTAssertEqual(hex(PortableSHA256.hash(data: Data(repeating: 0x61, count: 56))), "b35439a4ac6f0948b6d6f9e3c6af0f5f590ce20f1bde7090ef7970686ec6738a")
        XCTAssertEqual(hex(PortableSHA256.hash(data: Data(repeating: 0x61, count: 64))), "ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb")
    }

    #if canImport(CryptoKit)
    func testMatchesCryptoKit() {
        var generator = SystemRandomNumberGenerator()
        for length in Array(0...200) + [1000, 4096, 65_537] {
            let data = Data((0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) })
            XCTAssertEqual(PortableSHA256.hash(data: data), Array(SHA256.hash(data: data)), "\(length) bytes")
        }
    }
    #endif
}
