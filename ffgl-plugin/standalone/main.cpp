// SPDX-License-Identifier: GPL-3.0-or-later
// One process owns the engine. A native app may pass a Set and keep the
// control pipe open for the lifetime of the browser session.
#include "Dashboard.h"
#include "TrigITCore.h"
#include <nlohmann/json.hpp>

#include <charconv>
#include <chrono>
#include <csignal>
#include <cstdio>
#include <filesystem>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>
#ifdef _WIN32
#include <windows.h>
#include <shellapi.h>
#else
#include <spawn.h>
#include <sys/wait.h>
extern char** environ;
#endif

namespace
{
using namespace std::chrono_literals;
using Json = nlohmann::json;
namespace fs = std::filesystem;
volatile std::sig_atomic_t quitting = 0;
void stop( int ) { quitting = 1; }

struct Options
{
	std::string file, returnSet;
#ifdef _WIN32
	std::string host = "Windows";
#elif defined( __APPLE__ )
	std::string host = "Mac";
#else
	std::string host = "Linux";
#endif
	uint16_t port = 7319, artnet = trigit::Core::ART_NET_PORT;
	bool browser = true, rehearsal = false, controlled = false;
};

uint16_t portNumber( const std::string& value )
{
	uint16_t port = 0;
	const auto end = value.data() + value.size();
	auto parsed = std::from_chars( value.data(), end, port );
	if( parsed.ec != std::errc{} || parsed.ptr != end )
		throw std::runtime_error( "Expected a port from 0 to 65535." );
	return port;
}

bool openBrowser( const std::string& url )
{
#ifdef _WIN32
	std::wstring wide( url.begin(), url.end() ); // IPv4 loopback, ASCII only
	return reinterpret_cast< INT_PTR >( ShellExecuteW( nullptr, L"open", wide.c_str(), nullptr, nullptr, SW_SHOWNORMAL ) ) > 32;
#else
#ifdef __APPLE__
	char program[] = "/usr/bin/open";
#else
	char program[] = "xdg-open";
#endif
	pid_t child;
	char* arguments[] = { program, const_cast< char* >( url.c_str() ), nullptr };
	if( posix_spawnp( &child, program, nullptr, nullptr, arguments, environ ) != 0 )
		return false;
	std::thread( [ child ] { int status; while( waitpid( child, &status, 0 ) < 0 && errno == EINTR ) {} } ).detach();
	return true;
#endif
}

void returnDocument( const fs::path& path, const Json& document )
{
	// The parent supplies a fresh filename in its private session directory.
	// An exclusive create also protects the original if a caller reuses a path.
	auto contents = document.dump( 2 ) + "\n";
#ifdef _WIN32
	auto output = _wfopen( path.c_str(), L"wbx" );
#else
	auto output = std::fopen( path.c_str(), "wbx" );
#endif
	if( !output ) throw std::runtime_error( "Cannot create the return Set. Choose an unused filename." );
	auto written = std::fwrite( contents.data(), 1, contents.size(), output );
	if( std::fclose( output ) || written != contents.size() )
	{
		std::error_code ignored;
		fs::remove( path, ignored );
		throw std::runtime_error( "Could not finish saving the return Set." );
	}
}

int run( const std::vector< std::string >& args )
{
	Options options;
	for( size_t i = 1; i < args.size(); ++i )
	{
		const auto& arg = args[ i ];
		auto value = [ & ]() {
			if( ++i == args.size() || args[ i ].empty() ) throw std::runtime_error( "Missing value for " + arg );
			return args[ i ];
		};
		if( arg == "--help" || arg == "-h" )
		{
			std::cout << "TrigITDashboard [--set FILE.trigit] [--rehearsal] [--no-browser]\n"
			             "  --port N          Local dashboard TCP port (7319, 0 for automatic)\n"
			             "  --artnet-port N   Timecode UDP port (6454)\n"
			             "  --stdin-control   Stop on quit or when the parent closes stdin\n"
			             "  --return-set FILE Save an applied Set to a new file on exit\n";
			return 0;
		}
		if( arg == "--port" ) options.port = portNumber( value() );
		else if( arg == "--artnet-port" ) options.artnet = portNumber( value() );
		else if( arg == "--no-browser" ) options.browser = false;
		else if( arg == "--rehearsal" ) options.rehearsal = true;
		else if( arg == "--stdin-control" ) options.controlled = true;
		else if( arg == "--return-set" ) options.returnSet = value();
		else if( arg == "--host" )
		{
			options.host = value();
			if( options.host != "Mac" && options.host != "Windows" && options.host != "Linux" && options.host != "Standalone" )
				throw std::runtime_error( "Unknown dashboard host." );
		}
		else if( arg == "--set" && options.file.empty() ) options.file = value();
		else if( arg.size() && arg.front() != '-' && options.file.empty() ) options.file = arg;
		else throw std::runtime_error( "Unknown option or extra file: " + arg );
	}

	if( !options.returnSet.empty() && fs::exists( fs::u8path( options.returnSet ) ) )
		throw std::runtime_error( "Return Set already exists. Choose a new filename." );
	if( !options.file.empty() )
	{
		auto path = fs::u8path( options.file );
		if( !fs::is_regular_file( path ) || fs::file_size( path ) > 4 * 1024 * 1024 )
			throw std::runtime_error( "Choose an existing TrigIT Set up to 4 MiB." );
	}
	std::signal( SIGINT, stop );
	std::signal( SIGTERM, stop );
#ifndef _WIN32
	std::signal( SIGHUP, stop );
#endif
	auto core = std::make_shared< trigit::Core >( options.artnet );
	if( !options.file.empty() ) core->loadSetFile( options.file );
	Json status;
	const auto deadline = std::chrono::steady_clock::now() + 4s;
	do
	{
		status = Json::parse( core->dashboardStatus() );
		if( status.contains( "revision" ) && ( options.file.empty() || status.value( "source", "" ) == "file" ) ) break;
		if( std::chrono::steady_clock::now() >= deadline || status.value( "message", "" ) == "Not a TrigIT Set file" )
			throw std::runtime_error( status.value( "message", "Could not start the Show Engine." ) );
		std::this_thread::sleep_for( 10ms );
	} while( !quitting );
	if( quitting ) return 0;
	if( options.rehearsal )
	{
		Json command = { { "op", "options" }, { "revision", status.at( "revision" ) }, { "options", { { "rehearsal", true } } } };
		auto result = Json::parse( core->dashboardCommand( command.dump() ) );
		if( !result.value( "ok", false ) ) throw std::runtime_error( result.value( "error", "Could not start rehearsal." ) );
	}
	{
		trigit::Dashboard dashboard( core, options.port, options.host );
		if( !dashboard.port() ) throw std::runtime_error( "Could not open the dashboard. Close the other host or use --port 0." );
		const auto url = "http://127.0.0.1:" + std::to_string( dashboard.port() ) + "/";
		std::cout << "READY " << url << std::endl;
		if( options.browser && !openBrowser( url ) ) std::cerr << "Open the address above in your browser.\n";
		if( options.controlled )
		{
			std::string line;
			while( !quitting && std::getline( std::cin, line ) && line != "quit" ) {}
		}
		else
		{
			std::cout << "Keep this window open during the show. Press Ctrl+C to stop.\n" << std::flush;
			while( !quitting ) std::this_thread::sleep_for( 25ms );
		}
		core->endSession();
	}
	// Drain in-flight requests before taking the final snapshot.
	core->dashboardCommand( R"({"op":"arm","armed":false})" );
	if( !options.returnSet.empty() && Json::parse( core->dashboardStatus() ).value( "source", "" ) == "dashboard" )
		returnDocument( fs::u8path( options.returnSet ), Json::parse( core->dashboardSet() ).at( "document" ) );
	return 0;
}
}

#ifdef _WIN32
int wmain( int argc, wchar_t** argv )
#else
int main( int argc, char** argv )
#endif
{
	try
	{
		std::vector< std::string > args;
		for( int i = 0; i < argc; ++i ) args.push_back( std::filesystem::path( argv[ i ] ).u8string() );
		return run( args );
	}
	catch( const std::exception& error )
	{
		std::cerr << "TrigIT: " << error.what() << '\n';
		return 1;
	}
}
