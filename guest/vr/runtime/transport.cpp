// SPDX-License-Identifier: Apache-2.0
// Host link for the guest runtime: wmtr (production) or a Unix socket (vr-fakehost, tests).
#include "transport.h"

#include <dlfcn.h>
#include <errno.h>
#include <link.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#include <cstdlib>
#include <mutex>
#include <string>

#include "log.h"

namespace svr {
namespace {
class SocketTransport : public Transport {
 public:
  explicit SocketTransport(int fd) : fd_(fd) {}
  ~SocketTransport() override { close(fd_); }
  int call(const svr_hdr *req, svr_hdr *rep, uint32_t rep_cap) override {
    std::lock_guard<std::mutex> g(m_);
    ssize_t sent;
    while ((sent = send(fd_, req, req->size, MSG_NOSIGNAL)) < 0 && errno == EINTR) {}
    if (sent != (ssize_t)req->size) return sent < 0 ? -errno : -EIO;
    ssize_t n;
    while ((n = recv(fd_, rep, rep_cap, 0)) < 0 && errno == EINTR) {}
    if (n < (ssize_t)sizeof(svr_hdr)) return n < 0 ? -errno : -EPROTO;
    if (rep->size != (uint32_t)n) return -EPROTO;
    return 0;
  }
  int submit(const svr_wmtvr_submit &info) override {
    static_assert(sizeof(svr_submit_req) == sizeof(svr_hdr) + sizeof(svr_wmtvr_submit),
                  "svr_submit_req must have no padding");
    svr_submit_req req;
    req.h = {SVR_SUBMIT, sizeof(req)};
    req.info = info;
    svr_ack ack{};
    int r = call(&req.h, &ack.h, sizeof(ack));
    return r ? r : ack.status;
  }
  const char *name() const override { return "socket"; }

 private:
  int fd_;
  std::mutex m_;
};

// int wmtr_vr_call(const void *req, uint32_t req_size, void *rep, uint32_t rep_cap): exported by the wmtr
// client (wmtr/src/wmtr_client.c, loaded by Wine as winemetal.so). Returns 0 or a negative errno.
typedef int (*wmtr_vr_call_fn)(const void *, uint32_t, void *, uint32_t);
// winemetal unix call entry (the wmtr client's __wine_unix_call_funcs[]): NTSTATUS (*)(void *params)
typedef uint32_t (*unix_call_fn)(void *);

class WmtrTransport : public Transport {
 public:
  WmtrTransport(wmtr_vr_call_fn fn, unix_call_fn submit) : fn_(fn), submit_(submit) {}
  int submit(const svr_wmtvr_submit &info) override { return send_submit(info); }
  int signal_only(const svr_wmtvr_submit &info) override {
    svr_wmtvr_submit sig{};
    sig.frame_id = info.frame_id;
    sig.signal_event[0] = info.signal_event[0];
    sig.signal_event[1] = info.signal_event[1];
    sig.signal_value[0] = info.signal_value[0];
    sig.signal_value[1] = info.signal_value[1];
    sig.flags = SVR_SUBMIT_SIGNAL_ONLY;
    return send_submit(sig);
  }
  int call(const svr_hdr *req, svr_hdr *rep, uint32_t rep_cap) override {
    int r = fn_(req, req->size, rep, rep_cap);
    if (r) return r;
    if (rep->size < sizeof(svr_hdr) || rep->size > rep_cap) return -EPROTO;
    return 0;
  }
  const char *name() const override { return "wmtr"; }

