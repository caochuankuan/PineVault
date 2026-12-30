#include "pipe_ipc_server.h"

#if defined(_WIN32)

#include <windows.h>
#include <sddl.h>

#include <atomic>
#include <memory>
#include <mutex>
#include <thread>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "pipe_frame.h"

namespace pinevault {

struct PipeIpcServer::Impl {
  static constexpr int kMaxInstances = 8;
  static constexpr DWORD kBufferSize = 65536;
  static constexpr DWORD kConnectTimeoutMs = 20000;
  static constexpr DWORD kIoTimeoutMs = 20000;

  struct Connection {
    uint64_t id = 0;
    HANDLE pipe = INVALID_HANDLE_VALUE;
    std::thread worker;
    std::atomic<bool> stopped{false};
    FrameCodec codec;
    // Serializes the write path and the handle lifetime for this connection.
    // Everything guarded by writeMutex touches this connection only: no
    // callback into upper layers and no registryMutex acquisition while held.
    std::mutex writeMutex;
    // C++-side request tags awaiting a response, guarded by writeMutex.
    std::unordered_set<uint64_t> pendingTags;
  };

  explicit Impl(std::wstring name) : pipeName(std::move(name)) {}

  bool BuildSecurityDescriptor();
  void ReleaseSecurityDescriptor();

  void ListenerLoop();
  void WorkerLoop(std::shared_ptr<Connection> conn);
  void ReapConnection(const std::shared_ptr<Connection>& conn);
  // Closes the pipe handle and drops pending tags, under conn->writeMutex.
  void CloseConnectionHandle(const std::shared_ptr<Connection>& conn);
  bool WriteFrame(Connection& conn, const std::vector<uint8_t>& wireFrame);

  std::wstring pipeName;
  FrameFromClientCallback onFrame;

  // Test seam: when set, replaces the real WriteFile path. Invoked under the
  // connection's writeMutex; never exercised on the production path.
  std::function<bool(Connection&, const std::vector<uint8_t>&)> writeSink;

  std::atomic<bool> running{false};
  std::thread listenerThread;

  std::mutex registryMutex;
  std::unordered_map<uint64_t, std::shared_ptr<Connection>> connections;

  std::atomic<uint64_t> nextConnId{1};
  std::atomic<uint64_t> nextTag{1};
  std::atomic<int> activeInstances{0};
  HANDLE instanceSlotEvent = nullptr;

  // Security descriptor state (built once, released in Stop()).
  PSID userSid = nullptr;
  LPWSTR sidString = nullptr;
  PSECURITY_DESCRIPTOR secDesc = nullptr;
  SECURITY_ATTRIBUTES securityAttr{};
  bool securityAttrValid = false;
};

// ---------------------------------------------------------------------------
// Security descriptor: DACL restricted to the current process user SID and
// LocalSystem. SDDL "D:P" protects the DACL against inheritance changes.
// ---------------------------------------------------------------------------

bool PipeIpcServer::Impl::BuildSecurityDescriptor() {
  HANDLE token = nullptr;
  if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) {
    return false;
  }

  DWORD needed = 0;
  GetTokenInformation(token, TokenUser, nullptr, 0, &needed);
  if (needed == 0) {
    CloseHandle(token);
    return false;
  }
  std::vector<uint8_t> tokenBuf(needed);
  auto* tokenUser = reinterpret_cast<TOKEN_USER*>(tokenBuf.data());
  if (!GetTokenInformation(token, TokenUser, tokenUser, needed, &needed)) {
    CloseHandle(token);
    return false;
  }

  const DWORD sidBytes = GetLengthSid(tokenUser->User.Sid);
  PSID localSid = static_cast<PSID>(LocalAlloc(LPTR, sidBytes));
  if (localSid == nullptr ||
      !CopySid(sidBytes, localSid, tokenUser->User.Sid)) {
    if (localSid != nullptr) LocalFree(localSid);
    CloseHandle(token);
    return false;
  }
  CloseHandle(token);

  LPWSTR localSidString = nullptr;
  if (!ConvertSidToStringSidW(localSid, &localSidString)) {
    LocalFree(localSid);
    return false;
  }

