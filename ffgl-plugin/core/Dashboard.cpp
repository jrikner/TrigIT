// SPDX-License-Identifier: GPL-3.0-or-later
#include "Dashboard.h"
#include "TrigITCore.h"
#include "EmbeddedWeb.h"

#include <httplib.h>
#include <nlohmann/json.hpp>
#include <chrono>

#include <atomic>
#include <mutex>
#include <random>
#include <set>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#ifdef _WIN32
#include <iphlpapi.h>
#else
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <pthread.h>
#include <signal.h>
#endif

namespace trigit
{
namespace
{
using Json = nlohmann::json;
using httplib::Request;
using httplib::Response;
using httplib::Server;
using Result = Server::HandlerResponse;
constexpr auto json = "application/json; charset=utf-8";

bool privateIPv4( const in_addr& address )
{
	const auto ip = ntohl( address.s_addr );
	return ip >> 24 == 10 || ip >> 20 == 0xac1 || ip >> 16 == 0xc0a8 || ip >> 16 == 0xa9fe;
}

// Refuse public interfaces and public peers before reading any HTTP. Loopback
// clients of the second port go through exactly the same pairing checks.
bool privateConnection( socket_t socket )
{
	sockaddr_in local{}, peer{};
	socklen_t size = sizeof local;
	if( getsockname( socket, reinterpret_cast< sockaddr* >( &local ), &size ) != 0 ||
	    getpeername( socket, reinterpret_cast< sockaddr* >( &peer ), &size ) != 0 )
		return false;
	return ( privateIPv4( local.sin_addr ) && privateIPv4( peer.sin_addr ) ) ||
	       ( ntohl( local.sin_addr.s_addr ) == INADDR_LOOPBACK && ntohl( peer.sin_addr.s_addr ) == INADDR_LOOPBACK );
}

std::set< std::string > lanAddresses()
{
	std::set< std::string > result;
	auto add = [ & ]( const sockaddr* address ) {
		if( !address || address->sa_family != AF_INET )
			return;
		const auto& ip = reinterpret_cast< const sockaddr_in* >( address )->sin_addr;
		char text[ INET_ADDRSTRLEN ];
		if( privateIPv4( ip ) && inet_ntop( AF_INET, &ip, text, sizeof text ) )
			result.insert( text );
	};
#ifdef _WIN32
	ULONG size = 15 * 1024;
	std::vector< unsigned char > buffer( size );
	const ULONG flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER;
	for( int attempt = 0; attempt < 3; ++attempt )
	{
		auto adapters = reinterpret_cast< IP_ADAPTER_ADDRESSES* >( buffer.data() );
		auto status = GetAdaptersAddresses( AF_INET, flags, nullptr, adapters, &size );
		if( status == ERROR_BUFFER_OVERFLOW )
		{
			buffer.resize( size );
			continue;
		}
		if( status == NO_ERROR )
			for( auto it = adapters; it; it = it->Next )
				if( it->OperStatus == IfOperStatusUp )
					for( auto addr = it->FirstUnicastAddress; addr; addr = addr->Next )
						add( addr->Address.lpSockaddr );
		break;
	}
#else
	ifaddrs* list = nullptr;
	if( getifaddrs( &list ) == 0 )
	{
		std::unique_ptr< ifaddrs, decltype( &freeifaddrs ) > cleanup( list, freeifaddrs );
		for( auto it = list; it; it = it->ifa_next )
			if( it->ifa_flags & IFF_UP )
				add( it->ifa_addr );
	}
#endif
	return result;
}

std::string pairingKey()
{
	std::random_device random;
	std::uniform_int_distribution< unsigned > byte( 0, 255 );
	const char digits[] = "0123456789abcdef";
	std::string key;
	for( int i = 0; i < 16; ++i )
	{
		auto value = byte( random );
		key += digits[ value >> 4 ];
		key += digits[ value & 15 ];
	}
	return key;
}

Result reject( Response& response, int status, const char* message )
{
	response.status = status;
	response.set_header( "Connection", "close" );
	response.set_content( std::string( "{\"error\":\"" ) + message + "\"}", json );
	return Result::Handled;
}

bool matches( const Request& req, const char* header, const std::string& value )
{
	return req.get_header_value_count( header ) == 1 && req.get_header_value( header ) == value;
}

bool contentType( const Request& req, const char* type )
{
	auto value = req.get_header_value( "Content-Type" );
	return req.get_header_value_count( "Content-Type" ) == 1 && value.substr( 0, value.find( ';' ) ) == type;
}

// Short codes are single-use, capped at five guesses per local invitation.
// This mutex is independent of accessMutex: the local operator can close
// the LAN listener (joining its worker threads) during a pairing request.
struct Invitation
{
	using Clock = std::chrono::steady_clock;
	std::mutex mutex;
	std::string code;
	Clock::time_point expiry{};
	int remaining = 0;

