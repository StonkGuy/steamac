// libkrun v2 C API, found via -Xcc -I<libkrun include dir> (see build.sh).
#ifndef STEAMAC_CKRUN_SHIM_H
#define STEAMAC_CKRUN_SHIM_H

#include <libkrun.h>
#include <libkrun_steamac_gpu.h>
#include <util.h>     // openpty
#include <termios.h>
#include <vraudio.h>  // VR audio region (host/vrhost/include, docs/vr-interfaces.md section 6)
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/mman.h>
#include <unistd.h>

// The cast-based result constants are not imported by Swift.
static const KrunResult STEAMAC_KRUN_DISPLAY_INVALID_SCANOUT_ID = KRUN_ERROR_DISPLAY_BACKEND_INVALID_SCANOUT_ID;
static const KrunResult STEAMAC_KRUN_DISPLAY_INVALID_PARAM = KRUN_ERROR_DISPLAY_BACKEND_INVALID_PARAM;
static const KrunResult STEAMAC_KRUN_DISPLAY_OUT_OF_BUFFERS = KRUN_ERROR_DISPLAY_BACKEND_OUT_OF_BUFFERS;

static const size_t STEAMAC_VRA_REGION_BYTES = VRA_REGION_BYTES;

// A fresh VR audio region (shm_open is variadic, so not callable from Swift): an unlinked, initialised shared
// memory object of VRA_REGION_BYTES. Returns its fd (FD_CLOEXEC; spawn inherits it explicitly) or -errno.
static inline int steamac_vra_create(void) {
  char name[64];
  snprintf(name, sizeof name, "/steamac-vra.%d", (int)getpid());
  shm_unlink(name);
  int fd = shm_open(name, O_RDWR | O_CREAT | O_EXCL, 0600);
  if (fd < 0) return -errno;
  shm_unlink(name);
  int err = 0;
  void *p = MAP_FAILED;
  if (ftruncate(fd, (off_t)VRA_REGION_BYTES) < 0 ||
      (p = mmap(NULL, VRA_REGION_BYTES, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)) == MAP_FAILED) {
    err = errno;
    close(fd);
    return -err;
  }
  vra_region_init((struct vra_region *)p);
  munmap(p, VRA_REGION_BYTES);
  fcntl(fd, F_SETFD, FD_CLOEXEC);
  return fd;
}

#endif