  PSECURITY_DESCRIPTOR localSecDesc = nullptr;
  const std::wstring sddl =
      L"D:P(A;;GA;;;" + std::wstring(localSidString) + L")(A;;GA;;;SY)";
  if (!ConvertStringSecurityDescriptorToSecurityDescriptorW(
          sddl.c_str(), SDDL_REVISION_1, &localSecDesc, nullptr)) {
    LocalFree(localSidString);
    LocalFree(localSid);
    return false;
  }

  // Commit the acquired resources only after every step succeeded; the
  // early-return paths above free anything allocated locally.
  userSid = localSid;
  sidString = localSidString;
  secDesc = localSecDesc;
  securityAttr.nLength = sizeof(SECURITY_ATTRIBUTES);
  securityAttr.lpSecurityDescriptor = secDesc;
  securityAttr.bInheritHandle = FALSE;
  securityAttrValid = true;
  return true;
}

void PipeIpcServer::Impl::ReleaseSecurityDescriptor() {
  if (secDesc != nullptr) {
    LocalFree(secDesc);
    secDesc = nullptr;
  }
  if (sidString != nullptr) {
    LocalFree(sidString);
    sidString = nullptr;
  }
  if (userSid != nullptr) {
    LocalFree(userSid);
    userSid = nullptr;
  }
  securityAttrValid = false;
}

// ---------------------------------------------------------------------------
// Listener: create one pipe instance per accepted client, hand off to a
// worker thread, then wait for the next connection.
// ---------------------------------------------------------------------------

void PipeIpcServer::Impl::ListenerLoop() {
  while (running.load()) {
    // Throttle to kMaxInstances concurrent clients.
    while (activeInstances.load() >= kMaxInstances && running.load()) {
      WaitForSingleObject(instanceSlotEvent, 100);
    }
    if (!running.load()) {
      break;
    }

    HANDLE pipe = CreateNamedPipeW(
        pipeName.c_str(),
        PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED,
        PIPE_TYPE_MESSAGE | PIPE_READMODE_MESSAGE | PIPE_WAIT |
            PIPE_REJECT_REMOTE_CLIENTS,
        kMaxInstances, kBufferSize, kBufferSize, kConnectTimeoutMs,
        securityAttrValid ? &securityAttr : nullptr);
    if (pipe == INVALID_HANDLE_VALUE) {
      Sleep(200);
      continue;
    }

    OVERLAPPED connectOv{};
    connectOv.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);

    BOOL connected = FALSE;
    ConnectNamedPipe(pipe, &connectOv);
    const DWORD connectErr = GetLastError();
    if (connectErr == ERROR_IO_PENDING) {
      if (WaitForSingleObject(connectOv.hEvent, kConnectTimeoutMs) ==
          WAIT_OBJECT_0) {
        DWORD transferred = 0;
        connected = GetOverlappedResult(pipe, &connectOv, &transferred, FALSE);
      } else {
        CancelIoEx(pipe, &connectOv);
      }
    } else if (connectErr == ERROR_PIPE_CONNECTED) {
      connected = TRUE;
    }

    CloseHandle(connectOv.hEvent);

    if (!connected) {
      CloseHandle(pipe);
      continue;
    }

    auto conn = std::make_shared<Connection>();
    conn->id = nextConnId.fetch_add(1);
    conn->pipe = pipe;
    {
      std::lock_guard<std::mutex> lock(registryMutex);
      connections[conn->id] = conn;
    }
    activeInstances.fetch_add(1);
    conn->worker = std::thread(&Impl::WorkerLoop, this, conn);
  }
}

// ---------------------------------------------------------------------------
// Worker: overlapped ReadFile -> FrameCodec -> onFrame callback. The worker
// owns the read side; DeliverResponse serializes writes through writeMutex.
// ---------------------------------------------------------------------------

