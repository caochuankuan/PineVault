// PipeIpcServer: Windows Named Pipe local IPC server for the PineVault bridge.
//
// On Windows it creates a message-mode Named Pipe, hands complete frames to a
// Dart-side callback (wired up later through a Flutter MethodChannel), and
// writes Dart responses back to the originating pipe instance.
//
// On non-Windows platforms the same public API is provided as a stub so the
// codebase compiles cleanly under macOS / Linux; Start() returns false there.
#ifndef PINEVAULT_PIPE_IPC_SERVER_H_
#define PINEVAULT_PIPE_IPC_SERVER_H_

#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <vector>

namespace pinevault {

/// Invoked on a worker thread whenever a complete frame arrives from a pipe
/// client.
///
/// \param connId     Opaque id of the accepting pipe instance; pass it back
///                   to DeliverResponse so the response reaches the correct
///                   instance when several clients are connected.
/// \param frame      Complete wire frame bytes (4-byte LE length header +
///                   UTF-8 JSON body), exactly what Dart
///                   `LocalIpcService.handleFrameBytes` expects.
/// \param requestTag Monotonic tag assigned by C++ for this request; pass the
///                   same tag back to DeliverResponse. This is a C++-side
///                   transport correlation handle only; the request's string
///                   `id` lives in the JSON body and stays on the Dart side.
using FrameFromClientCallback = std::function<void(
    uint64_t connId, const std::vector<uint8_t>& frame, uint64_t requestTag)>;

class PipeIpcServer {
 public:
  /// \param pipeName Full NT pipe name. Defaults to
  ///                 `\\.\pipe\pinevault_bridge`.
  explicit PipeIpcServer(
      const std::wstring& pipeName = L"\\\\.\\pipe\\pinevault_bridge");
  ~PipeIpcServer();

  PipeIpcServer(const PipeIpcServer&) = delete;
  PipeIpcServer& operator=(const PipeIpcServer&) = delete;

  /// Start the listener and worker threads. |onFrame| must remain valid until
  /// Stop() returns.
  ///
  /// \return true on Windows when the listener started; always false on
  /// non-Windows stubs.
  bool Start(FrameFromClientCallback onFrame);

  /// Stop the listener, close every pipe instance and join all threads.
  /// Safe to call multiple times.
  void Stop();

  /// Write a response frame back to the pipe instance identified by
  /// |connId|. Unknown / stale ids are ignored. Safe to call from any thread;
  /// writes are serialized per connection.
  ///
  /// The response is written only when |requestTag| matches a still-pending
  /// request on that connection (strict request/response pairing); the matched
  /// tag is consumed. Returns true when the frame was handed to the pipe,
  /// false when the connection was unknown/reaped, the tag was unknown or
  /// already consumed, or the handle was closed. Never throws.
  bool DeliverResponse(uint64_t connId, uint64_t requestTag,
                       const std::vector<uint8_t>& responseFrame);

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

}  // namespace pinevault

#endif  // PINEVAULT_PIPE_IPC_SERVER_H_
