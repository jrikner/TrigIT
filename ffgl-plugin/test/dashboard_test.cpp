// SPDX-License-Identifier: GPL-3.0-or-later
// Drive both listeners strictly through loopback on ephemeral ports.
#include "Dashboard.h"
#include "TrigITCore.h"

#include <httplib.h>
#include <nlohmann/json.hpp>

#include <chrono>
#include <cstdio>
#include <stdexcept>
#include <string>
#include <thread>

#ifndef _WIN32
#include <signal.h>
#endif

using Json = nlohmann::json;
using httplib::Client;
using httplib::Headers;
static const Headers api = { { "X-TrigIT", "1" } };

static void check( bool ok, const char* message )
{
	if( !ok )
		throw std::runtime_error( message );
	std::printf( "ok   %s\n", message );
}

static Json readJson( const httplib::Result& result, int status = 200 )
{
	if( !result )
		throw std::runtime_error( httplib::to_string( result.error() ) );
	if( result->status != status )
		throw std::runtime_error( "Unexpected HTTP " + std::to_string( result->status ) + " instead of " + std::to_string( status ) );
	if( result->get_header_value( "Content-Type" ).find( "application/json" ) != 0 )
		throw std::runtime_error( "Unexpected response type" );
	return Json::parse( result->body );
}

// Hold an upload open just like a browser losing connectivity mid-Apply.
// Expect confirms the server is waiting for its body before we unload.
static void testInterruptedUpload( const std::shared_ptr< trigit::Core >& core )
{
	auto server = std::make_unique< trigit::Dashboard >( core, 0 );
	auto socket = ::socket( AF_INET, SOCK_STREAM, IPPROTO_TCP );
	sockaddr_in address{};
	address.sin_family = AF_INET;
	address.sin_addr.s_addr = htonl( INADDR_LOOPBACK );
	address.sin_port = htons( server->port() );
	if( socket == INVALID_SOCKET || connect( socket, reinterpret_cast< sockaddr* >( &address ), sizeof address ) != 0 )
		throw std::runtime_error( "Failed to start a dashboard upload" );
	auto request = "POST /api/command HTTP/1.1\r\nHost: 127.0.0.1:" + std::to_string( server->port() ) +
	               "\r\nX-TrigIT: 1\r\nContent-Type: application/json\r\nContent-Length: 8192\r\nExpect: 100-continue\r\n\r\n";
	fd_set ready;
	FD_ZERO( &ready );
	FD_SET( socket, &ready );
	timeval timeout{ 2, 0 };
	char response[ 128 ]{};
	if( send( socket, request.data(), int( request.size() ), 0 ) != int( request.size() ) ||
	    select( int( socket ) + 1, &ready, nullptr, nullptr, &timeout ) <= 0 ||
	    recv( socket, response, sizeof response - 1, 0 ) <= 0 || std::string( response ).find( "100 Continue" ) == std::string::npos )
		throw std::runtime_error( "Failed to hold an incomplete upload" );
	auto start = std::chrono::steady_clock::now();
	server.reset();
	auto duration = std::chrono::steady_clock::now() - start;
#ifdef _WIN32
	closesocket( socket );
#else
	close( socket );
#endif
	check( duration < std::chrono::seconds( 1 ), "unload interrupts a stalled upload" );
}

