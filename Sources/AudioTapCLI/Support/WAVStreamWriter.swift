import Darwin
import Foundation

/// Streaming IEEE Float32 WAV file writer with O(1) memory footprint.
///
/// Writes a 44-byte placeholder header on creation, streams PCM chunks directly to disk,
/// and patches RIFF/data chunk sizes in place on `finalize()`.
///
/// Security: Opens the destination path with `O_NOFOLLOW` and `0600` permissions so symlinks
/// cannot be abused for arbitrary file overwrite and captured audio is owner-readable only.
///
/// Invariant: After initialization, all writes and `finalize()` are performed sequentially
/// by a single consumer task.
final class WAVStreamWriter: @unchecked Sendable {
    private let fileHandle: FileHandle
    private var sampleRate: UInt32
    private var channels: UInt16
    private var totalDataBytes: UInt64 = 0
    private var isFinalized = false

    init(url: URL, sampleRate: UInt32, channels: UInt16) throws {
        self.sampleRate = sampleRate
        self.channels = channels

        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard Darwin.fchmod(fd, 0o600) == 0 else {
            let err = POSIXErrorCode(rawValue: errno) ?? .EIO
            Darwin.close(fd)
            throw POSIXError(err)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: Self.makeHeader(sampleRate: sampleRate, channels: channels, dataSize: 0))
        } catch {
            try? handle.close()
            throw error
        }
        self.fileHandle = handle
    }

    /// Updates the WAV header format before any PCM samples have been written.
    /// Returns `false` and ignores the change if samples are already present.
    @discardableResult
    func updateFormat(sampleRate: UInt32, channels: UInt16) -> Bool {
        guard totalDataBytes == 0 else { return false }
        self.sampleRate = sampleRate
        self.channels = channels
        return true
    }

    func append(samples: [Float]) throws {
        guard !samples.isEmpty else { return }
        let byteCount = samples.count * MemoryLayout<Float>.size
        try samples.withUnsafeBytes { raw in
            try fileHandle.write(contentsOf: raw)
        }
        totalDataBytes += UInt64(byteCount)
    }

    func finalize() throws {
        guard !isFinalized else { return }
        isFinalized = true
        let clampedDataSize = UInt32(min(totalDataBytes, UInt64(UInt32.max - 36)))
        try fileHandle.seek(toOffset: 0)
        try fileHandle.write(
            contentsOf: Self.makeHeader(
                sampleRate: sampleRate,
                channels: channels,
                dataSize: clampedDataSize
            )
        )
        try fileHandle.close()
    }

    deinit {
        try? finalize()
    }

    private static func makeHeader(sampleRate: UInt32, channels: UInt16, dataSize: UInt32) -> Data {
        let bitsPerSample: UInt16 = 32
        let blockAlign: UInt16 = channels * (bitsPerSample / 8)
        let byteRate: UInt32 = sampleRate * UInt32(blockAlign)
        let riffSize: UInt32 = 36 + dataSize

        var data = Data()
        data.reserveCapacity(44)

        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendLE(riffSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))        // fmt chunk size
        appendLE(UInt16(3))         // IEEE Float32 format tag
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        return data
    }
}