	void renew()
	{
		std::lock_guard< std::mutex > lock( mutex );
		std::random_device random;
		auto digits = std::uniform_int_distribution< int >( 0, 999999 )( random );
		code = std::to_string( 1000000 + digits ).substr( 1 );
		expiry = Clock::now() + std::chrono::minutes( 5 );
		remaining = 5;
	}

	void describe( Json& settings )
	{
		std::lock_guard< std::mutex > lock( mutex );
		auto seconds = std::chrono::ceil< std::chrono::seconds >( expiry - Clock::now() ).count();
		const bool valid = remaining && seconds > 0 && !code.empty();
		settings[ "code" ] = valid ? code : "";
		settings[ "expiresIn" ] = valid ? seconds : 0;
	}

	void redeem( const Request& req, Response& res, const std::string& key )
	{
		std::lock_guard< std::mutex > lock( mutex );
		if( !remaining )
		{
			reject( res, 429, "Ask for a new code on the host computer." );
			return;
		}
		if( code.empty() || Clock::now() >= expiry || req.body != code )
		{
			--remaining;
			reject( res, 401, "Code incorrect or expired." );
			return;
		}
		code.clear();
		res.set_content( Json{ { "key", key } }.dump(), json );
	}
};

struct Listener
{
	Invitation invitation;
#ifdef _WIN32
	// Initialize Winsock here, outside DLL loading, before Server creates
	// its poller. Cleanup follows Server destruction on the same lifetime.
	httplib::detail::WSInit winsock;
#endif
	Server server;
	const std::string key;
	std::thread thread;
	std::atomic< bool > stopping{ false };
	uint16_t port = 0;

