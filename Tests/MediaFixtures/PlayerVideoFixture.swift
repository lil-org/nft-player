import AVFoundation

nonisolated enum PlayerVideoFixture {
    @concurrent
    static func make(frameCount: Int = 12) async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64
        ])
        let attributes = CVPixelBufferCreationAttributes(
            pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA), size: .init(width: 64, height: 64)
        )
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        writer.startSession(atSourceTime: .zero)
        for index in 0..<frameCount {
            var frame = try CVMutablePixelBuffer(attributes)
            frame.accessUnsafeMutableRawPlaneBytes { planes in
                let color: UInt32 = index < 6 ? 0xff357fbd : 0xffe56525
                _ = planes[0].bytes.initializeMemory(as: UInt32.self, repeating: color)
            }
            try await receiver.append(CVReadOnlyPixelBuffer(frame), with: CMTime(value: Int64(index), timescale: 6))
        }
        receiver.finish()
        await writer.finishWriting()
        if let error = writer.error { throw error }
        return try Data(contentsOf: url)
    }
}
