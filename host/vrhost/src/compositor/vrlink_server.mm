// SPDX-License-Identifier: GPL-3.0-or-later
#include <cmath>
#include "vrlink_server.h"
#include "session/thread_qos.h"
#include "vrlink.h"
#include "vrlink_validate.h"

#import <Metal/Metal.h>
#include <IOSurface/IOSurface.h>
#include <algorithm>
#include <cerrno>
#include <cstddef>
#include <cstdio>
#include <cstring>
#include <deque>
#include <mach/mach.h>
#include <objc/message.h>
#include <optional>
#include <poll.h>
#include <sched.h>
#include <servers/bootstrap.h>
#include <stdexcept>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>
#include <unordered_map>
#include <vector>

extern "C" kern_return_t bootstrap_register2(mach_port_t, name_t, mach_port_t, uint64_t);

namespace vrhost
{
namespace
{
int64_t now_ns()
{
	return int64_t(clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
}

struct Swapchain
{
	vrl_swapchain desc{};
	IOSurfaceRef surface[VRL_MAX_IMAGES]{};
	uint64_t last_used = 0;
	~Swapchain()
	{
		for (auto s: surface)
			if (s)
				CFRelease(s);
	}
};

struct PendingMachSwapchain
{
	uint32_t image_count = 0;
	std::array<IOSurfaceRef, VRL_MAX_IMAGES> surface{};
	uint64_t seq = 0;
	PendingMachSwapchain() = default;
	PendingMachSwapchain(const PendingMachSwapchain &) = delete;
	PendingMachSwapchain & operator=(const PendingMachSwapchain &) = delete;
	PendingMachSwapchain(PendingMachSwapchain && o) noexcept : image_count(o.image_count), surface(o.surface), seq(o.seq)
	{
		o.image_count = 0;
		o.surface.fill(nullptr);
	}
	PendingMachSwapchain & operator=(PendingMachSwapchain && o) noexcept
	{
		if (this != &o)
		{
			reset();
			image_count = o.image_count;
			surface = o.surface;
			seq = o.seq;
			o.image_count = 0;
			o.surface.fill(nullptr);
		}
		return *this;
	}
	void reset()
	{
		for (auto & s: surface)
		{
			if (s)
			{
				CFRelease(s);
				s = nullptr;
			}
		}
		image_count = 0;
	}
	~PendingMachSwapchain() { reset(); }
};

struct ImportedEvent
{
	id<MTLSharedEvent> ev = nil;
	uint64_t last_used = 0;
};

constexpr size_t kMaxSwapchains = 4;
constexpr size_t kMaxPendingMach = 32;
constexpr size_t kMaxImportedEvents = 64;
constexpr size_t kMaxPendingReleases = 4096;

uint64_t pending_mach_key(uint32_t sc_id, uint32_t img_count)
{
	return (uint64_t(sc_id) << 32) | uint64_t(img_count);
}
} // namespace

struct VrLinkServer::impl
{
	int fd;
	mach_port_t port = MACH_PORT_NULL;
	id<MTLDevice> dev = nil;
	bool can_import_event = false;
	bool async_release = false;
	Sink sink;
	MessageHandler other;
	SinkError on_sink_error;
	DropSurfaces on_drop_surfaces;
	std::thread thread;
	std::atomic<bool> quit{false}, closed{false};
	std::atomic<uint64_t> frames{0};
	std::mutex send_mutex;
	std::deque<vrl_release> pending_releases;
	std::optional<vrl_state> pending_state;
	std::atomic<uint64_t> release_queued{0}, release_dropped{0};
	int64_t last_queue_log_ns = 0;
	uint64_t seq = 0;
	std::unordered_map<uint32_t, std::unique_ptr<Swapchain>> chains;
	std::unordered_map<uint64_t, PendingMachSwapchain> pending_mach;
	std::unordered_map<uint32_t, ImportedEvent> events;

