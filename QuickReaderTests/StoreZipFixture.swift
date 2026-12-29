import Foundation

// Shared STORE-only zip writer for in-code EPUB fixtures (#154).
// ImportRoutesTests and BookFileStoreTests both build generated EPUBs
// with this helper so the zip/CRC implementation lives in one place.

enum StoreZipFixture {
    /// Uncompressed STORE zip. Callers supply the EPUB member list.
    static func makeStoreZip(files: [(name: String, data: Data)]) -> Data {
        var out: [UInt8] = []
        struct Central {
            var name: [UInt8]
            var crc: UInt32
            var size: UInt32
            var localOffset: UInt32
        }
        var centrals: [Central] = []

        func put16(_ value: UInt16) {
            out.append(UInt8(value & 0xFF))
            out.append(UInt8((value >> 8) & 0xFF))
        }
        func put32(_ value: UInt32) {
            for shift in [0, 8, 16, 24] { out.append(UInt8((value >> UInt32(shift)) & 0xFF)) }
        }

        for file in files {
            let nameBytes = [UInt8](file.name.utf8)
            let payload = [UInt8](file.data)
            let crc = crc32(file.data)
            let localOffset = UInt32(out.count)
            put32(0x0403_4B50)
            put16(20)
            put16(0x0800)
            put16(0) // STORE
            put16(0)
            put16(0)
            put32(crc)
            put32(UInt32(payload.count))
            put32(UInt32(payload.count))
            put16(UInt16(nameBytes.count))
            put16(0)
            out.append(contentsOf: nameBytes)
            out.append(contentsOf: payload)
            centrals.append(Central(name: nameBytes, crc: crc, size: UInt32(payload.count), localOffset: localOffset))
        }

        let centralStart = UInt32(out.count)
        for central in centrals {
            put32(0x0201_4B50)
            put16(20)
            put16(20)
            put16(0x0800)
            put16(0)
            put16(0)
            put16(0)
            put32(central.crc)
            put32(central.size)
            put32(central.size)
            put16(UInt16(central.name.count))
            put16(0)
            put16(0)
            put16(0)
            put16(0)
            put32(0)
            put32(central.localOffset)
            out.append(contentsOf: central.name)
        }
        let centralSize = UInt32(out.count) - centralStart

        put32(0x0605_4B50)
        put16(0)
        put16(0)
        put16(UInt16(centrals.count))
        put16(UInt16(centrals.count))
        put32(centralSize)
        put32(centralStart)
        put16(0)
        return Data(out)
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc >> 1) ^ ((crc & 1) != 0 ? 0xEDB8_8320 : 0)
            }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
