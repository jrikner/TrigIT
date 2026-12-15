// SPDX-License-Identifier: GPL-3.0-or-later
#include "ShowTools.h"
#include "Dante.h"
#include "Feedback.h"
#include <algorithm>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <thread>
#include <vector>
#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#endif

namespace trigit
{
namespace
{
using JSON = nlohmann::json;

bool ipv4( const std::string& value, bool group )
{
	in_addr address{};
	return value.find( '\0' ) == std::string::npos && inet_pton( AF_INET, value.c_str(), &address ) == 1 &&
	       ( group ? ntohl( address.s_addr ) >> 16 == 0xefff : ntohl( address.s_addr ) >> 24 < 224 );
}

// No probing packets. Limit the list to local ports and do the OS process
// lookup on a separate thread so it cannot delay timecode or the renderer.
std::vector< uint16_t > localPorts( const JSON& document )
{
	std::vector< uint16_t > result{ 6454 };
	if( document.contains( "set" ) && document[ "set" ].contains( "destinations" ) )
	{
		for( const auto& d : document[ "set" ][ "destinations" ] )
		{
			if( d.contains( "host" ) && d[ "host" ] == "127.0.0.1" &&
			    ( !d.contains( "usesOSC" ) || d[ "usesOSC" ] == true ) &&
			    d.contains( "port" ) && d[ "port" ].is_number_integer() &&
			    d[ "port" ] > 0 && d[ "port" ] <= 65535 )
			{
				auto port = d[ "port" ].get< uint16_t >();
				if( std::find( result.begin(), result.end(), port ) == result.end() )
					result.push_back( port );
				if( result.size() >= 16 )
					break;
			}
		}
	}
	if( result.size() == 1 )
		result.push_back( 7000 );
	return result;
}
}

struct ShowTools::Impl
{
	JSON config = {
		{ "source", "artnet" }, { "rehearsal", false }, { "locked", false },
		{ "recordPort", 0 }, { "offset", 0 }, { "group", "239.255.0.1" },
		{ "interface", "0.0.0.0" }, { "channels", 2 }, { "channel", 1 },
		{ "bits", 24 }, { "sampleRate", 48000 }
	};
	std::unique_ptr< Dante > dante;
	Feedback feedback;
	JSON recordings = JSON::array();
	static constexpr size_t maxCaptures = 4096;
	std::mutex mutex;
	std::condition_variable changed;
	std::vector< uint16_t > ports;
	std::vector< std::string > messages;
	bool stopping = false;
	std::thread diagnostics;

	Impl() : diagnostics( [ this ] {
		std::unique_lock< std::mutex > lock( mutex );
		changed.wait( lock, [ & ] { return stopping || !ports.empty(); } );
		while( !stopping )
		{
			auto snapshot = ports;
			lock.unlock();
			std::vector< std::string > result;
			try
			{
				result = Feedback::diagnose( snapshot );
			}
			catch( const std::exception& )
			{
				result = { "UDP listener lookup unavailable" };
			}
			lock.lock();
			if( ports == snapshot )
				messages = std::move( result );
			changed.wait_for( lock, std::chrono::seconds( 5 ), [ & ] { return stopping || ports != snapshot; } );
		}
	} ) {}