	explicit Listener( std::string pairing = {} ) : key( std::move( pairing ) )
	{
		server.new_task_queue = [] { return new httplib::ThreadPool( 3, 6, 12 ); };
		server.set_address_family( AF_INET );
		server.set_keep_alive_parking( true );
		server.set_keep_alive_timeout( 2 );
		server.set_keep_alive_max_count( 64 );
		server.set_read_timeout( 2 );
		server.set_write_timeout( 2 );
		server.set_payload_max_length( 4 * 1024 * 1024 );
		// Avoid cpp-httplib's default SO_REUSEPORT. A second plugin or process
		// must never silently share a show-control port.
		server.set_socket_options( []( socket_t socket ) {
#ifdef _WIN32
			httplib::set_socket_opt( socket, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, 1 );
#else
			httplib::set_socket_opt( socket, SOL_SOCKET, SO_REUSEADDR, 1 );
#endif
		} );
		server.set_accept_handler( [ this ]( socket_t socket ) {
#ifdef SO_NOSIGPIPE
			// A browser can disconnect while a response is still being sent.
			if( !httplib::set_socket_opt( socket, SOL_SOCKET, SO_NOSIGPIPE, 1 ) )
				return false;
#endif
			return key.empty() || privateConnection( socket );
		} );
		server.set_default_headers( {
		    { "Cache-Control", "no-store" },
		    { "X-Content-Type-Options", "nosniff" },
		    { "X-Frame-Options", "DENY" },
		    { "Referrer-Policy", "no-referrer" },
		    { "Cross-Origin-Resource-Policy", "same-origin" },
		    { "Content-Security-Policy", "default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; "
		                                 "frame-ancestors 'none'; base-uri 'none'; object-src 'none'; form-action 'none'" }
		} );
		server.set_pre_routing_handler( [ this ]( const Request& req, Response& res ) {
			// Bind the browser origin to the actual numeric destination. A
			// rebinding host cannot become a trusted same-origin dashboard.
			auto host = req.get_header_value( "Host" );
			auto suffix = ":" + std::to_string( req.local_port );
			if( ( key.empty() && req.remote_addr != "127.0.0.1" ) ||
			    ( host != req.local_addr + suffix && !( key.empty() && host == "localhost" + suffix ) ) ||
			    ( req.has_header( "Origin" ) && !matches( req, "Origin", "http://" + host ) ) )
				return reject( res, 403, "Invalid dashboard origin" );
			if( req.path.compare( 0, 5, "/api/" ) == 0 )
			{
				if( !matches( req, "X-TrigIT", "1" ) ||
				    ( req.has_header( "Sec-Fetch-Site" ) && !matches( req, "Sec-Fetch-Site", "same-origin" ) ) )
					return reject( res, 403, "Use the TrigIT dashboard" );
				const bool pairing = req.method == "POST" && req.path == "/api/pair";
				if( pairing && !contentType( req, "text/plain" ) )
					return reject( res, 415, "Expected text/plain" );
				if( !key.empty() && !pairing && !matches( req, "Authorization", "Bearer " + key ) )
					return reject( res, 401, "Pair with the local dashboard" );
				if( req.method == "POST" && req.path == "/api/access" && !key.empty() )
					return reject( res, 403, "Change access on the local dashboard" );
				if( req.method == "POST" && req.path == "/api/command" && !contentType( req, "application/json" ) )
					return reject( res, 415, "Expected application/json" );
				if( req.method == "POST" && req.path == "/api/access" && !contentType( req, "text/plain" ) )
					return reject( res, 415, "Expected text/plain" );
			}
			return Result::Unhandled;
		} );
		server.Get( "/", []( const Request&, Response& res ) { res.set_content( dashboard_html, "text/html; charset=utf-8" ); } );
		server.Get( "/dashboard.css", []( const Request&, Response& res ) { res.set_content( dashboard_css, "text/css; charset=utf-8" ); } );
		server.Get( "/qrcode.js", []( const Request&, Response& res ) { res.set_content( dashboard_qr, "text/javascript; charset=utf-8" ); } );
		server.Get( "/dashboard.js", []( const Request&, Response& res ) { res.set_content( dashboard_js, "text/javascript; charset=utf-8" ); } );
	}

	bool start( uint16_t requested )
	{
		thread = std::thread( [ this, requested ] {
#ifndef _WIN32
			// Worker threads inherit this mask. Never replace the host
			// application's process-wide SIGPIPE handler.
			sigset_t signals;
			sigemptyset( &signals );
			sigaddset( &signals, SIGPIPE );
			pthread_sigmask( SIG_BLOCK, &signals, nullptr );
#endif
			try
			{
				auto address = key.empty() ? "127.0.0.1" : "0.0.0.0";
				int bound = requested ? ( server.bind_to_port( address, requested ) ? requested : 0 )
				                      : server.bind_to_any_port( address );
				if( bound > 0 )
				{
					port = static_cast< uint16_t >( bound );
					server.listen_after_bind();
				}
			}
			catch( ... )
			{
				// A thread or socket allocation failure must not take down FFGL.
				server.stop();
			}
			server.decommission();
		} );
		server.wait_until_ready();
		return server.is_running();
	}