	void import_event(uint32_t event_id, mach_port_t sp)
	{
		if (sp == MACH_PORT_NULL)
			return;
		if (can_import_event && dev && event_id != 0)
		{
			using NewSharedEventFn = __attribute__((ns_returns_retained)) ::id (*)(::id, SEL, mach_port_t);
			id<MTLSharedEvent> sh_ev = ((NewSharedEventFn)objc_msgSend)(
			        dev, @selector(newSharedEventWithMachPort:), sp);
			if (sh_ev)
			{
				if (events.size() >= kMaxImportedEvents && !events.contains(event_id))
				{
					auto oldest = events.begin();
					for (auto it = events.begin(); it != events.end(); ++it)
						if (it->second.last_used < oldest->second.last_used)
							oldest = it;
					events.erase(oldest);
				}
				events[event_id] = ImportedEvent{sh_ev, ++seq};
			}
		}
		mach_port_deallocate(mach_task_self(), sp);
	}

	id<MTLSharedEvent> lookup_event(uint32_t id)
	{
		if (!id)
			return nil;
		auto it = events.find(id);
		if (it == events.end())
			return nil;
		it->second.last_used = ++seq;
		return it->second.ev;
	}

	bool take_pending_mach(uint32_t sc_id, Swapchain * sc)
	{
		auto it = pending_mach.find(pending_mach_key(sc_id, sc->desc.image_count));
		if (it == pending_mach.end())
			return false;
		PendingMachSwapchain pm = std::move(it->second);
		pending_mach.erase(it);
		uint32_t cnt = std::min<uint32_t>(pm.image_count, sc->desc.image_count);
		for (uint32_t i = 0; i < VRL_MAX_IMAGES; i++)
		{
			IOSurfaceRef s = pm.surface[i];
			pm.surface[i] = nullptr;
			if (!s)
				continue;
			if (i < cnt)
			{
				if (!vrl_surface_ok(sc->desc, IOSurfaceGetWidth(s), IOSurfaceGetHeight(s),
				                    IOSurfaceGetBytesPerElement(s)))
				{
					fprintf(stderr, "vrhost: swapchain %u image %u does not match its description\n", sc_id, i);
					CFRelease(s);
					s = nullptr;
				}
				sc->surface[i] = s;
			}
			else
			{
				CFRelease(s);
			}
		}
		return true;
	}

	bool drain_mach(uint32_t want_sc_id, Swapchain * sc)
	{
		if (want_sc_id && sc && take_pending_mach(want_sc_id, sc))
			return true;
		union
		{
			vrl_mach_swapchain_rcv sc;
			vrl_mach_event_rcv ev;
			struct
			{
				mach_msg_header_t header;
				uint8_t body[1024];
			} raw;
		} m{};
		bool found_sc = (want_sc_id == 0);
		int tries = want_sc_id ? 16 : 32;
		while (tries-- > 0)
		{
			memset(&m, 0, sizeof m);
			mach_msg_timeout_t to = (want_sc_id && !found_sc) ? 2000 : 0;
			kern_return_t kr = mach_msg(&m.raw.header, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, sizeof m, port, to, MACH_PORT_NULL);
			if (kr != KERN_SUCCESS)
				return found_sc;
			const bool is_complex = (m.raw.header.msgh_bits & MACH_MSGH_BITS_COMPLEX) != 0;
			if (!is_complex)
				continue;
			if (m.raw.header.msgh_id == VRL_MACH_EVENT_ID)
			{
				if (m.raw.header.msgh_size < sizeof(vrl_mach_event) || m.ev.msg.body.msgh_descriptor_count != 1)
					continue;
				import_event(m.ev.msg.event_id, m.ev.msg.port.name);
				continue;
			}
			if (m.raw.header.msgh_id == VRL_MACH_SWAPCHAIN_ID)
			{
				if (m.raw.header.msgh_size < sizeof(vrl_mach_swapchain))
					continue;
				uint32_t dcount = m.sc.msg.body.msgh_descriptor_count;
				if (dcount > VRL_MAX_IMAGES)
					dcount = VRL_MAX_IMAGES;
				uint32_t img_count = std::min<uint32_t>(m.sc.msg.image_count, dcount);
				bool match = want_sc_id && sc && m.sc.msg.swapchain_id == want_sc_id &&
				             img_count == sc->desc.image_count;
				PendingMachSwapchain pm;
				pm.image_count = img_count;
				pm.seq = ++seq;
				for (uint32_t i = 0; i < dcount; i++)
				{
					mach_port_t sp = m.sc.msg.ports[i].name;
					if (sp == MACH_PORT_NULL)
						continue;
					if (i < img_count && (!match || i < sc->desc.image_count))
					{
						IOSurfaceRef s = IOSurfaceLookupFromMachPort(sp);
						if (match)
						{
							if (s && !vrl_surface_ok(sc->desc, IOSurfaceGetWidth(s), IOSurfaceGetHeight(s),
							                         IOSurfaceGetBytesPerElement(s)))
							{
								fprintf(stderr, "vrhost: swapchain %u image %u does not match its description\n", want_sc_id, i);
								CFRelease(s);
								s = nullptr;
							}
							sc->surface[i] = s;
						}
						else
						{
							pm.surface[i] = s;
						}
					}
					mach_port_deallocate(mach_task_self(), sp);
				}
				if (match)
					return true;
				if (m.sc.msg.swapchain_id != 0 && img_count > 0)
				{
					const uint64_t key = pending_mach_key(m.sc.msg.swapchain_id, img_count);
					if (pending_mach.size() >= kMaxPendingMach && !pending_mach.contains(key))
					{
						auto oldest = pending_mach.begin();
						for (auto it = pending_mach.begin(); it != pending_mach.end(); ++it)
							if (it->second.seq < oldest->second.seq)
								oldest = it;
						pending_mach.erase(oldest);
					}
					pending_mach[key] = std::move(pm);
				}
			}
		}
		return found_sc;
	}

