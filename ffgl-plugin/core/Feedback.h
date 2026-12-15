// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace trigit
{
/// Receives Resolume OSC column feedback on loopback. Used on the engine thread.
class Feedback
{
public:
	Feedback();
	~Feedback();
	Feedback( const Feedback& ) = delete;
	Feedback& operator=( const Feedback& ) = delete;

	/// Zero closes the receiver. A failed change preserves the current socket.
	bool listen( uint16_t port );
	/// Nonblocking. One column number per press, deduplicated within a datagram.
	std::vector< int > drain();

	/// Snapshot of visible local UDP listeners. Call off the engine thread.
	static std::vector< std::string > diagnose( const std::vector< uint16_t >& ports );

private:
	struct Impl;
	std::unique_ptr< Impl > impl;
};
}