 private:
  int send_submit(const svr_wmtvr_submit &info) {
    if (!submit_) return -ENOSYS;
    svr_wmtvr_submit params = info;  // struct unixcall_wmtvr_submit { struct WMTVRSubmitInfo info; }
    uint32_t st = submit_(&params);
    if (st) SVR_ERR("WMTVRSubmit%s: status %#x", (info.flags & SVR_SUBMIT_SIGNAL_ONLY) ? "(SIGNAL_ONLY)" : "", st);
    return st ? -EIO : 0;
  }
  wmtr_vr_call_fn fn_;
  unix_call_fn submit_;
};

struct PhdrSearch {
  std::string winemetal;
  std::string vrclient_dir;
  std::string ntdll_dir;
};

int find_phdr(struct dl_phdr_info *info, size_t, void *out) {
  const char *n = info->dlpi_name;
  size_t len = n ? strlen(n) : 0;
  auto *s = (PhdrSearch *)out;
  if (s->winemetal.empty() && len >= 13 && !strcmp(n + len - 13, "/winemetal.so"))
    s->winemetal = n;
  if (s->vrclient_dir.empty() && len >= 16 && !strcmp(n + len - 16, "/vrclient_x64.so"))
    s->vrclient_dir.assign(n, len - 15);
  if (s->ntdll_dir.empty() && len >= 9 && !strcmp(n + len - 9, "/ntdll.so"))
    s->ntdll_dir.assign(n, len - 8);
  return 0;
}

std::unique_ptr<Transport> try_open_winemetal(const std::string &path, int flags) {
  if (path.empty()) return nullptr;
  void *h = dlopen(path.c_str(), flags);
  if (!h) {
    if (!(flags & RTLD_NOLOAD)) SVR_ERR("cannot load %s: %s", path.c_str(), dlerror());
    return nullptr;
  }
  auto fn = (wmtr_vr_call_fn)dlsym(h, "wmtr_vr_call");
  auto table = (const void *const *)dlsym(h, "__wine_unix_call_funcs");
  if (!fn || !table) {
    SVR_ERR("%s has no wmtr_vr_call (wmtr client too old)", path.c_str());
    if (!(flags & RTLD_NOLOAD)) dlclose(h);
    return nullptr;
  }
  return std::unique_ptr<Transport>(new WmtrTransport(fn, (unix_call_fn)table[SVR_WMTVR_SUBMIT_CALL]));
}
}  // namespace

std::unique_ptr<Transport> Transport::open_socket(const char *path) {
  sockaddr_un a{};
  if (!path || !*path) return nullptr;
  size_t len = strlen(path);
  if (len >= sizeof(a.sun_path)) return nullptr;
  int fd = socket(AF_UNIX, SOCK_SEQPACKET | SOCK_CLOEXEC, 0);
  if (fd < 0) return nullptr;
  a.sun_family = AF_UNIX;
  memcpy(a.sun_path, path, len + 1);
  if (connect(fd, (sockaddr *)&a, sizeof(a))) {
    SVR_ERR("cannot connect to %s: %s", path, strerror(errno));
    close(fd);
    return nullptr;
  }
  return std::unique_ptr<Transport>(new SocketTransport(fd));
}

std::unique_ptr<Transport> Transport::open_wmtr() {
  PhdrSearch s;
  dl_iterate_phdr(find_phdr, &s);
  if (!s.winemetal.empty()) {
    if (auto t = try_open_winemetal(s.winemetal, RTLD_NOW | RTLD_NOLOAD | RTLD_LOCAL)) return t;
  }
  if (!s.vrclient_dir.empty()) {
    if (auto t = try_open_winemetal(s.vrclient_dir + "winemetal.so", RTLD_NOW | RTLD_LOCAL)) return t;
  }
  if (const char *winedllpath = getenv("WINEDLLPATH"); winedllpath && *winedllpath) {
    const char *cur = winedllpath;
    while (*cur) {
      const char *sep = strchr(cur, ':');
      size_t n = sep ? (size_t)(sep - cur) : strlen(cur);
      while (n > 0 && cur[n - 1] == '/') n--;
      if (n > 0) {
        std::string candidate(cur, n);
        candidate += "/x86_64-unix/winemetal.so";
        if (auto t = try_open_winemetal(candidate, RTLD_NOW | RTLD_LOCAL)) return t;
      }
      if (!sep) break;
      cur = sep + 1;
    }
  }
  if (!s.ntdll_dir.empty()) {
    if (auto t = try_open_winemetal(s.ntdll_dir + "winemetal.so", RTLD_NOW | RTLD_LOCAL)) return t;
  }
  return nullptr;
}

std::unique_ptr<Transport> Transport::open_default() {
  if (const char *s = getenv("STEAMAC_VR_SOCKET"); s && *s) return open_socket(s);
  return open_wmtr();
}
}  // namespace svr