	~Impl()
	{
		{
			std::lock_guard< std::mutex > lock( mutex );
			stopping = true;
		}
		changed.notify_one();
		diagnostics.join();
	}
};

ShowTools::ShowTools() : impl( new Impl ) {}
ShowTools::~ShowTools() = default;
bool ShowTools::locked() const { return impl->config.at( "locked" ) == true; }
bool ShowTools::recording() const { return impl->config.at( "recordPort" ) != 0; }
const JSON& ShowTools::options() const { return impl->config; }

std::string ShowTools::command( const JSON& request, bool armed )
{
	if( armed )
		return "Disarm before changing show settings.";
	if( !request.contains( "op" ) )
		return "Missing command.";
	if( request[ "op" ] == "clearRecordings" && !locked() )
	{
		impl->recordings.clear();
		return {};
	}
	if( request[ "op" ] != "options" || !request.contains( "options" ) || !request[ "options" ].is_object() )
		return "Expected show options.";
	const auto& changes = request[ "options" ];
	if( locked() && changes != JSON{ { "locked", false } } )
		return "Unlock the show before making changes.";
	auto next = impl->config;
	for( auto it = changes.begin(); it != changes.end(); ++it )
	{
		const auto& v = it.value();
		if( !next.contains( it.key() ) )
			return "Unknown show option.";
		auto& old = next[ it.key() ];
		if( old.is_number_integer() )
		{
			if( !v.is_number_integer() || v < -300 || v > 192000 )
				return "Invalid numeric show option.";
		}
		else if( v.type() != old.type() )
			return "Invalid show option type.";
		old = v;
	}
	const auto& source = next[ "source" ];
	if( source != "artnet" && source != "dante" && source != "artnetFirst" && source != "danteFirst" )
		return "Unknown timecode input.";
	if( next[ "offset" ] < -300 || next[ "offset" ] > 300 )
		return "Offset must be between -300 and +300 frames.";
	const int port = next[ "recordPort" ];
	if( port && ( port < 1024 || port > 65535 || port == 6454 || port == 4321 ) )
		return "Choose a feedback port from 1024 to 65535, excluding timecode ports 4321 and 6454.";
	if( port && next[ "locked" ] == true )
		return "Stop recording before locking the show.";
	const DanteFormat format{ next[ "channels" ], next[ "channel" ], next[ "bits" ], next[ "sampleRate" ] };
	if( !format.valid() || !ipv4( next[ "group" ], true ) || !ipv4( next[ "interface" ], false ) )
		return "Check the Dante channel, PCM format, 239.255.x.y group and local IPv4 interface.";
	bool changeFlow = source == "artnet" || !impl->dante;
	for( auto key : { "group", "interface", "channel", "channels", "sampleRate", "bits" } )
		changeFlow |= next[ key ] != impl->config[ key ];
	std::unique_ptr< Dante > receiver;
	if( source != "artnet" && changeFlow )
	{
		receiver = std::make_unique< Dante >( format );
		if( !receiver->listen( next[ "group" ], next[ "interface" ] ) )
			return "Could not join Dante multicast on UDP 4321. Check the interface and group.";
	}
	if( port != impl->config[ "recordPort" ] && !impl->feedback.listen( static_cast< uint16_t >( port ) ) )
		return "Cannot listen on this OSC feedback port. Choose a free port.";
	// Commit only after every requested socket has opened successfully.
	if( changeFlow )
		impl->dante = std::move( receiver );
	impl->config = std::move( next );
	return {};
}

void ShowTools::poll( double now, const Dante::Frame& feedDante )
{
	if( impl->dante )
		impl->dante->poll( now, feedDante );
}

void ShowTools::capture( const std::string& playhead, bool live )
{
	if( !recording() )
		return;
	for( auto column : impl->feedback.drain() )
	{
		if( live && playhead.size() == 11 && impl->recordings.size() < Impl::maxCaptures )
			impl->recordings.push_back( { { "timecode", playhead }, { "column", column } } );
	}
}

void ShowTools::enrich( JSON& status, const JSON& document )
{
	status[ "options" ] = impl->config;
	status[ "recordings" ] = impl->recordings;
	auto ports = localPorts( document );
	std::vector< std::string > diagnostics;
	{
		std::lock_guard< std::mutex > lock( impl->mutex );
		if( ports != impl->ports )
		{
			impl->ports = std::move( ports );
			impl->messages.clear();
			impl->changed.notify_one();
		}
		diagnostics = impl->messages;
	}
	if( impl->recordings.size() == Impl::maxCaptures )
		diagnostics.push_back( "Recording full. Copy the take and clear it before recording more." );
	status[ "diagnostics" ] = std::move( diagnostics );
}
}
