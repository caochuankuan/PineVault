// FrameCodec: length-prefixed framed stream codec for the PineVault IPC
// protocol. Pure C++17 standard library only — no <windows.h>, no platform
// headers.
//
// Wire format (identical to Dart `IpcFrameCodec` and Rust `transport.rs`):
//
//   +------------------+---------------------------+
//   | 4-byte LE uint32 | UTF-8 payload (JSON body) |
//   | payloadLength    | payload                   |
//   +------------------+---------------------------+
//
// - Payload cap: 1 MiB (header bytes are not counted toward the cap).
// - Feed() accepts arbitrary chunk boundaries: half packets and sticky
//   packets are handled by an internal buffered state machine.
#ifndef PINEVAULT_PIPE_FRAME_H_
#define PINEVAULT_PIPE_FRAME_H_

#include <cstddef>
#include <cstdint>
#include <vector>

namespace pinevault {

/// Parse / encode failure codes.
enum class FrameError : uint8_t {
  kOk = 0,
  /// Zero-length payload rejected by the configured empty-frame policy.
  kInvalidLength = 1,
  /// Payload length exceeds the 1 MiB cap.
  kFrameTooLarge = 2,
};

/// Result of one Feed() call.
struct FrameFeedResult {
  /// Complete frames parsed from this and previous feeds, in stream order.
  std::vector<std::vector<uint8_t>> frames;
  FrameError error = FrameError::kOk;

  bool hasError() const { return error != FrameError::kOk; }
};

/// Incremental frame parser plus stateless encoder.
///
/// The parser keeps a single contiguous buffer and a consumed offset; once
/// the offset reaches the end the buffer is cleared, and otherwise the
/// remaining bytes are compacted on the next append. Bytes are never erased
/// from the front one at a time (no O(n^2) shift-per-byte).
class FrameCodec {
 public:
  /// Maximum JSON payload bytes per frame (1 MiB).
  static constexpr uint32_t kMaxPayloadBytes = 1u << 20;
  /// Length header size in bytes.
  static constexpr size_t kHeaderBytes = 4;

  /// \param rejectEmptyFrame When true, a declared zero-length payload is
  /// treated as kInvalidLength; when false, empty payload frames are kept.
  explicit FrameCodec(bool rejectEmptyFrame = false);

  /// Encode a payload into a complete frame (header + body).
  ///
  /// \param payload Raw body bytes.
  /// \param out     Receives the encoded frame; left untouched on failure.
  /// \return false when payload exceeds kMaxPayloadBytes.
  static bool Encode(const std::vector<uint8_t>& payload,
                     std::vector<uint8_t>& out);

  /// Feed a chunk of incoming stream bytes. Returns every complete frame
  /// available after this chunk. On error the internal buffer is Reset()
  /// and the offending bytes are discarded; the caller should drop the
  /// connection that produced the error.
  FrameFeedResult Feed(const uint8_t* data, size_t size);
  FrameFeedResult Feed(const std::vector<uint8_t>& data);

  /// Drop all buffered partial-frame state.
  void Reset();

  bool rejectEmptyFrame() const { return reject_empty_; }
  void setRejectEmptyFrame(bool value) { reject_empty_ = value; }

 private:
  std::vector<uint8_t> buffer_;
  size_t consumed_ = 0;
  bool reject_empty_ = false;

  void Compact();
};

}  // namespace pinevault

#endif  // PINEVAULT_PIPE_FRAME_H_
