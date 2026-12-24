import CZlib
import Foundation

/// Why a body sent as gzip is none.
struct NotGzip: Error, Equatable {
  var why: String
}

/// The size a gzip stream says that it inflates to, in its last four bytes (RFC 1952, ISIZE), so that room is taken for it
/// before it is made: `gunzip` holds the stream to it.
func inflatedSize(of compressed: Data) throws(NotGzip) -> Int {
  // the header's 10 bytes, an empty deflate stream's 2 and the trailer's 8
  guard compressed.count >= 20, compressed.starts(with: startOfGzip) else {
    throw NotGzip(why: "it does not begin as a gzip stream or is shorter than any")
  }
  return compressed.suffix(4).reversed().reduce(0) { $0 << 8 | Int($1) }
}

/// Inflates a gzip stream with the system's zlib to the `size` bytes that it says it inflates to, refusing any other: zlib
/// holds the stream to its trailer, and nothing may follow it, as the size is read of the last bytes sent.
func gunzip(_ compressed: Data, to size: Int) throws(NotGzip) -> Data {
  var stream = unsafe z_stream()
  // 16 + MAX_WBITS: a gzip header and trailer around the deflate stream
  guard
    unsafe inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
      == Z_OK
  else { throw NotGzip(why: "zlib did not start") }
  defer { unsafe inflateEnd(&stream) }
  // a byte more than it says: a stream that is empty has a place to be written to, and a longer one is seen
  var output = Data(count: size + 1)
  let status = unsafe compressed.withUnsafeBytes { source in
    unsafe output.withUnsafeMutableBytes { target in
      // zlib reads what next_in points to and never writes it
      unsafe stream.next_in = UnsafeMutablePointer(
        mutating: source.bindMemory(to: Bytef.self).baseAddress)
      unsafe stream.avail_in = UInt32(source.count)
      unsafe stream.next_out = target.bindMemory(to: Bytef.self).baseAddress
      unsafe stream.avail_out = UInt32(target.count)
      return unsafe inflate(&stream, Z_FINISH)
    }
  }
  let inflated = unsafe output.count - Int(stream.avail_out)
  guard status == Z_STREAM_END else {
    // zlib says Z_BUF_ERROR of a stream that ends early and of one that has more than its place, each with no words
    throw unsafe NotGzip(
      why: stream.msg.map { unsafe String(cString: $0) }
        ?? (inflated > size
          ? "it inflates past the \(size) bytes its trailer says" : "the gzip stream ends early"))
  }
  guard unsafe stream.avail_in == 0 else {
    throw unsafe NotGzip(why: "\(stream.avail_in) bytes follow the gzip stream's end")
  }
  output.removeLast()
  return output
}
