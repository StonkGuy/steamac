// SPDX-License-Identifier: Apache-2.0
// Transport::open_wmtr in a process without DXMT (Proton's steam.exe doing VR_Init for the registry): the runtime
// must load winemetal.so from Wine's unixlib directory (beside the loaded ntdll.so) instead of failing with
// "no host link". Fake ntdll.so / winemetal.so are built by the Makefile into $(OUT)/transport/x86_64-unix.
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#include <string>
#include <thread>

#include "transport.h"

static int checks, failures;
#define CHECK(c)                                                 \
  do {                                                           \
    checks++;                                                    \
    if (!(c)) {                                                  \
      failures++;                                                \
      printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #c);       \
    }                                                            \
  } while (0)

int main(int argc, char **argv) {
  std::string dir = argc > 1 ? argv[1] : "build/transport/x86_64-unix";
  CHECK(!svr::Transport::open_wmtr());  // no Wine unixlib dir loaded: nothing to find
  CHECK(!svr::Transport::open_socket(nullptr));
  CHECK(!svr::Transport::open_socket(""));
  std::string too_long(sizeof(sockaddr_un::sun_path), 'a');
  CHECK(!svr::Transport::open_socket(too_long.c_str()));

  // SocketTransport roundtrip (call + submit) and oversized-path truncation rejection
  {
    sockaddr_un a{};
    char prefix[32];
    snprintf(prefix, sizeof(prefix), "/tmp/svr-tr-%ld-", (long)getpid());
    std::string sock_path(prefix);
    sock_path.append(sizeof(a.sun_path) - 1 - sock_path.size(), 'x');
    unlink(sock_path.c_str());
    int ls = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
    a.sun_family = AF_UNIX;
    memcpy(a.sun_path, sock_path.c_str(), sock_path.size() + 1);
    bool listening = ls >= 0 && bind(ls, (sockaddr *)&a, sizeof(a)) == 0 && listen(ls, 2) == 0;
    CHECK(listening);
    // An oversized path sharing the max-length prefix must be rejected, never truncated to connect to sock_path.
    CHECK(!svr::Transport::open_socket((sock_path + "Z").c_str()));
    if (listening) {
      std::thread srv([&] {
        int c = accept(ls, nullptr, nullptr);
        if (c < 0) return;
        char buf[1024];
        ssize_t n;
        while ((n = recv(c, buf, sizeof(buf), 0)) > 0) {
          auto *h = (const svr_hdr *)buf;
          if (h->op == SVR_HELLO) {
            svr_hello_rep rep{};
            rep.h = {SVR_HELLO, sizeof(rep)};
            rep.version = SVR_VERSION;
            rep.connected = 1;
            send(c, &rep, sizeof(rep), MSG_NOSIGNAL);
          } else if (h->op == SVR_SUBMIT) {
            auto *sr = (const svr_submit_req *)buf;
            int st = (sr->info.flags & SVR_SUBMIT_SIGNAL_ONLY)
                         ? ((sr->info.signal_event[0] == 0x500 && sr->info.signal_value[0] == 9) ? 0 : -22)
                         : (sr->info.frame_id == 42 ? 0 : -22);
            svr_ack ack{{SVR_SUBMIT, sizeof(ack)}, st, 0};
            send(c, &ack, sizeof(ack), MSG_NOSIGNAL);
          }
        }
        close(c);
      });
      auto st = svr::Transport::open_socket(sock_path.c_str());
      CHECK(st && !strcmp(st->name(), "socket"));
      if (st) {
        svr_hello_req hq{{SVR_HELLO, sizeof(hq)}, SVR_VERSION, 1, "test"};
        svr_hello_rep hr{};
        CHECK(st->call(&hq.h, &hr.h, sizeof(hr)) == 0 && hr.connected == 1);
        svr_wmtvr_submit sub{};
        sub.frame_id = 42;
        CHECK(st->submit(sub) == 0);
        sub.signal_event[0] = 0x500;
        sub.signal_value[0] = 9;
        CHECK(st->signal_only(sub) == 0);
      }
      st.reset();
      srv.join();
    }
    if (ls >= 0) close(ls);
    unlink(sock_path.c_str());
  }

  void *nt = dlopen((dir + "/ntdll.so").c_str(), RTLD_NOW | RTLD_GLOBAL);
  CHECK(nt);
  CHECK(!dlopen((dir + "/winemetal.so").c_str(), RTLD_NOW | RTLD_NOLOAD));  // DXMT not loaded yet
  auto t = svr::Transport::open_wmtr();
  CHECK(t && !strcmp(t->name(), "wmtr"));
  if (t) {
    svr_hello_req req{};
    req.h = {SVR_HELLO, sizeof(req)};
    svr_hello_rep rep{};
    CHECK(t->call(&req.h, &rep.h, sizeof(rep)) == 0 && rep.h.op == SVR_HELLO && rep.version == SVR_VERSION);
    svr_wmtvr_submit sub{};
    sub.frame_id = 7;
    sub.eye[0].texture = 0x111;
    sub.wait_event = 0x222;
    sub.wait_value = 3;
    sub.signal_event[0] = 0x333;
    sub.signal_value[0] = 4;
    CHECK(t->submit(sub) == 0);
    CHECK(t->signal_only(sub) == 0);
    void *wm = dlopen((dir + "/winemetal.so").c_str(), RTLD_NOW | RTLD_NOLOAD);
    CHECK(wm);
    if (wm) {
      auto *last = (const svr_wmtvr_submit *)dlsym(wm, "fake_last_submit");
      auto *cnt = (const unsigned *)dlsym(wm, "fake_submit_calls");
      CHECK(last && cnt && *cnt == 2);
      if (last) {
        CHECK((last->flags & SVR_SUBMIT_SIGNAL_ONLY) != 0);
        CHECK(last->signal_event[0] == 0x333 && last->signal_value[0] == 4);
        CHECK(last->eye[0].texture == 0 && last->eye[1].texture == 0 && last->wait_event == 0 && last->wait_value == 0);
      }
    }
  }
  printf("%s: %d checks, %d failures\n", failures ? "FAIL" : "PASS", checks, failures);
  return failures ? 1 : 0;
}
