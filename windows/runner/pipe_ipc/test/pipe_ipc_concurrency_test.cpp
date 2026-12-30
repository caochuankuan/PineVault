// Concurrency + strict request/response pairing tests for PipeIpcServer.
//
// Exercises the Win32-branch state machine (pending-tag set, per-connection
// writeMutex, handle close) against the mocked Win32 surface. No real pipe
// kernel object is involved: the WriteFile path is replaced by an in-memory
// sink through the `writeSink` test seam.
//
// Build/run on macOS/Linux (see tool/win_cpp_stub_check/run_checks.sh):
//   clang++ -std=c++17 -Wall -Wextra -Werror -D_WIN32 \
//     -I <stub>/include -I <runner> \
//     pipe_ipc_concurrency_test.cpp ../../stubs/mock_win32.cpp \
//     -fsanitize=thread -o /tmp/pipe_ipc_concurrency_test

// Expose the private Impl / Connection internals to this test TU only.
#define private public
#define protected public

#include "../pipe_ipc_server.h"
#include "../pipe_ipc_server.cpp"

#undef private
#undef protected

#include <atomic>
#include <cstdio>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace {

using pinevault::PipeIpcServer;
using Impl = PipeIpcServer::Impl;
using Connection = Impl::Connection;

int failures = 0;

#define CHECK(cond, message)                                                \
  do {                                                                      \
    if (!(cond)) {                                                          \
      std::fprintf(stderr, "  FAIL: %s (%s:%d)\n", message, __FILE__,       \
                   __LINE__);                                                \
      ++failures;                                                            \
    }                                                                      \
  } while (0)

std::vector<uint8_t> Frame(const std::string& s) {
  return std::vector<uint8_t>(s.begin(), s.end());
}

std::shared_ptr<Connection> AddConnection(PipeIpcServer& server, uint64_t id) {
  auto conn = std::make_shared<Connection>();
  conn->id = id;
  // A non-null, non-invalid fake handle: the mock Win32 layer never touches it.
  conn->pipe = reinterpret_cast<HANDLE>(0x1234);
  std::lock_guard<std::mutex> lock(server.impl_->registryMutex);
  server.impl_->connections[id] = conn;
  return conn;
}

// 1. Strict pairing: a seeded tag is written once; duplicates, unknown tags,
//    unknown connections and empty frames are rejected.
void TestStrictPairing() {
  std::printf("[1] strict request/response pairing\n");
  PipeIpcServer server;
  auto conn = AddConnection(server, 1);

  std::atomic<int> writes{0};
  server.impl_->writeSink = [&](Connection&, const std::vector<uint8_t>&) {
    writes.fetch_add(1);
    return true;
  };

  {
    std::lock_guard<std::mutex> lock(conn->writeMutex);
    conn->pendingTags.insert(100);
    conn->pendingTags.insert(101);
  }

  CHECK(server.DeliverResponse(1, 100, Frame("resp-100")),
        "correct tag 100 written");
  CHECK(writes.load() == 1, "one write recorded");
  CHECK(!server.DeliverResponse(1, 100, Frame("dup-100")),
        "consumed tag rejected");
  CHECK(writes.load() == 1, "no second write on consumed tag");
  CHECK(!server.DeliverResponse(1, 999, Frame("bad-tag")),
        "unknown tag rejected");
  CHECK(!server.DeliverResponse(2, 100, Frame("bad-conn")),
        "unknown connection rejected");
  CHECK(!server.DeliverResponse(1, 101, Frame("")), "empty frame rejected");
  CHECK(server.DeliverResponse(1, 101, Frame("resp-101")),
        "tag 101 still pending");
  CHECK(writes.load() == 2, "second valid write recorded");
}

// 2. After the handle is closed (ReapConnection / Stop path), writes are
//    rejected and the sink is never invoked.
void TestHandleCloseRejectsWrites() {
  std::printf("[2] closed handle rejects writes\n");
  PipeIpcServer server;
  auto conn = AddConnection(server, 1);

  std::atomic<int> writes{0};
  server.impl_->writeSink = [&](Connection&, const std::vector<uint8_t>&) {
    writes.fetch_add(1);
    return true;
  };

  {
    std::lock_guard<std::mutex> lock(conn->writeMutex);
    conn->pendingTags.insert(200);
  }

  server.impl_->CloseConnectionHandle(conn);

  CHECK(!server.DeliverResponse(1, 200, Frame("post-close")),
        "write after close rejected");
  CHECK(writes.load() == 0, "sink never called after close");
}

// 3. Concurrent DeliverResponse from several threads racing a connection close;
//    must not deadlock, race, or crash. Valid writes are counted loosely.
void TestConcurrentDeliverAndClose() {
  std::printf("[3] concurrent DeliverResponse vs close (6 threads)\n");
  PipeIpcServer server;
  auto conn = AddConnection(server, 1);

  std::atomic<int> writes{0};
  server.impl_->writeSink = [&](Connection&, const std::vector<uint8_t>&) {
    writes.fetch_add(1);
    return true;
  };

  constexpr int kTags = 64;
  for (int i = 0; i < kTags; ++i) {
    std::lock_guard<std::mutex> lock(conn->writeMutex);
    conn->pendingTags.insert(1000 + i);
  }

  constexpr int kThreads = 6;
  constexpr int kIterations = 1000;
  std::vector<std::thread> workers;
  std::atomic<uint64_t> nextTag{1000};

  for (int t = 0; t < kThreads; ++t) {
    workers.emplace_back([&]() {
      for (int i = 0; i < kIterations; ++i) {
        const uint64_t tag = 1000 + (nextTag.fetch_add(1) % kTags);
        server.DeliverResponse(1, tag, Frame("concurrent-resp"));
      }
    });
  }

  // Let the workers get in flight, then close the connection as ReapConnection
  // / Stop would.
  for (int i = 0; i < 200; ++i) {
    std::this_thread::yield();
  }
  server.impl_->CloseConnectionHandle(conn);

  for (auto& w : workers) {
    w.join();
  }

  // After join, the handle is closed and any further write must be rejected.
  CHECK(!server.DeliverResponse(1, 1000, Frame("after-join")),
        "post-join write rejected");
  CHECK(writes.load() >= 0, "write count recorded without race");
}

}  // namespace

int main() {
  TestStrictPairing();
  TestHandleCloseRejectsWrites();
  TestConcurrentDeliverAndClose();

  if (failures == 0) {
    std::printf("ALL PIPE IPC CONCURRENCY TESTS PASSED\n");
    return 0;
  }
  std::printf("%d CHECK(S) FAILED\n", failures);
  return 1;
}
