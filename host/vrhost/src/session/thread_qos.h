// SPDX-License-Identifier: GPL-3.0-or-later
// Threads that encode frames run at QOS_CLASS_USER_INTERACTIVE, like a game's render threads (the libkrun and
// virglrenderer patches do the same for the vCPUs and the GPU worker): a busy host (the VM, shader compiles) must not
// delay the encode. A std::thread starts at QOS_CLASS_DEFAULT and does not take its creator's class, so each such
// thread asks for it itself, first thing.
#pragma once
#include <pthread.h>
#include <pthread/qos.h>

namespace vrhost
{
inline void set_encode_thread_qos()
{
	pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
}
} // namespace vrhost