	void evict_excess_chains()
	{
		if (chains.size() <= kMaxSwapchains)
			return;
		std::vector<IOSurfaceID> dropped;
		while (chains.size() > kMaxSwapchains)
		{
			auto oldest = chains.begin();
			for (auto it = chains.begin(); it != chains.end(); ++it)
				if (it->second->last_used < oldest->second->last_used)
					oldest = it;
			for (auto s: oldest->second->surface)
				if (s)
				{
					IOSurfaceID sid = IOSurfaceGetID(s);
					if (sid)
						dropped.push_back(sid);
				}
			chains.erase(oldest);
		}
		if (!dropped.empty() && on_drop_surfaces)
			on_drop_surfaces(dropped);
	}

	uint32_t host_caps() const
	{
		return VRL_CAP_DIRECT_IOSURFACE | (can_import_event ? VRL_CAP_SHARED_EVENT : 0u);
	}

	bool try_send_dgram_locked(const void * msg, size_t size, int * err_out = nullptr)
	{
		ssize_t n;
		int err = 0;
		do
			n = ::send(fd, msg, size, MSG_DONTWAIT);
		while (n < 0 && errno == EINTR);
		if (n < 0)
		{
			err = errno;
			if (err == EPIPE || err == ENOTCONN || err == ECONNRESET)
			{
				closed = true;
				pending_state.reset();
				pending_releases.clear();
			}
		}
		if (err_out)
			*err_out = err;
		return n == ssize_t(size);
	}