	~Listener()
	{
		stopping = true;
		server.stop();
		if( thread.joinable() )
			thread.join();
	}
};
}

struct Dashboard::Impl
{
	std::shared_ptr< Core > core;
	const std::string host;
	std::mutex accessMutex;
	// Destroy local first. Its handlers own all changes to lan under accessMutex.
	std::unique_ptr< Listener > lan;
	Listener local;

	Impl( std::shared_ptr< Core > engine, std::string name ) : core( std::move( engine ) ), host( std::move( name ) )
	{
		routes( local );
		local.server.Get( "/api/access", [ this ]( const Request&, Response& res ) { access( res, "" ); } );
		local.server.Post( "/api/access", [ this ]( const Request& req, Response& res ) {
			if( req.body == "on" || req.body == "off" || req.body == "rotate" || req.body == "code" )
				access( res, req.body );
			else
				reject( res, 400, "Expected on, off, rotate or code" );
		} );
	}

	void routes( Listener& listener )
	{
		listener.server.Get( "/api/status", [ this ]( const Request&, Response& res ) { res.set_content( core->dashboardStatus(), json ); } );
		listener.server.Get( "/api/set", [ this ]( const Request&, Response& res ) { res.set_content( core->dashboardSet(), json ); } );
		listener.server.Post( "/api/command", [ this, &listener ]( const Request& req, Response& res ) {
			if( listener.stopping )
			{
				reject( res, 503, "Dashboard session ended" );
				return;
			}
			auto reply = core->dashboardCommand( req.body );
			res.status = reply.rfind( R"({"ok":true})", 0 ) == 0 ? 200 : 409;
			res.set_content( reply, json );
		} );
	}

	void access( Response& res, const std::string& action )
	{
		std::lock_guard< std::mutex > lock( accessMutex );
		if( action == "off" || action == "rotate" || ( lan && !lan->server.is_running() ) )
			lan.reset();
		if( ( action == "on" || action == "rotate" ) && !lan )
		{
			auto next = std::make_unique< Listener >( pairingKey() );
			routes( *next );
			next->invitation.renew();
			next->server.Get( "/api/access", [ this ]( const Request&, Response& reply ) {
				reply.set_content( Json{ { "local", false }, { "host", host } }.dump(), json );
			} );
			next->server.Post( "/api/pair", [ listener = next.get() ]( const Request& req, Response& reply ) {
				listener->invitation.redeem( req, reply, listener->key );
			} );
			if( !next->start( 0 ) )
			{
				reject( res, 503, "Could not open LAN access" );
				return;
			}
			lan = std::move( next );
		}
		Json settings = { { "local", true }, { "host", host }, { "enabled", bool( lan ) },
		                  { "urls", Json::array() }, { "key", "" }, { "code", "" }, { "expiresIn", 0 } };
		if( lan )
		{
			if( action == "code" ) lan->invitation.renew();
			lan->invitation.describe( settings );
			settings[ "key" ] = lan->key;
			settings[ "port" ] = lan->port;
			for( const auto& ip : lanAddresses() )
				settings[ "urls" ].push_back( "http://" + ip + ":" + std::to_string( lan->port ) + "/" );
		}
		res.set_content( settings.dump(), json );
	}
};

Dashboard::Dashboard( std::shared_ptr< Core > core, uint16_t port, std::string host )
{
	if( !core )
		return;
	try
	{
		auto next = std::make_unique< Impl >( std::move( core ), std::move( host ) );
		if( next->local.start( port ) )
			impl = std::move( next );
	}
	catch( ... )
	{
		// port() reports that the optional UI could not start.
	}
}

Dashboard::~Dashboard() = default;

uint16_t Dashboard::port() const
{
	return impl && impl->local.server.is_running() ? impl->local.port : 0;
}
}
