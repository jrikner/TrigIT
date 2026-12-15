// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <functional>
#include <memory>
#include <string>
#include <nlohmann/json.hpp>

namespace trigit
{
// Owned by the engine thread. All device changes require a disarmed engine.
class ShowTools
{
public:
	ShowTools();
	~ShowTools();
	std::string command( const nlohmann::json& request, bool armed );
	bool locked() const;
	bool recording() const;
	const nlohmann::json& options() const;
	void poll( double now, const std::function< void( const std::string& ) >& feedDante );
	void capture( const std::string& playhead, bool live );
	void enrich( nlohmann::json& status, const nlohmann::json& document );

private:
	struct Impl;
	std::unique_ptr< Impl > impl;
};
}
