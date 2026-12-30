// Unit tests for the pure-C++17 FrameCodec. Compile and run on macOS/Linux:
//
//   clang++ -std=c++17 -Wall -Wextra -I../ ..\pipe_frame.cpp \
//       ..\..\pipe_ipc_server.cpp pipe_frame_test.cpp -o /tmp/pipe_frame_test
//   /tmp/pipe_frame_test && rm /tmp/pipe_frame_test
//
// The non-Windows branch of pipe_ipc_server.cpp is a compile-only stub, so it
// is linked here to prove the stub builds cleanly.

#include "../pipe_frame.h"

#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

namespace {

using pinevault::FrameCodec;
using pinevault::FrameError;

int failures = 0;

#define CHECK(cond, message)                                               \
  do {                                                                     \
    if (!(cond)) {                                                         \
      std::fprintf(stderr, "  FAIL: %s (%s:%d)\n", message, __FILE__,     \
                   __LINE__);                                             \
      ++failures;                                                         \
    }                                                                      \
  } while (0)

std::vector<uint8_t> Bytes(const std::string& s) {
  return std::vector<uint8_t>(s.begin(), s.end());
}

// 1. Half packet fed one byte at a time must reassemble one identical frame.
void TestByteByByteSlice() {
  std::printf("[1] byte-by-byte sliced half packet\n");
  const std::vector<uint8_t> payload = Bytes("hello-pinevault");
  std::vector<uint8_t> frame;
  CHECK(FrameCodec::Encode(payload, frame), "encode payload");

  FrameCodec codec;
  std::vector<uint8_t> collected;
  for (size_t i = 0; i < frame.size(); ++i) {
    const auto result = codec.Feed(&frame[i], 1);
    CHECK(!result.hasError(), "no parse error on single byte");
    for (const auto& f : result.frames) {
      collected.insert(collected.end(), f.begin(), f.end());
    }
  }
  CHECK(collected == payload, "reassembled payload matches original");
}

// 2. Two complete frames arriving in one write must both parse (sticky packet).
void TestStickyTwoFrames() {
  std::printf("[2] two sticky frames in one feed\n");
  const std::vector<uint8_t> a = Bytes("{\"type\":\"ping\"}");
  const std::vector<uint8_t> b = Bytes("{\"type\":\"health\"}");
  std::vector<uint8_t> fa, fb, both;
  CHECK(FrameCodec::Encode(a, fa), "encode a");
  CHECK(FrameCodec::Encode(b, fb), "encode b");
  both.insert(both.end(), fa.begin(), fa.end());
  both.insert(both.end(), fb.begin(), fb.end());

  FrameCodec codec;
  const auto result = codec.Feed(both);
  CHECK(!result.hasError(), "no parse error");
  CHECK(result.frames.size() == 2, "exactly two frames parsed");
  if (result.frames.size() == 2) {
    CHECK(result.frames[0] == a, "first frame body matches");
    CHECK(result.frames[1] == b, "second frame body matches");
  }
}

// 3. Declared length 0x7FFFFFFF must be rejected as frame_too_large, and
//    the parser state must be reset so a later valid frame parses again.
void TestOversizeLengthRejected() {
  std::printf("[3] oversized length 0x7FFFFFFF rejected\n");
  const uint8_t header[4] = {0xFF, 0xFF, 0xFF, 0x7F};

  FrameCodec codec;
  const auto bad = codec.Feed(header, sizeof(header));
  CHECK(bad.hasError(), "oversize feed reports an error");
  CHECK(bad.error == FrameError::kFrameTooLarge, "error is frame_too_large");
  CHECK(bad.frames.empty(), "no frame emitted for oversize");

  // State was Reset: a fresh small frame must parse cleanly.
  const std::vector<uint8_t> payload = Bytes("ok");
  std::vector<uint8_t> frame;
  CHECK(FrameCodec::Encode(payload, frame), "encode recovery frame");
  const auto recovery = codec.Feed(frame);
  CHECK(!recovery.hasError(), "no error after reset");
  CHECK(recovery.frames.size() == 1, "recovery frame parsed");
  CHECK(recovery.frames.size() == 1 && recovery.frames[0] == payload,
        "recovery body matches");
}

// 4. Truncated frame (header declares 10 bytes, only 3 body bytes arrive)
//    must wait for more bytes; Reset() must discard the residual buffer.
void TestTruncatedAndResidual() {
  std::printf("[4] truncated frame waits; Reset discards residual\n");
  const uint8_t header[4] = {10, 0, 0, 0};
  const uint8_t part[3] = {1, 2, 3};

  FrameCodec codec;
  auto r = codec.Feed(header, sizeof(header));
  CHECK(!r.hasError() && r.frames.empty(), "header buffered, no frame yet");
  r = codec.Feed(part, sizeof(part));
  CHECK(!r.hasError() && r.frames.empty(), "still waiting for body bytes");

  // Remaining 7 bytes complete the frame.
  const uint8_t rest[7] = {4, 5, 6, 7, 8, 9, 10};
  r = codec.Feed(rest, sizeof(rest));
  CHECK(!r.hasError(), "no error on completion");
  CHECK(r.frames.size() == 1, "frame completes after remaining bytes");
  if (r.frames.size() == 1) {
    CHECK(r.frames[0].size() == 10, "body length matches declared length");
  }

  // Reset must drop the half-buffered state.
  FrameCodec c2;
  c2.Feed(header, sizeof(header));
  c2.Feed(part, sizeof(part));
  c2.Reset();
  const std::vector<uint8_t> payload = Bytes("after-reset");
  std::vector<uint8_t> frame;
  CHECK(FrameCodec::Encode(payload, frame), "encode post-reset frame");
  const auto after = c2.Feed(frame);
  CHECK(!after.hasError() && after.frames.size() == 1,
        "post-reset feed parses cleanly");
}

// 5. Empty frame policy: zero-length payload rejected when configured,
//    accepted otherwise.
void TestEmptyFramePolicy() {
  std::printf("[5] empty frame policy\n");
  const uint8_t zeroHeader[4] = {0, 0, 0, 0};

  FrameCodec rejecter(true);
  const auto rejected = rejecter.Feed(zeroHeader, sizeof(zeroHeader));
  CHECK(rejected.hasError(), "empty frame flagged");
  CHECK(rejected.error == FrameError::kInvalidLength,
        "error is invalid_length");

  FrameCodec acceptor(false);
  const auto accepted = acceptor.Feed(zeroHeader, sizeof(zeroHeader));
  CHECK(!accepted.hasError(), "empty frame accepted by policy");
  CHECK(accepted.frames.size() == 1, "one empty frame emitted");
  CHECK(accepted.frames.size() == 1 && accepted.frames[0].empty(),
        "emitted frame body is empty");
}

// 6. UTF-8 Chinese payload round-trip, split across a multibyte boundary.
void TestUtf8ChineseRoundTrip() {
  std::printf("[6] UTF-8 Chinese body round-trip\n");
  const std::string zh = u8"松匣 测试 🔑 凭证条目";
  const std::vector<uint8_t> payload(zh.begin(), zh.end());

  std::vector<uint8_t> frame;
  CHECK(FrameCodec::Encode(payload, frame), "encode UTF-8 payload");

  FrameCodec codec;
  // Split at an arbitrary offset inside a multibyte sequence.
  const size_t split = 7;
  const auto r1 = codec.Feed(frame.data(), split);
  const auto r2 = codec.Feed(frame.data() + split, frame.size() - split);
  CHECK(!r1.hasError() && !r2.hasError(), "no UTF-8 parse error");
  CHECK(r1.frames.empty(), "first slice is a half packet");
  CHECK(r2.frames.size() == 1, "second slice completes the frame");
  if (r2.frames.size() == 1) {
    const std::string back(r2.frames[0].begin(), r2.frames[0].end());
    CHECK(back == zh, "decoded UTF-8 body matches original");
  }
}

}  // namespace

int main() {
  TestByteByByteSlice();
  TestStickyTwoFrames();
  TestOversizeLengthRejected();
  TestTruncatedAndResidual();
  TestEmptyFramePolicy();
  TestUtf8ChineseRoundTrip();

  if (failures == 0) {
    std::printf("ALL 6 FRAME CODEC TESTS PASSED\n");
    return 0;
  }
  std::printf("%d CHECK(S) FAILED\n", failures);
  return 1;
}