void PipeIpcServer::Impl::WorkerLoop(std::shared_ptr<Connection> conn) {
  std::vector<uint8_t> readBuf(kBufferSize);
  OVERLAPPED readOv{};
  readOv.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);

  while (!conn->stopped && running.load()) {
    DWORD transferred = 0;
    BOOL ok = ReadFile(conn->pipe, readBuf.data(),
                       static_cast<DWORD>(readBuf.size()), &transferred,
                       &readOv);
    if (!ok && GetLastError() == ERROR_IO_PENDING) {
      if (WaitForSingleObject(readOv.hEvent, kIoTimeoutMs) == WAIT_OBJECT_0) {
        ok = GetOverlappedResult(conn->pipe, &readOv, &transferred, FALSE);
      } else {
        CancelIoEx(conn->pipe, &readOv);
        break;
      }
    }
    if (!ok || transferred == 0) {
      break;  // Disconnected or read failure.
    }

    FrameFeedResult fed = conn->codec.Feed(readBuf.data(), transferred);
    if (fed.hasError()) {
      break;
    }
    for (auto& body : fed.frames) {
      // Reconstruct the full wire frame (header + body) for the Dart side,
      // whose `handleFrameBytes` expects the complete framed message.
      std::vector<uint8_t> wireFrame;
      if (!FrameCodec::Encode(body, wireFrame)) {
        continue;
      }
      const uint64_t tag = nextTag.fetch_add(1);
      {
        std::lock_guard<std::mutex> lock(conn->writeMutex);
        if (conn->stopped.load()) continue;
        conn->pendingTags.insert(tag);
      }
      if (onFrame) {
        onFrame(conn->id, wireFrame, tag);
      }
    }
  }

  ReapConnection(conn);
  CloseHandle(readOv.hEvent);
}

void PipeIpcServer::Impl::ReapConnection(
    const std::shared_ptr<Connection>& conn) {
  conn->stopped.store(true);
  CancelIoEx(conn->pipe, nullptr);
  {
    std::lock_guard<std::mutex> lock(registryMutex);
    connections.erase(conn->id);
  }
  CloseConnectionHandle(conn);
  activeInstances.fetch_sub(1);
  SetEvent(instanceSlotEvent);
}

void PipeIpcServer::Impl::CloseConnectionHandle(
    const std::shared_ptr<Connection>& conn) {
  // Handle close and tag drop happen under the same per-connection write lock
  // that guards every WriteFile, so a concurrent DeliverResponse cannot write
  // through a handle that has already been closed (and possibly recycled).
  std::lock_guard<std::mutex> lock(conn->writeMutex);
  if (conn->pipe != INVALID_HANDLE_VALUE) {
    CloseHandle(conn->pipe);
    conn->pipe = INVALID_HANDLE_VALUE;
  }
  conn->pendingTags.clear();
}

bool PipeIpcServer::Impl::WriteFrame(Connection& conn,
                                     const std::vector<uint8_t>& wireFrame) {
  if (writeSink) {
    return writeSink(conn, wireFrame);
  }

  OVERLAPPED writeOv{};
  writeOv.hEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);

  DWORD written = 0;
  BOOL ok = WriteFile(conn.pipe, wireFrame.data(),
                       static_cast<DWORD>(wireFrame.size()), &written,
                       &writeOv);
  if (!ok && GetLastError() == ERROR_IO_PENDING) {
    if (WaitForSingleObject(writeOv.hEvent, kIoTimeoutMs) == WAIT_OBJECT_0) {
      ok = GetOverlappedResult(conn.pipe, &writeOv, &written, FALSE);
    } else {
      CancelIoEx(conn.pipe, &writeOv);
      ok = FALSE;
    }
  }
  CloseHandle(writeOv.hEvent);
  return ok != FALSE;
}

// ---------------------------------------------------------------------------
// Public API (Windows implementation)
// ---------------------------------------------------------------------------

PipeIpcServer::PipeIpcServer(const std::wstring& pipeName)
    : impl_(std::make_unique<Impl>(pipeName)) {}

PipeIpcServer::~PipeIpcServer() {
  Stop();
}

bool PipeIpcServer::Start(FrameFromClientCallback onFrame) {
  if (impl_->running.exchange(true)) {
    return true;
  }
  impl_->onFrame = std::move(onFrame);

  // Security descriptor failure is non-fatal: the pipe still starts, but
  // README.md documents that the ACL is a defense-in-depth measure and the
  // Dart-side HMAC token authentication remains mandatory.
  impl_->BuildSecurityDescriptor();

  impl_->instanceSlotEvent = CreateEventW(nullptr, TRUE, FALSE, nullptr);
  impl_->listenerThread = std::thread(&Impl::ListenerLoop, impl_.get());
  return true;
}

