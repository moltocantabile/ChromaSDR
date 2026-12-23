import ChromaSDRCore
import ChromaSDRFeatures
import Darwin
import Foundation

private func waitForTraffic(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(4)
    while !condition() {
        guard ContinuousClock.now < deadline else { throw TestFailure("Traffic socket timeout") }
        try await Task.sleep(for: .milliseconds(10))
    }
}

private func address(_ fd: Int32, _ port: UInt16, bind: Bool) throws -> UInt16 {
    var socketAddress = sockaddr_in()
    socketAddress.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    socketAddress.sin_family = sa_family_t(AF_INET)
    socketAddress.sin_addr.s_addr = inet_addr("127.0.0.1")
    socketAddress.sin_port = port.bigEndian
    let result = withUnsafeMutablePointer(to: &socketAddress) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { peer -> Int32 in
            var count = socklen_t(MemoryLayout<sockaddr_in>.size)
            if !bind { return Darwin.connect(fd, peer, count) }
            guard Darwin.bind(fd, peer, count) == 0 else { return -1 }
            return getsockname(fd, peer, &count)
        }
    }
    guard result == 0 else { throw TestFailure("Loopback errno \(errno)") }
    return UInt16(bigEndian: socketAddress.sin_port)
}

private func readTraffic(_ fd: Int32, length: Int) async throws -> [UInt8] {
    var result = [UInt8]()
    var bytes = [UInt8](repeating: 0, count: 1024)
    try await waitForTraffic {
        let n = recv(fd, &bytes, 1024, MSG_DONTWAIT)
        if n > 0 { result += bytes.prefix(n) }
        return result.count >= length
    }
    return result
}

func checkBeastOutput(_ input: IQBuffer) async throws {
    let output = TrafficOutput(.beast(port: 0))
    defer { output.stop() }
    try await waitForTraffic { output.snapshot.port != nil || output.snapshot.error != nil }
    guard let port = output.snapshot.port else { throw TestFailure(output.snapshot.error ?? "No Beast port") }
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    defer { Darwin.close(fd) }
    _ = try address(fd, port, bind: false)
    try await waitForTraffic { output.snapshot.clients == 1 }
    let processor = try ReceiverProcessor(fftSize: 2048, mode: .raw, squelchDBFS: 0)
    await processor.setTrafficDecoder(.adsb)
    await processor.setTrafficOutput(output)
    let result = try await processor.process(input)
    try expectEqual(result.adsbSnapshot?.frames, 1)
    let wire = try await readTraffic(fd, length: 23)
    try expectEqual(Array(wire.prefix(8)), [0x1a, 0x33, 0, 0, 0, 0, 0, 78])
    try expectEqual(wire.suffix(14).map { String(format: "%02X", $0) }.joined(), "8D4840D6202CC371C32CE0576098")
    output.stop()
    try await waitForTraffic { output.snapshot.port == nil }
    try expect(output.snapshot.stopped)
    try await waitForTraffic {
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, MSG_DONTWAIT) == 0
    }
}

func checkNMEAOutput(_ input: IQBuffer) async throws {
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    defer { Darwin.close(fd) }
    let port = try address(fd, 0, bind: true)
    let output = TrafficOutput(.ais(host: "127.0.0.1", port: port))
    defer { output.stop() }
    try await waitForTraffic { output.snapshot.port == port }
    let processor = try ReceiverProcessor(fftSize: 2048, mode: .raw, squelchDBFS: 0)
    await processor.setTrafficDecoder(.ais)
    await processor.setTrafficOutput(output)
    let result = try await processor.process(input)
    try expectEqual(result.aisSnapshot?.framesB, 1)
    let wire = try await readTraffic(fd, length: 1)
    try expectEqual(String(decoding: wire, as: UTF8.self), "!AIVDM,1,1,,B,177KQJ5000G?tO`K>RA1wUbN0TKH,0*5C\r\n")
}

func trafficOutputTests() -> [TestCase] {
    [
        TestCase(name: "traffic output Beast escapes clock and signal bytes at 12 MHz") {
            let bytes: [UInt8] = [0x8d,0x48,0x40,0xd6,0x20,0x2c,0xc3,0x71,0xc3,0x2c,0xe0,0x57,0x60,0x98]
            guard let message = ADSBMessage(bytes) else { throw TestFailure("Bad identification vector") }
            let wire = TrafficWire.beast(message, seconds: 26.0 / 12e6, signalDBFS: 20 * log10(26.0 / 255))
            try expectEqual(Array(wire), [0x1a,0x33,0,0,0,0,0,0x1a,0x1a,0x1a,0x1a] + bytes)
        },
        TestCase(name: "traffic output NMEA fragments long messages with fill and valid checksums") {
            let payload = (0..<53).map(UInt8.init)
            let sentences = TrafficWire.nmea(payload, channelB: false, sequence: 17)
            try expectEqual(sentences.count, 2)
            for (index, sentence) in sentences.enumerated() {
                let text = String(decoding: sentence, as: UTF8.self)
                try expect(sentence.count <= 82 && text.hasSuffix("\r\n"))
                try expect(text.hasPrefix("!AIVDM,2,\(index + 1),7,A,"))
                let body = sentence.dropFirst().dropLast(5)
                try expectEqual(body.last, index == 0 ? 48 : 50)
                try expect(text.hasSuffix(String(format: "*%02X\r\n", body.reduce(UInt8(0), ^))))
            }
            try expect(TrafficWire.nmea([], channelB: false, sequence: 0).isEmpty)
        },
        TestCase(name: "traffic output refuses invalid datagram ports") {
            let output = TrafficOutput(.ais(host: "127.0.0.1", port: 0))
            defer { output.stop() }
            try await waitForTraffic { output.snapshot.stopped }
            try expect(output.snapshot.error != nil)
        }
    ]
}
