#include "pipe_frame.h"

#include <cstring>

namespace pinevault {

namespace {

uint32_t ReadLe32(const uint8_t* p) {
  return static_cast<uint32_t>(p[0]) |
         (static_cast<uint32_t>(p[1]) << 8) |
         (static_cast<uint32_t>(p[2]) << 16) |
         (static_cast<uint32_t>(p[3]) << 24);
}

void WriteLe32(uint8_t* p, uint32_t value) {
  p[0] = static_cast<uint8_t>(value & 0xFFu);
  p[1] = static_cast<uint8_t>((value >> 8) & 0xFFu);
  p[2] = static_cast<uint8_t>((value >> 16) & 0xFFu);
  p[3] = static_cast<uint8_t>((value >> 24) & 0xFFu);
}

}  // namespace

FrameCodec::FrameCodec(bool rejectEmptyFrame)
    : reject_empty_(rejectEmptyFrame) {}

bool FrameCodec::Encode(const std::vector<uint8_t>& payload,
                        std::vector<uint8_t>& out) {
  if (payload.size() > kMaxPayloadBytes) {
    return false;
  }
  out.resize(kHeaderBytes + payload.size());
  WriteLe32(out.data(), static_cast<uint32_t>(payload.size()));
  if (!payload.empty()) {
    std::memcpy(out.data() + kHeaderBytes, payload.data(), payload.size());
  }
  return true;
}

void FrameCodec::Reset() {
  buffer_.clear();
  consumed_ = 0;
}

void FrameCodec::Compact() {
  if (consumed_ == 0) {
    return;
  }
  if (consumed_ >= buffer_.size()) {
    buffer_.clear();
    consumed_ = 0;
    return;
  }
  const size_t remaining = buffer_.size() - consumed_;
  std::memmove(buffer_.data(), buffer_.data() + consumed_, remaining);
  buffer_.resize(remaining);
  consumed_ = 0;
}

FrameFeedResult FrameCodec::Feed(const uint8_t* data, size_t size) {
  FrameFeedResult result;

  if (data != nullptr && size > 0) {
    Compact();
    buffer_.insert(buffer_.end(), data, data + size);
  }

  while (buffer_.size() - consumed_ >= kHeaderBytes) {
    const uint32_t length = ReadLe32(buffer_.data() + consumed_);

    if (length == 0 && reject_empty_) {
      Reset();
      result.error = FrameError::kInvalidLength;
      return result;
    }
    if (length > kMaxPayloadBytes) {
      Reset();
      result.error = FrameError::kFrameTooLarge;
      return result;
    }

    const size_t frameEnd = consumed_ + kHeaderBytes + length;
    if (frameEnd > buffer_.size()) {
      // Half packet: wait for the remaining bytes.
      break;
    }

    std::vector<uint8_t> frame(
        buffer_.begin() + static_cast<std::ptrdiff_t>(consumed_ + kHeaderBytes),
        buffer_.begin() + static_cast<std::ptrdiff_t>(frameEnd));
    result.frames.push_back(std::move(frame));
    consumed_ = frameEnd;
  }

  if (consumed_ >= buffer_.size()) {
    Reset();
  }
  return result;
}

FrameFeedResult FrameCodec::Feed(const std::vector<uint8_t>& data) {
  return Feed(data.data(), data.size());
}

}  // namespace pinevault
