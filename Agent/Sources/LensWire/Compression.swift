import CZlib

/// Packs messages before encryption. The first byte says how: 0 as is, 1 raw DEFLATE.
///
/// Every message is packed on its own, so an idle connection keeps no compressor state. A
/// built-in dictionary of common path pieces makes up for the missing history.
public enum Compression {
    /// Below this DEFLATE only adds overhead.
    static let minimumSize = 160

    public static func pack(_ message: [UInt8]) -> [UInt8] {
        guard message.count >= minimumSize, let packed = deflated(message), packed.count < message.count else {
            return [0] + message
        }
        return packed
    }

    /// `limit` bounds the result, so a small message cannot unpack into gigabytes.
    public static func unpack(_ bytes: [UInt8], limit: Int) throws -> [UInt8] {
        switch bytes.first {
        case 0:
            guard bytes.count - 1 <= limit else { throw WireError.tooLarge }
            return Array(bytes.dropFirst())
        case 1: return try inflated(bytes, limit: limit)
        default: throw WireError.malformed
        }
    }

    private static func deflated(_ message: [UInt8]) -> [UInt8]? {
        var stream = z_stream()
        guard deflateInit2_(&stream, 9, Z_DEFLATED, -MAX_WBITS, 9, Z_DEFAULT_STRATEGY, ZLIB_VERSION,
                            Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { deflateEnd(&stream) }
        dictionary.withUnsafeBufferPointer { _ = deflateSetDictionary(&stream, $0.baseAddress, uInt($0.count)) }
        var output = [UInt8](repeating: 0, count: Int(deflateBound(&stream, uLong(message.count))) + 1)
        output[0] = 1
        var input = message
        let status = input.withUnsafeMutableBufferPointer { source in
            output.withUnsafeMutableBufferPointer { target in
                stream.next_in = source.baseAddress
                stream.avail_in = uInt(source.count)
                stream.next_out = target.baseAddress! + 1
                stream.avail_out = uInt(target.count - 1)
                return deflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END else { return nil }
        output.removeLast(output.count - 1 - Int(stream.total_out))
        return output
    }

    private static func inflated(_ bytes: [UInt8], limit: Int) throws -> [UInt8] {
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw WireError.malformed
        }
        defer { inflateEnd(&stream) }
        dictionary.withUnsafeBufferPointer { _ = inflateSetDictionary(&stream, $0.baseAddress, uInt($0.count)) }
        var input = bytes, output: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 32 * 1024)
        try input.withUnsafeMutableBufferPointer { source in
            stream.next_in = source.baseAddress! + 1
            stream.avail_in = uInt(source.count - 1)
            while true {
                let (status, produced) = chunk.withUnsafeMutableBufferPointer { target -> (Int32, Int) in
                    stream.next_out = target.baseAddress
                    stream.avail_out = uInt(target.count)
                    let status = inflate(&stream, Z_NO_FLUSH)
                    return (status, target.count - Int(stream.avail_out))
                }
                guard output.count + produced <= limit else { throw WireError.tooLarge }
                output.append(contentsOf: chunk[..<produced])
                if status == Z_STREAM_END { return }
                guard status == Z_OK, produced > 0 else { throw WireError.malformed }
            }
        }
        return output
    }

    /// Both ends must have the same bytes: changing them needs a new `Wire.prologue`.
    private static let dictionary = Array("""
    /snap/usr/lib/systemd/systemd-/usr/sbin//usr/lib/polkit-1//usr/lib/x86_64-linux-gnu//usr/bin/python3/usr/bin/bash\
    /opt/homebrew/Cellar//opt/homebrew/bin//opt/homebrew/opt//usr/local/bin//usr/local/libexec//usr/sbin//usr/bin/ssh\
    /Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/Resources/bin/simdiskimaged\
    /Library/Developer/CoreSimulator/Volumes/iOS_/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS \
    .simruntime/Contents/Resources/RuntimeRoot/System/Library/PrivateFrameworks/.framework/\
    /Library/SystemExtensions/.systemextension/Contents/MacOS//System/iOSSupport/System/Library/PrivateFrameworks/\
    /System/Volumes/Preboot/Cryptexes/App/System/Applications/Safari.app/Contents/MacOS/\
    /System/Library/ExtensionKit/Extensions/.appex/Contents/MacOS//System/Library/CoreServices/.app/Contents/MacOS/\
    /Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/\
    /Contents/Frameworks/ Helper (Renderer).app/Contents/MacOS/ Helper (Renderer)/Contents/PlugIns/\
    /System/Library/Frameworks/.framework/Versions/A/Support//usr/libexec//System/Library/PrivateFrameworks/\
    .framework/Versions/A/Resources/.framework/Versions/A/XPCServices/.xpc/Contents/MacOS/com.apple.
    """.utf8)
}
