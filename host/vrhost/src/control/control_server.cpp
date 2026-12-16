// SPDX-License-Identifier: GPL-3.0-or-later
#include "control/control_server.h"

#include "session/clock.h"
#include "session/frames_in_flight.h"
#include "session/session_control.h"
#include "wivrn/known_keys.h"
#include "wivrn/wivrn_session.h"

#include <cerrno>
#include <cinttypes>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <limits>
#include <poll.h>
#include <stdexcept>
#include <string_view>
#include <sys/socket.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

namespace vrhost
{
namespace
{
bool parse_uint64(std::string_view sv, uint64_t & out)
{
	if (sv.empty())
		return false;
	uint64_t v = 0;
	for (unsigned char c: sv)
	{
		if (c < '0' or c > '9')
			return false;
		uint64_t d = c - '0';
		if (v > (std::numeric_limits<uint64_t>::max() - d) / 10)
			return false;
		v = v * 10 + d;
	}
	out = v;
	return true;
}

bool parse_positive_decimal(std::string_view sv, float & out)
{
	if (sv.empty())
		return false;
	bool saw_dot = false, saw_digit_after_dot = false;
	for (size_t i = 0; i < sv.size(); ++i)
	{
		unsigned char c = sv[i];
		if (c >= '0' and c <= '9')
		{
			if (saw_dot)
				saw_digit_after_dot = true;
		}
		else if (c == '.' and not saw_dot and i > 0)
			saw_dot = true;
		else
			return false;
	}
	if (saw_dot and not saw_digit_after_dot)
		return false;
	std::string tmp(sv);
	errno = 0;
	char * end = nullptr;
	float v = std::strtof(tmp.c_str(), &end);
	if (errno == ERANGE or end != tmp.c_str() + tmp.size() or not std::isfinite(v) or not(v > 0.f))
		return false;
	out = v;
	return true;
}

double finite_or(double v, double fallback = 0.0)
{
	return std::isfinite(v) ? v : fallback;
}

__attribute__((format(printf, 2, 3))) void append_fmt(std::string & out, const char * fmt, ...)
{
	va_list ap, ap2;
	va_start(ap, fmt);
	va_copy(ap2, ap);
	char buf[512];
	int n = std::vsnprintf(buf, sizeof buf, fmt, ap);
	va_end(ap);
	if (n >= 0 and size_t(n) < sizeof buf)
		out.append(buf, size_t(n));
	else if (n > 0)
	{
		std::string big(size_t(n) + 1, '\0');
		std::vsnprintf(big.data(), big.size(), fmt, ap2);
		out.append(big.data(), size_t(n));
	}
	va_end(ap2);
}
} // namespace
std::string ControlServer::json_string(const std::string & s)
{
	std::string out = "\"";
	for (size_t i = 0; i < s.size();)
	{
		unsigned char c = static_cast<unsigned char>(s[i]);
		if (c == '"' or c == '\\')
		{
			out += '\\';
			out += char(c);
			++i;
		}
		else if (c < 0x20 or c == 0x7f)
		{
			char b[8];
			snprintf(b, sizeof b, "\\u%04x", c);
			out += b;
			++i;
		}
		else if (c < 0x80)
		{
			out += char(c);
			++i;
		}
		else
		{
			auto is_cont = [](unsigned char b) { return (b & 0xc0) == 0x80; };
			size_t seq_len = 0;
			uint32_t cp = 0;
			if ((c & 0xe0) == 0xc0 and i + 1 < s.size() and is_cont(static_cast<unsigned char>(s[i + 1])))
			{
				seq_len = 2;
				cp = ((c & 0x1f) << 6) | (static_cast<unsigned char>(s[i + 1]) & 0x3f);
				if (cp < 0x80)
					seq_len = 0;
			}
			else if ((c & 0xf0) == 0xe0 and i + 2 < s.size() and
			         is_cont(static_cast<unsigned char>(s[i + 1])) and
			         is_cont(static_cast<unsigned char>(s[i + 2])))
			{
				seq_len = 3;
				cp = ((c & 0x0f) << 12) | ((static_cast<unsigned char>(s[i + 1]) & 0x3f) << 6) |
				     (static_cast<unsigned char>(s[i + 2]) & 0x3f);
				if (cp < 0x800 or (cp >= 0xd800 and cp <= 0xdfff))
					seq_len = 0;
			}
			else if ((c & 0xf8) == 0xf0 and i + 3 < s.size() and
			         is_cont(static_cast<unsigned char>(s[i + 1])) and
			         is_cont(static_cast<unsigned char>(s[i + 2])) and
			         is_cont(static_cast<unsigned char>(s[i + 3])))
			{
				seq_len = 4;
				cp = ((c & 0x07) << 18) | ((static_cast<unsigned char>(s[i + 1]) & 0x3f) << 12) |
				     ((static_cast<unsigned char>(s[i + 2]) & 0x3f) << 6) |
				     (static_cast<unsigned char>(s[i + 3]) & 0x3f);
				if (cp < 0x10000 or cp > 0x10ffff)
					seq_len = 0;
			}
			if (seq_len > 0)
			{
				out.append(s, i, seq_len);
				i += seq_len;
			}
			else
			{
				out += "\\ufffd";
				++i;
			}
		}
	}
	return out + "\"";
}

ControlServer::ControlServer(std::string path_, SessionControl & c, Hooks h) :
        path(std::move(path_)), control(c), hooks(std::move(h))
{
	sockaddr_un a{};
	a.sun_family = AF_UNIX;
	if (path.size() >= sizeof a.sun_path)
		throw std::runtime_error("control socket path too long: " + path);
	fd = socket(AF_UNIX, SOCK_STREAM, 0);
	if (fd < 0)
		throw std::runtime_error(std::string("control socket: ") + strerror(errno));
	std::string tmp_path = path + ".tmp." + std::to_string(getpid());
	bool use_tmp = tmp_path.size() < sizeof a.sun_path;
	const std::string & bind_path = use_tmp ? tmp_path : path;
	strcpy(a.sun_path, bind_path.c_str());
	unlink(bind_path.c_str()); // a stale socket of an earlier host (one host per user at a time)
	int rc = bind(fd, (sockaddr *)&a, sizeof a);
	if (rc == 0)
		rc = chmod(bind_path.c_str(), 0600);
	if (rc == 0)
		rc = listen(fd, 4);
	if (rc == 0 && use_tmp)
		rc = rename(tmp_path.c_str(), path.c_str());
	if (rc != 0)
	{
		int e = errno;
		if (use_tmp)
			unlink(tmp_path.c_str());
		close(fd);
		throw std::runtime_error("control socket " + path + ": " + strerror(e));
	}
	thread = std::thread([this] { loop(); });
}

ControlServer::~ControlServer()
{
	quit = true;
	if (thread.joinable())
		thread.join();
	close(fd);
	unlink(path.c_str());
}

void ControlServer::loop()
{
	while (not quit)
	{
		pollfd p{fd, POLLIN, 0};
		if (poll(&p, 1, 200) != 1)
			continue;
		int c = accept(fd, nullptr, nullptr);
		if (c < 0)
			continue;
		timeval tv{1, 0};
		setsockopt(c, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
		setsockopt(c, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
		int one = 1;
		setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
		fcntl(c, F_SETFL, fcntl(c, F_GETFL, 0) | O_NONBLOCK);
		ns deadline = now_ns() + 2'000'000'000;
		std::string req;
		char buf[256];
		bool too_long = false;
		while (not quit and req.find('\n') == std::string::npos and now_ns() < deadline)
		{
			if (req.size() > max_request_bytes)
			{
				too_long = true;
				break;
			}
			pollfd cp{c, POLLIN, 0};
			int pr = poll(&cp, 1, 100);
			if (pr < 0 and errno == EINTR)
				continue;
			if (pr <= 0)
				continue;
			size_t want = std::min(sizeof buf, max_request_bytes + 1 - req.size());
			ssize_t n = recv(c, buf, want, MSG_DONTWAIT);
			if (n < 0 and (errno == EINTR or errno == EAGAIN or errno == EWOULDBLOCK))
				continue;
			if (n <= 0)
				break;
			req.append(buf, size_t(n));
		}
		if (quit)
		{
			close(c);
			break;
		}
		if (auto nl = req.find('\n'); nl != std::string::npos)
		{
			if (nl > max_request_bytes)
				too_long = true;
			else
				req.resize(nl);
		}
		else if (req.size() > max_request_bytes)
		{
			too_long = true;
		}
		std::string rep = (too_long ? "{\"v\":" + std::to_string(protocol_version) + ",\"error\":\"request too long\"}" : handle(req)) + "\n";
		deadline = now_ns() + 2'000'000'000;
		size_t sent = 0;
		while (not quit and sent < rep.size() and now_ns() < deadline)
		{
			pollfd cp{c, POLLOUT, 0};
			int pr = poll(&cp, 1, 100);
			if (pr < 0 and errno == EINTR)
				continue;
			if (pr <= 0)
				continue;
			ssize_t n = send(c, rep.data() + sent, rep.size() - sent, MSG_DONTWAIT);
			if (n < 0 and (errno == EINTR or errno == EAGAIN or errno == EWOULDBLOCK))
				continue;
			if (n <= 0)
				break;
			sent += size_t(n);
		}
		close(c);
	}
}

std::string ControlServer::handle(const std::string & req)
{
	auto error = [](const std::string & what) {
		return "{\"v\":" + std::to_string(protocol_version) + ",\"error\":" + json_string(what) + "}";
	};
	if (req.size() > max_request_bytes)
		return error("request too long");
	if (req.find('\0') != std::string::npos)
		return error("invalid request");
	if (req == "status")
		return status();
	if (req == "headsets")
		return headsets();
	if (req == "pair on" or req == "pair off")
	{
		bool on = req == "pair on";
		if (not control.set_pairing(on))
			return error(control.protocol() == "wivrn" ? "encryption is disabled: no pairing" : "pairing not available");
		if (hooks.pin_changed)
			hooks.pin_changed(control.pin());
		return status();
	}
	if (req.starts_with("frames-in-flight "))
	{
		std::string_view arg(req.data() + 17, req.size() - 17);
		uint64_t v = 0;
		uint32_t n = 0;
		if (arg == "auto")
			n = FramesInFlight::adaptive;
		else if (parse_uint64(arg, v) and v <= 8)
			n = uint32_t(v);
		else
			return error("frames-in-flight: 0 (off) to 8, or auto");
		if (not hooks.set_frames_in_flight or not hooks.set_frames_in_flight(n))
			return error("frames-in-flight: no game link");
		return status();
	}
	if (req.starts_with("bitrate "))
	{
		// total Mbit/s, the range Settings > VR offers
		std::string_view arg(req.data() + 8, req.size() - 8);
		uint64_t mbps = 0;
		if (not parse_uint64(arg, mbps) or mbps < 1 or mbps > 400)
			return error("bitrate: Mbit/s, 1 to 400");
		if (not control.set_bitrate(uint32_t(mbps) * 1'000'000u))
			return error("bitrate: not supported by this adapter");
		return status();
	}
	if (req.starts_with("refresh "))
	{
		std::string_view arg(req.data() + 8, req.size() - 8);
		float hz = 0;
		if (not parse_positive_decimal(arg, hz))
			return error("refresh: rate in Hz");
		if (not control.request_refresh_rate(hz))
			return error("refresh: no headset connected, or it does not offer this rate");
		return status();
	}
	if (req == "apps" or req.starts_with("apps "))
	{
		// installed VR apps from the guest (launcher relay): Steam app ids, space separated
		std::vector<uint64_t> ids;
		for (size_t i = 4; i < req.size();)
		{
			if (req[i] == ' ')
			{
				i++;
				continue;
			}
			size_t j = req.find(' ', i);
			if (j == std::string::npos)
				j = req.size();
			uint64_t v = 0;
			if (not parse_uint64(std::string_view(req.data() + i, j - i), v) or v == 0)
				return error("apps: Steam app ids");
			ids.push_back(v);
			i = j;
		}
		if (not control.set_installed_apps(ids))
			return error("apps: not supported by this adapter");
		return status();
	}
	if (req == "unpair-all" or req.starts_with("unpair "))
	{
		std::string name = req == "unpair-all" ? "" : req.substr(7);
		if (req != "unpair-all" and name.empty())
			return error("unpair: no name");
		control.unpair(name);
		return headsets();
	}
	return error("unknown request");
}

std::string ControlServer::headsets()
{
	std::string out = "{\"v\":" + std::to_string(protocol_version) + ",\"headsets\":[";
	bool first = true;
	for (auto & k: control.paired())
	{
		out += first ? "" : ",";
		first = false;
		out += "{\"name\":" + json_string(k.name) + ",\"last_connection\":" + std::to_string(k.last_connection) + "}";
	}
	return out + "]}";
}

std::string ControlServer::status()
{
	auto c = control.counters();
	ns now = now_ns();
	uint64_t bytes = c.bytes_sent;
	double mbps = 0;
	{
		std::lock_guard lock(rate_mutex);
		if (last_sample_ns and now - last_sample_ns > 100'000'000)
			last_mbps = bytes >= last_bytes ? (bytes - last_bytes) * 8.0 / ((now - last_sample_ns) / 1e9) / 1e6 : 0.0;
		if (not last_sample_ns or now - last_sample_ns > 100'000'000)
		{
			last_sample_ns = now;
			last_bytes = bytes;
		}
		mbps = finite_or(last_mbps);
	}
	VrSession & session = control.session();
	auto info = session.connected() ? session.headset() : std::nullopt;
	const char * state = info ? "connected" : control.pairing_state() == SessionControl::PairingState::pairing ? "pairing" : "waiting";
	std::string out = "{\"v\":" + std::to_string(protocol_version) + ",\"state\":\"" + state + "\"";
	out += ",\"adapter\":" + json_string(control.protocol());
	for (auto & p: control.params())
	{
		out += "," + json_string(p.key) + ":";
		if (auto i = std::get_if<int64_t>(&p.value))
			out += std::to_string(*i);
		else
			out += json_string(std::get<std::string>(p.value));
	}
	if (info)
	{
		std::string rates;
		for (float r: info->refresh_rates)
		{
			if (not std::isfinite(r))
				continue;
			append_fmt(rates, "%s%.0f", rates.empty() ? "" : ",", r);
		}
		float current = control.refresh_rate();
		double shown_hz = current > 0 and std::isfinite(current) ? current : finite_or(info->preferred_refresh_rate);
		out += ",\"headset\":{\"name\":" + json_string(info->name);
		append_fmt(out,
		           ",\"eye_width\":%u,\"eye_height\":%u,\"render_width\":%u,\"render_height\":%u,"
		           "\"refresh_hz\":%.1f,\"refresh_rates\":[",
		           info->eye_width, info->eye_height, info->render_eye_width, info->render_eye_height, shown_hz);
		out += rates + "],\"codec\":" + json_string(control.codec_name());
		if (auto b = control.battery())
			append_fmt(out, ",\"battery\":{\"charge\":%.2f,\"charging\":%s}",
			           finite_or(b->charge), b->charging ? "true" : "false");
		out += "}";
	}
	else
		out += ",\"headset\":null";
	if (auto r = control.pairing_request())
		out += ",\"pairing_request\":{\"name\":" + json_string(r->name) + ",\"at\":" + std::to_string(r->at) +
		       ",\"refused\":" + (r->refused ? "true" : "false") + "}";
	else
		out += ",\"pairing_request\":null";
	auto app = control.app_request();
	out += ",\"app_request\":{\"id\":" + json_string(app.id) + ",\"seq\":" + std::to_string(app.seq) + "}";
	double pipeline = hooks.pipeline_latency_ms ? hooks.pipeline_latency_ms() : 0;
	append_fmt(out,
	           ",\"stream\":{\"frames\":%" PRIu64 ",\"bitrate_mbps\":%.1f,\"target_mbps\":%.1f,\"encode_ms\":%.2f,"
	           "\"decode_ms\":%.2f,\"pipeline_ms\":%.2f",
	           c.frames_sent, mbps, control.bitrate_bps() / 1e6, finite_or(c.last_encode_ns / 1e6),
	           finite_or(c.last_decode_ns / 1e6), finite_or(pipeline));
	if (hooks.stream_json)
		out += hooks.stream_json();
	append_fmt(out, ",\"idr_requests\":%" PRIu64 "}", c.idr_requests);
	return out + "}";
}
} // namespace vrhost