	void log_queue_throttled_locked(const char * what, size_t pending_count)
	{
		int64_t now = now_ns();
		if (last_queue_log_ns == 0 || now - last_queue_log_ns >= 1'000'000'000ll)
		{
			last_queue_log_ns = now;
			fprintf(stderr, "vrhost: %s queued (pending %zu, total queued %llu, dropped %llu)\n", what, pending_count,
			        (unsigned long long)release_queued.load(std::memory_order_relaxed),
			        (unsigned long long)release_dropped.load(std::memory_order_relaxed));
		}
	}

	void clear_pending_locked()
	{
		pending_state.reset();
		pending_releases.clear();
	}

	bool flush_pending_sends_locked()
	{
		if (closed)
		{
			clear_pending_locked();
			return false;
		}
		while (!pending_releases.empty())
		{
			int err = 0;
			const vrl_release & r = pending_releases.front();
			if (try_send_dgram_locked(&r, sizeof r, &err))
			{
				pending_releases.pop_front();
			}
			else if (err == EAGAIN || err == EWOULDBLOCK || err == ENOBUFS)
			{
				return false;
			}
			else
			{
				if (closed)
					clear_pending_locked();
				else
					pending_releases.pop_front();
				return false;
			}
		}
		if (pending_state)
		{
			int err = 0;
			if (try_send_dgram_locked(&*pending_state, sizeof *pending_state, &err))
			{
				pending_state.reset();
			}
			else if (err == EAGAIN || err == EWOULDBLOCK || err == ENOBUFS)
			{
				return false;
			}
			else
			{
				pending_state.reset();
				return false;
			}
		}
		return true;
	}

	void queue_release_locked(const vrl_release & r)
	{
		if (pending_releases.size() < kMaxPendingReleases)
		{
			pending_releases.push_back(r);
			release_queued.fetch_add(1, std::memory_order_relaxed);
			log_queue_throttled_locked("VRL_RELEASE", pending_releases.size());
		}
		else
		{
			release_dropped.fetch_add(1, std::memory_order_relaxed);
			log_queue_throttled_locked("VRL_RELEASE_OVERFLOW", pending_releases.size());
		}
	}

	void send_hello()
	{
		struct vrl_hello hello = {{VRL_HELLO, sizeof hello}, VRL_VERSION, uint32_t(getpid()), host_caps(), 0};
		std::lock_guard<std::mutex> lock(send_mutex);
		flush_pending_sends_locked();
		try_send_dgram_locked(&hello, sizeof hello);
	}

	void send_release(uint32_t chain, uint32_t image, uint64_t frame)
	{
		if (!chain)
			return;
		vrl_release r{{VRL_RELEASE, sizeof r}, chain, image, frame, now_ns()};
		std::lock_guard<std::mutex> lock(send_mutex);
		if (closed)
		{
			clear_pending_locked();
			return;
		}
		flush_pending_sends_locked();
		if (closed)
		{
			clear_pending_locked();
			return;
		}
		if (!pending_releases.empty())
		{
			queue_release_locked(r);
			return;
		}
		int err = 0;
		if (try_send_dgram_locked(&r, sizeof r, &err))
			return;
		if (closed)
		{
			clear_pending_locked();
			return;
		}
		if (err == EAGAIN || err == EWOULDBLOCK || err == ENOBUFS)
			queue_release_locked(r);
	}

	void run()
	{
		set_encode_thread_qos();
		union
		{
			vrl_header h;
			vrl_hello hello;
			vrl_swapchain sc;
			vrl_submit sub;
			uint8_t raw[4096];
		} u;
		while (!quit)
		{
			bool has_pending = false;
			{
				std::lock_guard<std::mutex> lock(send_mutex);
				if (pending_state || !pending_releases.empty())
				{
					flush_pending_sends_locked();
					has_pending = pending_state.has_value() || !pending_releases.empty();
				}
			}
			pollfd pf{fd, POLLIN, 0};
			int pr = poll(&pf, 1, has_pending ? 5 : 100);
			if (pr < 0 && errno == EINTR)
				continue;
			if (pr <= 0)
			{
				sockaddr_storage peer;
				socklen_t len = sizeof peer;
				if (getpeername(fd, (sockaddr *)&peer, &len) != 0 && errno == ENOTCONN)
				{
					std::lock_guard<std::mutex> lock(send_mutex);
					closed = true;
					clear_pending_locked();
					return;
				}
				continue;
			}
			ssize_t n;
			do
				n = recv(fd, &u, sizeof u, 0);
			while (n < 0 && errno == EINTR);
			if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
				continue;
			if (n <= 0)
			{
				std::lock_guard<std::mutex> lock(send_mutex);
				closed = true;
				clear_pending_locked();
				return;
			}
			if (n < ssize_t(sizeof u.h) || u.h.size != uint32_t(n))
				continue;
			switch (u.h.type)
			{
				case VRL_HELLO:
					if (n < ssize_t(offsetof(vrl_hello, caps)) || u.hello.version != VRL_VERSION)
					{
						fprintf(stderr, "vrhost: vrlink version %u, expected %u\n", u.hello.version, VRL_VERSION);
						break;
					}
					drain_mach(0, nullptr);
					events.clear();
					send_hello();
					if (other)
						other(&u, size_t(n));
					break;
				case VRL_SWAPCHAIN: {
					if (n != sizeof u.sc || !vrl_swapchain_ok(u.sc))
					{
						fprintf(stderr, "vrhost: invalid swapchain description dropped\n");
						break;
					}
					auto sc = std::make_unique<Swapchain>();
					sc->desc = u.sc;
					sc->last_used = ++seq;
					if (!drain_mach(u.sc.id, sc.get()))
					{
						fprintf(stderr, "vrhost: swapchain %u: no ports\n", u.sc.id);
						break;
					}
					chains[u.sc.id] = std::move(sc);
					evict_excess_chains();
					break;
				}
				case VRL_SUBMIT: {
					if (n != sizeof u.sub)
						break;
					LinkFrame f{};
					f.frame_id = u.sub.frame_id;
					f.display_time = u.sub.display_time;
					f.app_submit_time = u.sub.app_submit_time;
					f.ready_time = u.sub.ready_time;
					f.received_time = now_ns();
					memcpy(f.pose, u.sub.pose, sizeof f.pose);
					bool ok = vrl_poses_ok(u.sub);
					bool fov_ok = vrl_fov_ok(u.sub.fov[0]) && vrl_fov_ok(u.sub.fov[1]);
					for (int e = 0; e < 2; e++)
					{
						const vrl_eye & ve = u.sub.eye[e];
						f.swapchain_id[e] = ve.swapchain;
						f.image_index[e] = ve.image;
						auto it = chains.find(ve.swapchain);
						if (it == chains.end() || ve.image >= it->second->desc.image_count || !it->second->surface[ve.image] ||
						    !vrl_eye_rect_ok(ve, it->second->desc))
						{
							ok = false;
							continue;
						}
						it->second->last_used = ++seq;
						const auto & d = it->second->desc;
						f.eye[e] = EyeSource{it->second->surface[ve.image], d.pixel_format, (d.flags & VRL_SWAPCHAIN_SRGB) != 0,
						                     ve.x, ve.y, ve.w, ve.h, (ve.flags & VRL_EYE_FLIP_Y) != 0};
						f.fov[e] = fov_ok ? EyeFov{u.sub.fov[e][0], u.sub.fov[e][1], u.sub.fov[e][2], u.sub.fov[e][3]} : EyeFov{};
					}
					bool drained_mach = false;
					if (u.sub.wait_event_id && u.sub.wait_value)
					{
						id<MTLSharedEvent> ev = lookup_event(u.sub.wait_event_id);
						if (!ev && !drained_mach)
						{
							drain_mach(0, nullptr);
							drained_mach = true;
							ev = lookup_event(u.sub.wait_event_id);
						}
						if (ev)
						{
							f.wait_event = (__bridge void *)ev;
							f.wait_value = u.sub.wait_value;
						}
					}
					for (int e = 0; e < 2; e++)
					{
						if (u.sub.signal_event_id[e] && u.sub.signal_value[e])
						{
							id<MTLSharedEvent> ev = lookup_event(u.sub.signal_event_id[e]);
							if (!ev && !drained_mach)
							{
								drain_mach(0, nullptr);
								drained_mach = true;
								ev = lookup_event(u.sub.signal_event_id[e]);
							}
							if (ev)
							{
								f.signal_event[e] = (__bridge void *)ev;
								f.signal_value[e] = u.sub.signal_value[e];
							}
						}
					}
					bool handed_off = false;
					if (ok)
					{
						try
						{
							sink(f);
							frames++;
							handed_off = true;
						}
						catch (const std::exception & e)
						{
							fprintf(stderr, "vrhost: frame %llu dropped: %s\n", (unsigned long long)f.frame_id, e.what());
							if (on_sink_error)
								on_sink_error();
						}
						catch (...)
						{
							fprintf(stderr, "vrhost: frame %llu dropped: unknown error\n", (unsigned long long)f.frame_id);
							if (on_sink_error)
								on_sink_error();
						}
					}
					if (!async_release || !handed_off)
					{
						for (int e = 0; e < 2; e++)
							send_release(u.sub.eye[e].swapchain, u.sub.eye[e].image, u.sub.frame_id);
					}
					break;
				}
				default:
					if (other)
						other(&u, size_t(n));
					break;
			}
		}
	}
};

VrLinkServer::VrLinkServer(int link_fd, const std::string & mach_name, Sink sink, MessageHandler other,
                           SinkError on_sink_error, bool async_release, DropSurfaces on_drop_surfaces) :
        p(std::make_unique<impl>())
{
	p->fd = link_fd;
	p->async_release = async_release;
	p->sink = std::move(sink);
	p->other = std::move(other);
	p->on_sink_error = std::move(on_sink_error);
	p->on_drop_surfaces = std::move(on_drop_surfaces);
	p->dev = MTLCreateSystemDefaultDevice();
	p->can_import_event = p->dev && [p->dev respondsToSelector:@selector(newSharedEventWithMachPort:)];
	int on = 1;
	setsockopt(link_fd, SOL_SOCKET, SO_NOSIGPIPE, &on, sizeof on);
	int space = VRL_SOCKET_BUFFER;
	setsockopt(link_fd, SOL_SOCKET, SO_RCVBUF, &space, sizeof space);
	if (mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &p->port) != KERN_SUCCESS)
		throw std::runtime_error("mach port");
	if (mach_port_insert_right(mach_task_self(), p->port, p->port, MACH_MSG_TYPE_MAKE_SEND) != KERN_SUCCESS)
	{
		mach_port_mod_refs(mach_task_self(), p->port, MACH_PORT_RIGHT_RECEIVE, -1);
		p->port = MACH_PORT_NULL;
		throw std::runtime_error("mach port send right");
	}
	if (bootstrap_register2(bootstrap_port, const_cast<char *>(mach_name.c_str()), p->port, 0) != KERN_SUCCESS)
	{
		mach_port_deallocate(mach_task_self(), p->port);
		mach_port_mod_refs(mach_task_self(), p->port, MACH_PORT_RIGHT_RECEIVE, -1);
		p->port = MACH_PORT_NULL;
		throw std::runtime_error("bootstrap_register2 " + mach_name);
	}
	p->send_hello();
	p->thread = std::thread([this] { p->run(); });
}

void VrLinkServer::stop()
{
	if (!p)
		return;
	p->quit = true;
	if (p->thread.joinable())
		p->thread.join();
}

VrLinkServer::~VrLinkServer()
{
	stop();
	{
		std::lock_guard<std::mutex> lock(p->send_mutex);
		p->flush_pending_sends_locked();
	}
	close(p->fd);
	p->events.clear();
	p->pending_mach.clear();
	p->chains.clear();
	if (p->port)
	{
		mach_port_deallocate(mach_task_self(), p->port);
		mach_port_mod_refs(mach_task_self(), p->port, MACH_PORT_RIGHT_RECEIVE, -1);
	}
}

bool VrLinkServer::send(const void * msg, size_t size)
{
	std::lock_guard<std::mutex> lock(p->send_mutex);
	if (p->closed)
	{
		p->clear_pending_locked();
		return false;
	}
	p->flush_pending_sends_locked();
	if (p->closed)
	{
		p->clear_pending_locked();
		return false;
	}
	const bool is_state = size == sizeof(vrl_state) &&
	                      static_cast<const vrl_header *>(msg)->type == VRL_STATE;
	if (is_state && (p->pending_state || !p->pending_releases.empty()))
	{
		p->pending_state = *static_cast<const vrl_state *>(msg);
		p->log_queue_throttled_locked("VRL_STATE", p->pending_releases.size() + 1);
		return false;
	}
	int err = 0;
	if (p->try_send_dgram_locked(msg, size, &err))
		return true;
	if (p->closed)
	{
		p->clear_pending_locked();
		return false;
	}
	if (is_state && (err == EAGAIN || err == EWOULDBLOCK || err == ENOBUFS))
	{
		p->pending_state = *static_cast<const vrl_state *>(msg);
		p->log_queue_throttled_locked("VRL_STATE", p->pending_releases.size() + 1);
	}
	return false;
}

void VrLinkServer::release(uint32_t chain, uint32_t image, uint64_t frame)
{
	p->send_release(chain, image, frame);
}

uint64_t VrLinkServer::frames() const
{
	return p->frames;
}

bool VrLinkServer::peer_closed() const
{
	return p->closed;
}

uint64_t VrLinkServer::release_queued() const
{
	return p->release_queued.load(std::memory_order_relaxed);
}

uint64_t VrLinkServer::release_dropped() const
{
	return p->release_dropped.load(std::memory_order_relaxed);
}

size_t VrLinkServer::pending_sends() const
{
	std::lock_guard<std::mutex> lock(p->send_mutex);
	return p->pending_releases.size() + (p->pending_state ? 1u : 0u);
}

int VrLinkServer::accept_one(const std::string & path, int timeout_ms)
{
	int ls = socket(AF_UNIX, SOCK_STREAM, 0);
	sockaddr_un a{};
	a.sun_family = AF_UNIX;
	snprintf(a.sun_path, sizeof a.sun_path, "%s", path.c_str());
	unlink(path.c_str());
	if (ls < 0 || bind(ls, (sockaddr *)&a, sizeof a) < 0 || listen(ls, 1) < 0)
	{
		if (ls >= 0)
			close(ls);
		return -1;
	}
	pollfd pf{ls, POLLIN, 0};
	int cs = poll(&pf, 1, timeout_ms) == 1 ? accept(ls, nullptr, nullptr) : -1;
	close(ls);
	unlink(path.c_str());
	if (cs < 0)
		return -1;
	int sv[2];
	if (socketpair(AF_UNIX, SOCK_DGRAM, 0, sv) < 0)
	{
		close(cs);
		return -1;
	}
	char byte = 0;
	iovec iov{&byte, 1};
	union
	{
		cmsghdr h;
		char buf[CMSG_SPACE(sizeof(int))];
	} c{};
	msghdr m{};
	m.msg_iov = &iov;
	m.msg_iovlen = 1;
	m.msg_control = c.buf;
	m.msg_controllen = sizeof c.buf;
	cmsghdr * ch = CMSG_FIRSTHDR(&m);
	ch->cmsg_level = SOL_SOCKET;
	ch->cmsg_type = SCM_RIGHTS;
	ch->cmsg_len = CMSG_LEN(sizeof(int));
	memcpy(CMSG_DATA(ch), &sv[1], sizeof(int));
	bool ok = sendmsg(cs, &m, 0) == 1;
	close(sv[1]);
	close(cs);
	if (!ok)
	{
		close(sv[0]);
		return -1;
	}
	return sv[0];
}

CompositorBridge::CompositorBridge(uint32_t out_w, uint32_t out_h, EyeEncoderSink & encoder, CompositorOptions opt) :
        compositor(out_w, out_h, opt), encoder(encoder)
{
}

CompositorBridge::~CompositorBridge()
{
	compositor.wait_idle();
}

CompositorBridge::InflightSubmit * CompositorBridge::acquire_submit()
{
	std::unique_lock l(submit_mutex);
	submit_cv.wait(l, [&] { return submit_in_use != 0xFF; });
	int slot = __builtin_ctz(uint8_t(~submit_in_use));
	submit_in_use |= uint8_t(1u << slot);
	InflightSubmit * s = &submit_pool[size_t(slot)];
	s->bridge = this;
	s->slot = slot;
	return s;
}

void CompositorBridge::release_submit(InflightSubmit * s)
{
	{
		std::lock_guard l(submit_mutex);
		if (s->slot >= 0)
			submit_in_use &= uint8_t(~(1u << s->slot));
		s->slot = -1;
	}
	submit_cv.notify_one();
}

void CompositorBridge::on_compose_done(void * ctx, bool ok, int64_t gpu_ns)
{
	auto * s = static_cast<InflightSubmit *>(ctx);
	CompositorBridge * self = s->bridge;
	int64_t t1 = now_ns();
	if (!s->frame.ready_time)
		s->frame.ready_time = std::max<int64_t>(s->frame.app_submit_time, t1 - std::max<int64_t>(gpu_ns, 0));
	bool sup = false;
	if (ok)
		sup = self->encoder.encode_frame(s->out, s->frame, s->params.data());
	int64_t t2 = now_ns();
	{
		std::lock_guard tl(self->timing_mutex);
		self->timing = {t1 - s->t0, gpu_ns, t2 - t1};
	}
	for (auto & b: s->out)
	{
		if (b)
		{
			CVPixelBufferRelease(b);
			b = nullptr;
		}
	}
	s->params[0].reset();
	s->params[1].reset();
	auto done_std = std::move(s->on_done_std);
	auto done_fn = s->on_done_fn;
	void * done_ctx = s->on_done_ctx;
	LinkFrame frame_copy = s->frame;
	s->on_done_fn = nullptr;
	s->on_done_ctx = nullptr;
	s->bridge = nullptr;
	self->release_submit(s);
	if (done_fn)
		done_fn(done_ctx, frame_copy, ok, gpu_ns, sup);
	else if (done_std)
		done_std(ok, gpu_ns, sup);
}

void CompositorBridge::eye_offsets(const LinkFrame & f, float eye_x[2])
{
	float d2 = 0;
	for (int i = 4; i < 7; i++)
		d2 += (f.pose[1][i] - f.pose[0][i]) * (f.pose[1][i] - f.pose[0][i]);
	float half = float(std::lround(std::sqrt(d2) * 5e3f)) * 1e-4f;
	eye_x[0] = -half;
	eye_x[1] = half;
}

void CompositorBridge::submit_async(const LinkFrame & f, std::function<void(bool ok, int64_t gpu_ns, bool superseded)> on_done)
{
	submit_async_impl(f, std::move(on_done), nullptr, nullptr);
}

void CompositorBridge::submit_async(const LinkFrame & f, AsyncDoneFn on_done, void * ctx)
{
	submit_async_impl(f, {}, on_done, ctx);
}

void CompositorBridge::submit_async_impl(const LinkFrame & f,
                                         std::function<void(bool ok, int64_t gpu_ns, bool superseded)> on_done_std,
                                         AsyncDoneFn on_done_fn, void * on_done_ctx)
{
	const bool sbs = encoder.is_sbs();
	CVPixelBufferRef out[2] = {encoder.acquire(0), sbs ? nullptr : encoder.acquire(1)};
	if (!out[0] || (!sbs && !out[1]))
	{
		for (auto b: out)
			if (b)
				CVPixelBufferRelease(b);
		if (on_done_fn)
			on_done_fn(on_done_ctx, f, false, 0, false);
		else if (on_done_std)
			on_done_std(false, 0, false);
		return;
	}
	InflightSubmit * s = acquire_submit();
	s->out[0] = out[0];
	s->out[1] = out[1];
	s->params[0].reset();
	s->params[1].reset();
	s->frame = f;
	for (auto & e: s->frame.eye)
		e.surface = nullptr;
	float eye_x[2];
	eye_offsets(f, eye_x);
	EyeCompositor::ComposeFence fence{
		f.wait_event,
		f.wait_value,
		{f.signal_event[0], f.signal_event[1]},
		{f.signal_value[0], f.signal_value[1]},
	};
	s->t0 = now_ns();
	s->on_done_std = std::move(on_done_std);
	s->on_done_fn = on_done_fn;
	s->on_done_ctx = on_done_ctx;
	compositor.compose_async(f.eye, f.fov, eye_x, s->out, s->params.data(), fence, &CompositorBridge::on_compose_done, s);
}

void CompositorBridge::operator()(const LinkFrame & f)
{
	const bool sbs = encoder.is_sbs();
	CVPixelBufferRef out[2] = {encoder.acquire(0), sbs ? nullptr : encoder.acquire(1)};
	FoveationParams params[2];
	float eye_x[2];
	eye_offsets(f, eye_x);
	int64_t t0 = now_ns();
	bool ok = out[0] && (sbs || out[1]) && compositor.compose(f.eye, f.fov, eye_x, out, params);
	int64_t t1 = now_ns();
	if (ok)
		encoder.encode_frame(out, f, params);
	int64_t t2 = now_ns();
	{
		std::lock_guard tl(timing_mutex);
		timing = {t1 - t0, compositor.last_gpu_ns(), t2 - t1};
	}
	for (auto b: out)
		if (b)
			CVPixelBufferRelease(b);
}

CompositorBridge::Timing CompositorBridge::last_timing() const
{
	std::lock_guard tl(timing_mutex);
	return timing;
}
} // namespace vrhost