void PipeIpcServer::Stop() {
  if (!impl_->running.exchange(false)) {
    return;
  }

  if (impl_->instanceSlotEvent != nullptr) {
    SetEvent(impl_->instanceSlotEvent);
  }

  // Snapshot and cancel pending I/O so worker waits unblock.
  std::vector<std::shared_ptr<Impl::Connection>> snapshot;
  {
    std::lock_guard<std::mutex> lock(impl_->registryMutex);
    snapshot.reserve(impl_->connections.size());
    for (const auto& entry : impl_->connections) {
      snapshot.push_back(entry.second);
    }
  }
  for (const auto& conn : snapshot) {
    CancelIoEx(conn->pipe, nullptr);
  }

  if (impl_->listenerThread.joinable()) {
    impl_->listenerThread.join();
  }

  // Snapshot workers under the lock, then join without holding the lock:
  // ReapConnection() on each worker also takes registryMutex, so joining
  // while holding it would deadlock.
  std::vector<std::shared_ptr<Impl::Connection>> workers;
  {
    std::lock_guard<std::mutex> lock(impl_->registryMutex);
    workers.reserve(impl_->connections.size());
    for (const auto& entry : impl_->connections) {
      workers.push_back(entry.second);
    }
  }
  for (const auto& conn : workers) {
    if (conn->worker.joinable()) {
      conn->worker.join();
    }
  }

  // Any connection that survived the worker join (e.g. reaping raced ahead)
  // still has its handle closed here, under the per-connection write lock.
  std::vector<std::shared_ptr<Impl::Connection>> remaining;
  {
    std::lock_guard<std::mutex> lock(impl_->registryMutex);
    remaining.reserve(impl_->connections.size());
    for (const auto& entry : impl_->connections) {
      remaining.push_back(entry.second);
    }
    impl_->connections.clear();
  }
  for (const auto& conn : remaining) {
    impl_->CloseConnectionHandle(conn);
  }

  impl_->ReleaseSecurityDescriptor();
  if (impl_->instanceSlotEvent != nullptr) {
    CloseHandle(impl_->instanceSlotEvent);
    impl_->instanceSlotEvent = nullptr;
  }
}

bool PipeIpcServer::DeliverResponse(uint64_t connId, uint64_t requestTag,
                                   const std::vector<uint8_t>& responseFrame) {
  std::shared_ptr<Impl::Connection> conn;
  {
    std::lock_guard<std::mutex> lock(impl_->registryMutex);
    auto it = impl_->connections.find(connId);
    if (it == impl_->connections.end()) {
      return false;  // Unknown / stale connection.
    }
    conn = it->second;
  }

  // Lock order: registryMutex is released before taking conn->writeMutex.
  // Under writeMutex we only touch this connection's local state; no
  // registryMutex is re-acquired and no upper-layer callback runs.
  std::lock_guard<std::mutex> lock(conn->writeMutex);
  if (conn->stopped.load() || responseFrame.empty()) {
    return false;
  }
  if (conn->pipe == INVALID_HANDLE_VALUE) {
    return false;
  }

  // Strict pairing: the tag must still be pending on this connection. A
  // mismatched / reused / already-consumed tag is rejected instead of being
  // written, which prevents mixing responses when several requests are
  // in flight on the same pipe instance.
  auto tagIt = conn->pendingTags.find(requestTag);
  if (tagIt == conn->pendingTags.end()) {
    return false;
  }
  conn->pendingTags.erase(tagIt);

  // |responseFrame| is the full wire frame returned by Dart
  // (`IpcFrameCodec.encode` already prepended the length header), so it is
  // written back verbatim; no second header is added. Write failures are not
  // retried here; the connection is reaped by the worker thread on its next
  // read/error cycle.
  return impl_->WriteFrame(*conn, responseFrame);
}

}  // namespace pinevault

#else  // !_WIN32 — compile-only stub.

#include "pipe_ipc_server.h"

namespace pinevault {

struct PipeIpcServer::Impl {};

PipeIpcServer::PipeIpcServer(const std::wstring& /*pipeName*/)
    : impl_(std::make_unique<Impl>()) {}

PipeIpcServer::~PipeIpcServer() = default;

bool PipeIpcServer::Start(FrameFromClientCallback /*onFrame*/) {
  return false;
}

void PipeIpcServer::Stop() {}

bool PipeIpcServer::DeliverResponse(uint64_t /*connId*/,
                                   uint64_t /*requestTag*/,
                                   const std::vector<uint8_t>& /*responseFrame*/) {
  return false;
}

}  // namespace pinevault

#endif  // _WIN32