static void testDashboard()
{
	auto core = std::make_shared< trigit::Core >( 0 );
	for( int i = 0; i < 200 && core->dashboardSet().find( "revision" ) == std::string::npos; ++i )
		std::this_thread::sleep_for( std::chrono::milliseconds( 10 ) );

	uint16_t port = 0;
	{
		trigit::Dashboard dashboard( core, 0 );
		port = dashboard.port();
		check( port != 0, "starts on a free port" );
		trigit::Dashboard duplicate( core, port );
		check( duplicate.port() == 0, "a port conflict fails without sharing or replacing the server" );

		Client local( "127.0.0.1", port );
		auto home = local.Get( "/" );
		check( home && home->status == 200 && home->body.find( "TrigIT" ) != std::string::npos, "serves embedded HTML" );
		check( home->get_header_value( "Cache-Control" ) == "no-store" &&
		       home->get_header_value( "Content-Security-Policy" ).find( "frame-ancestors 'none'" ) != std::string::npos,
		       "no storage or embedding" );
		for( auto path : { "/dashboard.css", "/dashboard.js", "/qrcode.js" } )
		{
			auto asset = local.Get( path );
			check( asset && asset->status == 200 && !asset->body.empty(), path );
		}
		auto other = local.Get( "/Dashboard.cpp" );
		check( other && other->status == 404, "does not serve local files" );
		check( readJson( local.Get( "/api/status" ), 403 ).contains( "error" ), "requires dashboard request header" );

		Headers forged = api;
		forged.emplace( "Host", "other.invalid:" + std::to_string( port ) );
		auto rebound = local.Get( "/api/access", forged );
		check( rebound && ( rebound->status == 400 || rebound->status == 403 ), "rejects a foreign Host" );
		Headers foreign = api;
		foreign.emplace( "Origin", "http://other.invalid" );
		auto cross = local.Post( "/api/access", foreign, "on", "text/plain" );
		check( cross && cross->status == 403 && !cross->has_header( "Access-Control-Allow-Origin" ), "rejects foreign origin writes" );
		check( readJson( local.Get( "/api/status", api ) ).at( "armed" ) == false, "reads engine status" );
		check( readJson( local.Get( "/api/set", api ) ) == Json::parse( core->dashboardSet() ), "reads effective Set" );
		const char* disarm = R"({"op":"arm","armed":false})";
		check( readJson( local.Post( "/api/command", api, disarm, "text/plain" ), 415 ).contains( "error" ), "rejects non-JSON media types" );
		check( readJson( local.Post( "/api/command", api, "{}", "application/json" ), 409 ).contains( "error" ), "forwards engine errors" );
		Headers browser = api;
		browser.emplace( "Origin", "http://127.0.0.1:" + std::to_string( port ) );
		browser.emplace( "Sec-Fetch-Site", "same-origin" );
		check( readJson( local.Post( "/api/command", browser, disarm, "application/json; charset=utf-8" ) ).at( "ok" ) == true,
		       "accepts same-origin emergency disarm without a revision" );

		auto access = readJson( local.Get( "/api/access", api ) );
		check( access.at( "local" ) && !access.at( "enabled" ) && access.at( "key" ) == "", "defaults to local access" );
		check( readJson( local.Post( "/api/access", api, "1", "text/plain" ), 400 ).contains( "error" ), "requires explicit access mode" );
		access = readJson( local.Post( "/api/access", api, "on", "text/plain;charset=UTF-8" ) );
		auto key = access.at( "key" ).get< std::string >();
		auto lanPort = access.at( "port" ).get< uint16_t >();
		check( access.at( "enabled" ) && access.at( "urls" ).is_array() && lanPort && lanPort != port && key.size() == 32,
		       "enables a separate listener and returns a session key" );
		Client lan( "127.0.0.1", lanPort );
		lan.set_connection_timeout( 1 );
		auto login = lan.Get( "/" );
		check( login && login->status == 200 && login->body.find( key ) == std::string::npos, "pairing page does not disclose the key" );
		check( readJson( lan.Get( "/api/status", api ), 401 ).contains( "error" ), "protected endpoint requires pairing" );
		auto code = access.at( "code" ).get< std::string >();
		check( code.size() == 6 && access.at( "expiresIn" ) > 0 && access.at( "expiresIn" ) <= 300,
		       "short-lived six digit invitation" );
		check( readJson( lan.Post( "/api/pair", foreign, code, "text/plain" ), 403 ).contains( "error" ), "no foreign origin pairing" );
		check( readJson( lan.Post( "/api/pair", api, code, "application/json" ), 415 ).contains( "error" ), "pairing requires text" );
		for( int i = 0; i < 5; ++i ) readJson( lan.Post( "/api/pair", api, "invalid", "text/plain" ), 401 );
		check( readJson( lan.Post( "/api/pair", api, code, "text/plain" ), 429 ).contains( "error" ) &&
		       readJson( local.Get( "/api/access", api ) ).at( "code" ) == "", "five failures require a new invitation" );
		auto invited = readJson( local.Post( "/api/access", api, "code", "text/plain" ) );
		code = invited.at( "code" ).get< std::string >();
		check( invited.at( "key" ) == key && readJson( lan.Post( "/api/pair", api, code, "text/plain" ) ).at( "key" ) == key,
		       "one-time code grants access without disconnecting other devices" );
		check( readJson( lan.Post( "/api/pair", api, code, "text/plain" ), 401 ).contains( "error" ) &&
		       readJson( local.Get( "/api/access", api ) ).at( "expiresIn" ) == 0, "a redeemed code cannot be replayed" );
		Headers paired = api;
		paired.emplace( "Authorization", "Bearer " + key );
		check( readJson( lan.Get( "/api/access", paired ) ) == Json{ { "local", false }, { "host", "FFGL" } }, "paired clients cannot retrieve access settings" );
		check( readJson( lan.Post( "/api/access", paired, "off", "text/plain" ), 403 ).contains( "error" ), "paired clients cannot change access" );
		check( readJson( lan.Post( "/api/command", paired, disarm, "application/json" ) ).at( "ok" ) == true, "paired operator can disarm" );
		auto rotated = readJson( local.Post( "/api/access", api, "rotate", "text/plain" ) );
		Client replacement( "127.0.0.1", rotated.at( "port" ).get< uint16_t >() );
		check( rotated.at( "key" ) != key && readJson( replacement.Get( "/api/status", paired ), 401 ).contains( "error" ),
		       "reset link revokes existing sessions" );
		auto disabled = readJson( local.Post( "/api/access", api, "off", "text/plain" ) );
		check( !disabled.at( "enabled" ) && !replacement.Get( "/api/status", paired ), "turning off disconnects the second listener" );
		auto renewed = readJson( local.Post( "/api/access", api, "on", "text/plain" ) );
		Client fresh( "127.0.0.1", renewed.at( "port" ).get< uint16_t >() );
		check( renewed.at( "key" ) != key && readJson( fresh.Get( "/api/status", paired ), 401 ).contains( "error" ),
		       "each new session invalidates old links" );
	}
	trigit::Dashboard restarted( core, port );
	check( restarted.port() == port, "shutdown releases the port for immediate restart" );
	testInterruptedUpload( core );
}

int main()
{
	try
	{
#ifndef _WIN32
		struct sigaction before{}, after{};
		sigaction( SIGPIPE, nullptr, &before );
#endif
		testDashboard();
#ifndef _WIN32
		sigaction( SIGPIPE, nullptr, &after );
		check( before.sa_handler == after.sa_handler, "preserves the host's SIGPIPE handler" );
#endif
		return 0;
	}
	catch( const std::exception& exception )
	{
		std::fprintf( stderr, "FAIL %s\n", exception.what() );
		return 1;
	}
}
