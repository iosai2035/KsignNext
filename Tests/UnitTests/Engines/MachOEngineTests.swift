import XCTest
@testable import KsignNext

/// MachOEngine against hand-built Mach-Os from FixtureBuilder:
/// thin arm64 parsing, fat slicing, malformed headers, code
/// signature detection, free-space measurement and encryption.
final class MachOEngineTests: XCTestCase {

    // MARK: - Helpers (little-endian, mirror of FixtureBuilder)

    private func u32(_ value: UInt32) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF),
              UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)])
    }

    private func u64(_ value: UInt64) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF),
              UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF),
              UInt8((value >> 32) & 0xFF), UInt8((value >> 40) & 0xFF),
              UInt8((value >> 48) & 0xFF), UInt8((value >> 56) & 0xFF)])
    }

    private func paddedName(_ name: String) -> Data {
        var data = Data(name.utf8)
        data.count = min(data.count, 16)
        if data.count < 16 { data.append(Data(count: 16 - data.count)) }
        return data
    }

    /// A Mach-O with no __TEXT segment at all (only __LINKEDIT +
    /// LC_MAIN): free space is unmeasurable.
    private func makeMachOWithoutText() -> Data {
        var commands = Data()
        commands.append(u32(0x19)) // LC_SEGMENT_64 __LINKEDIT
        commands.append(u32(72))
        commands.append(paddedName("__LINKEDIT"))
        commands.append(u64(0x100001000))
        commands.append(u64(0))
        commands.append(u64(400))
        commands.append(u64(0))
        commands.append(u32(7))
        commands.append(u32(1))
        commands.append(u32(0))
        commands.append(u32(0))
        commands.append(u32(0x80000028)) // LC_MAIN
        commands.append(u32(24))
        commands.append(u64(400))
        commands.append(u64(0))
        var macho = Data()
        macho.append(u32(0xFEEDFACF))
        macho.append(u32(0x0100000C))
        macho.append(u32(0))
        macho.append(u32(2))
        macho.append(u32(2)) // ncmds
        macho.append(u32(UInt32(commands.count)))
        macho.append(u32(0))
        macho.append(u32(0))
        macho.append(commands)
        macho.append(Data(count: 300))
        macho.append(Data([0xC0, 0x03, 0x5F, 0xD6]))
        return macho
    }

    private func patch(_ data: Data, at offset: Int, with value: Data) -> Data {
        var copy = data
        copy.replaceSubrange(offset..<(offset + value.count), with: value)
        return copy
    }

    // MARK: - Thin parsing

    func testThinArm64Parse() throws {
        let data = FixtureBuilder.makeMachO()
        let archs = try MachOEngine.architectures(of: data)
        XCTAssertEqual(archs.count, 1)
        XCTAssertEqual(archs[0].cpuType, 0x0100000C)
        XCTAssertEqual(archs[0].is64Bit, true)
        XCTAssertFalse(try MachOEngine.hasCodeSignature(data: data))
        XCTAssertFalse(try MachOEngine.isEncrypted(data: data))
    }

    func testFreeSpaceMeasured() throws {
        XCTAssertEqual(try MachOEngine.codeSignatureFreeSpace(data: FixtureBuilder.makeMachO(freeSpace: 64)), 64)
        XCTAssertEqual(try MachOEngine.codeSignatureFreeSpace(data: FixtureBuilder.makeMachO(freeSpace: 0)), 0)
        XCTAssertEqual(try MachOEngine.codeSignatureFreeSpace(data: FixtureBuilder.makeMachO(freeSpace: 128)), 128)
    }

    func testNoTextSectionFreeSpaceNil() throws {
        XCTAssertNil(try MachOEngine.codeSignatureFreeSpace(data: makeMachOWithoutText()))
    }

    func testHasCodeSignatureTrueAndFalse() throws {
        XCTAssertTrue(try MachOEngine.hasCodeSignature(data: FixtureBuilder.makeMachO(hasCodeSignature: true)))
        XCTAssertFalse(try MachOEngine.hasCodeSignature(data: FixtureBuilder.makeMachO(hasCodeSignature: false)))
    }

    func testIsEncryptedTrueAndFalse() throws {
        XCTAssertTrue(try MachOEngine.isEncrypted(data: FixtureBuilder.makeMachO(encrypted: true)))
        XCTAssertFalse(try MachOEngine.isEncrypted(data: FixtureBuilder.makeMachO(encrypted: false)))
    }

    // MARK: - Fat binaries

    func testFatWithArm64Slice() throws {
        let arm64 = FixtureBuilder.makeMachO()
        let x86 = FixtureBuilder.makeMachO(cpuType: 0x01000007)
        let fat = FixtureBuilder.makeFatMachO(slices: [(0x01000007, x86), (0x0100000C, arm64)])
        let archs = try MachOEngine.architectures(of: fat)
        XCTAssertEqual(archs.count, 2)
        XCTAssertTrue(archs.contains { $0.cpuType == 0x0100000C })
        XCTAssertTrue(archs.contains { $0.cpuType == 0x01000007 })
        XCTAssertFalse(try MachOEngine.hasCodeSignature(data: fat))
    }

    func testX86_64OnlyThrows() {
        let fat = FixtureBuilder.makeFatMachO(slices: [(0x01000007, FixtureBuilder.makeMachO(cpuType: 0x01000007))])
        XCTAssertThrowsError(try MachOEngine.hasCodeSignature(data: fat)) { error in
            guard case AppError.ipa(.invalidMachO(let detail)) = error else {
                return XCTFail("expected .ipa(.invalidMachO), got \(error)")
            }
            XCTAssertTrue(detail.contains("arm64"), "detail names the missing arm64 slice: \(detail)")
        }
    }

    // MARK: - Malformed input

    func testTruncatedHeaderThrows() {
        XCTAssertThrowsError(try MachOEngine.architectures(of: Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C]))) { error in
            guard case AppError.ipa(.invalidMachO) = error else {
                return XCTFail("expected .ipa(.invalidMachO), got \(error)")
            }
        }
    }

    func testBadMagicThrows() {
        var data = FixtureBuilder.makeMachO()
        data.replaceSubrange(0..<4, with: Data([0x00, 0x00, 0x00, 0x00]))
        XCTAssertThrowsError(try MachOEngine.architectures(of: data)) { error in
            guard case AppError.ipa(.invalidMachO) = error else {
                return XCTFail("expected .ipa(.invalidMachO), got \(error)")
            }
        }
    }

    func testNcmdsBeyondBufferThrows() {
        let patched = patch(FixtureBuilder.makeMachO(), at: 16, with: u32(0xFFFF))
        XCTAssertThrowsError(try MachOEngine.architectures(of: patched)) { error in
            guard case AppError.ipa(.invalidMachO) = error else {
                return XCTFail("expected .ipa(.invalidMachO), got \(error)")
            }
        }
    }

    func testCmdsizeBeyondBufferThrows() {
        // First load command's cmdsize lives at offset 32 + 4.
        let patched = patch(FixtureBuilder.makeMachO(), at: 36, with: u32(0xFFFF))
        XCTAssertThrowsError(try MachOEngine.hasCodeSignature(data: patched)) { error in
            guard case AppError.ipa(.invalidMachO) = error else {
                return XCTFail("expected .ipa(.invalidMachO), got \(error)")
            }
        }
    }
}
