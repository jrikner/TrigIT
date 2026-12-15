// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <cstdint>
#include <memory>
#include <string>

namespace trigit
{
class Core;

/// Hosts the embedded UI on loopback. A separate, authenticated listener
/// exists only while a local operator explicitly enables LAN access.
class Dashboard
{
public:
	/// Use port 0 for an ephemeral port in tests.
	explicit Dashboard( std::shared_ptr< Core > core, uint16_t port = 7318, std::string host = "FFGL" );
	~Dashboard();
	Dashboard( const Dashboard& ) = delete;
	Dashboard& operator=( const Dashboard& ) = delete;

	/// Zero if unavailable. The show engine can continue without the UI.
	uint16_t port() const;

private:
	struct Impl;
	std::unique_ptr< Impl > impl;
};
}
