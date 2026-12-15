// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <cstddef>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>

namespace trigit
{
struct DanteFormat
{
	int channels, channel, bits, sampleRate; // Operator-facing channel is one-based.
	bool valid() const;
};

// Passive native multicast input. The output is an in-memory ArtTimeCode
// representation for host.packet, never retransmitted onto the network.
class Dante
{
public:
	explicit Dante( DanteFormat format );
	~Dante();
	bool listen( const std::string& group, const std::string& localAddress );
	using Frame = std::function< void( const std::string& ) >;
	void poll( double now, const Frame& frame );
	void decode( const uint8_t* data, size_t size, double now, const Frame& frame );

private:
	struct Impl;
	std::unique_ptr< Impl > impl;
};
}
