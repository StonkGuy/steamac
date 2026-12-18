// SPDX-License-Identifier: GPL-3.0-or-later
#include "vd/vd_accounts.h"

#include <algorithm>
#include <ctime>
#include <fstream>
#include <sstream>
#include <string_view>
#include <sys/stat.h>

namespace vrhost::vd
{
namespace
{
bool is_clean_utf8(std::string_view s)
{
	if (s.empty())
		return false;
	size_t i = 0;
	while (i < s.size())
	{
		uint8_t c = uint8_t(s[i]);
		if (c < 0x20 or c == 0x7f)
			return false;
		if (c < 0x80)
		{
			++i;
			continue;
		}
		size_t need = 0;
		uint32_t cp = 0;
		if ((c & 0xE0) == 0xC0)
		{
			need = 2;
			cp = c & 0x1F;
			if (cp < 0x02)
				return false;
		}
		else if ((c & 0xF0) == 0xE0)
		{
			need = 3;
			cp = c & 0x0F;
		}
		else if ((c & 0xF8) == 0xF0)
		{
			need = 4;
			cp = c & 0x07;
			if (cp > 0x04)
				return false;
		}
		else
			return false;
		if (i + need > s.size())
			return false;
		for (size_t j = 1; j < need; ++j)
		{
			uint8_t cont = uint8_t(s[i + j]);
			if ((cont & 0xC0) != 0x80)
				return false;
			cp = (cp << 6) | (cont & 0x3F);
		}
		if ((need == 3 and cp < 0x800) or (need == 4 and (cp < 0x10000 or cp > 0x10FFFF)) or (cp >= 0xD800 and cp <= 0xDFFF))
			return false;
		i += need;
	}
	return true;
}

bool has_control_or_empty(std::string_view s)
{
	if (s.empty())
		return true;
	for (unsigned char c: s)
		if (c == '\r' or c == '\n' or c == '\t' or c == '\0' or c < 0x20 or c == 0x7f)
			return true;
	return false;
}

void strip_trailing_ws_nul(std::string & s)
{
	while (not s.empty() and
	       (s.back() == '\0' or s.back() == '\r' or s.back() == '\n' or s.back() == ' ' or s.back() == '\t'))
		s.pop_back();
}
} // namespace

AccountStore::AccountStore(std::filesystem::path p) : path(std::move(p)) {}

std::vector<Account> AccountStore::list() const
{
	std::vector<Account> out;
	std::ifstream f(path);
	bool dirty = false;
	for (std::string line; std::getline(f, line);)
	{
		std::istringstream s(line);
		Account a;
		std::string platform, last;
		if (not(std::getline(s, platform, '\t') and std::getline(s, last, '\t') and std::getline(s, a.name) and not a.name.empty()))
		{
			if (not line.empty())
				dirty = true;
			continue;
		}
		try
		{
			size_t p_used = 0, l_used = 0;
			unsigned long plat = std::stoul(platform, &p_used, 10);
			long long ts = std::stoll(last, &l_used, 10);
			if (p_used != platform.size() or l_used != last.size() or plat > 0xFFFFu)
			{
				dirty = true;
				continue;
			}
			a.platform = uint16_t(plat);
			a.last_connection = int64_t(ts);
		}
		catch (...)
		{
			dirty = true;
			continue;
		}
		if (a.platform == 0 and a.name.size() >= 260 and uint8_t(a.name[0]) == 1)
		{
			uint16_t migrated_plat = uint8_t(a.name[259]);
			std::string migrated_name = a.name.substr(260);
			strip_trailing_ws_nul(migrated_name);
			dirty = true;
			if (not is_clean_utf8(migrated_name))
				continue;
			a.platform = migrated_plat;
			a.name = std::move(migrated_name);
		}
		else if (not is_clean_utf8(a.name))
		{
			dirty = true;
			continue;
		}
		std::erase_if(out, [&](const Account & existing) {
			return existing.platform == a.platform and existing.name == a.name;
		});
		out.push_back(std::move(a));
	}
	if (dirty)
	{
		try
		{
			save(out);
		}
		catch (...)
		{
		}
	}
	return out;
}

bool AccountStore::allowed(uint16_t platform, const std::string & name) const
{
	for (auto & a: list())
		if (a.platform == platform and a.name == name)
			return true;
	return false;
}

void AccountStore::allow(uint16_t platform, const std::string & name)
{
	if (has_control_or_empty(name))
		return;
	auto all = list();
	std::erase_if(all, [&](const Account & a) { return a.platform == platform and a.name == name; });
	all.push_back({platform, name, int64_t(time(nullptr))});
	save(all);
}

int AccountStore::remove(const std::string & name)
{
	auto all = list();
	auto n = std::erase_if(all, [&](const Account & a) { return name.empty() or a.name == name; });
	save(all);
	return int(n);
}

void AccountStore::save(const std::vector<Account> & all) const
{
	if (path.has_parent_path())
		std::filesystem::create_directories(path.parent_path());
	auto tmp = path;
	tmp += ".new";
	{
		std::ofstream f(tmp, std::ios::trunc);
		chmod(tmp.c_str(), 0600);
		for (auto & a: all)
			f << a.platform << '\t' << a.last_connection << '\t' << a.name << '\n';
	}
	std::filesystem::rename(tmp, path);
}
} // namespace vrhost::vd
