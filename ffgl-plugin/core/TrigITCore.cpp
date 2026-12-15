// SPDX-License-Identifier: GPL-3.0-or-later
#include "TrigITCore.h"
#include "EmbeddedLua.h"
#include "ShowTools.h"
#include <nlohmann/json.hpp>

#include <atomic>
#include <charconv>
#include <chrono>
#include <deque>
#include <filesystem>
#include <fstream>
#include <future>
#include <mutex>
#include <sstream>
#include <stdexcept>
#include <thread>
#include <unordered_set>

extern "C" {
#include <lauxlib.h>
#include <lua.h>
#include <lualib.h>
}

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
typedef SOCKET Socket;
typedef int socklen_t;
static const Socket NO_SOCKET = INVALID_SOCKET;
static void closeSocket( Socket s ) { closesocket( s ); }
#else
#include <arpa/inet.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <unistd.h>
typedef int Socket;
static const Socket NO_SOCKET = -1;
static void closeSocket( Socket s ) { close( s ); }
#endif

namespace trigit
{
/// How often the engine hears that time has passed, for Stop and lost-source
/// detection. Firing does not wait for it: a packet wakes the thread at once.
static const int TICK_MILLISECONDS = 10;

static const char bootstrap[] = R"(
local chunks, loaded = ..., {}
function require(name)
    if loaded[name] == nil then loaded[name] = assert(chunks[name], name)() end
    return loaded[name]
end
host = require("host")
)";

namespace
{
using JSON = nlohmann::json;
const char* const OK = R"({"ok":true})";

std::string reject( const std::string& reason )
{
	return JSON{ { "error", reason } }.dump();
}

void require( bool condition, const char* reason )
{
	if( !condition )
		throw std::invalid_argument( reason );
}

// Reject ambiguous commands and bound nesting before the Lua decoder sees a
// document. In particular a command must never contain two "armed" fields.
JSON parseJSON( const std::string& text )
{
	std::vector< std::unordered_set< std::string > > keys;
	return JSON::parse( text, [ & ]( int depth, JSON::parse_event_t event, JSON& value ) {
		require( depth <= 32, "JSON is too deeply nested." );
		if( event == JSON::parse_event_t::object_start )
			keys.emplace_back();
		else if( event == JSON::parse_event_t::key )
			require( keys.back().insert( value.get< std::string >() ).second, "Duplicate JSON field." );
		else if( event == JSON::parse_event_t::object_end )
			keys.pop_back();
		return true;
	} );
}

bool validID( const JSON& value )
{
	if( !value.is_string() )
		return false;
	const auto& text = value.get_ref< const std::string& >();
	uint64_t id;
	const auto end = text.data() + text.size();
	auto parsed = std::from_chars( text.data(), end, id );
	return parsed.ec == std::errc{} && parsed.ptr == end && ( text.size() == 1 || text.front() != '0' );
}

// Files from older versions may omit fields, but a malformed list (including
// a null element) would be silently shortened by the Lua decoder.
void validateLists( const JSON& set )
{
	for( const char* field : { "songs", "destinations" } )
	{
		if( !set.contains( field ) )
			continue;
		require( set.at( field ).is_array(), "Expected an array of Songs or Destinations." );
		for( const auto& item : set.at( field ) )
		{
			require( item.is_object() && item.at( "id" ).is_string(), "Expected a Song or Destination with an ID." );
			for( const char* actions : { "startActions", "stopActions" } )
			{
				if( !item.contains( actions ) )
					continue;
				require( item.at( actions ).is_array(), "Expected an array of Actions." );
				for( const auto& action : item.at( actions ) )
					require( action.is_object(), "Expected an Action." );
			}
		}
	}
}

// Browser edits must round-trip through the desktop Set format. Check array
// shapes here, before Lua's decoder turns {} and [] into the same empty table.
// The engine checks timecodes and encodes OSC before committing the change.
void validateDocument( const JSON& document )
{
	require( document.at( "format" ) == "TrigIT Set" && document.at( "version" ) == 1, "Expected TrigIT Set version 1." );
	const auto& set = document.at( "set" );
	require( validID( set.at( "id" ) ) && set.at( "name" ).is_string(), "Invalid Set ID or name." );
	require( set.at( "songs" ).is_array() && set.at( "destinations" ).is_array(), "Expected arrays of Songs and Destinations." );
	require( set.at( "stopTime" ).is_number() && set.at( "stopTime" ) >= 0.5 && set.at( "stopTime" ) <= 30, "Stop time must be 0.5 to 30 seconds." );

	std::unordered_set< std::string > songs, destinations, actions;
	for( const auto& d : set.at( "destinations" ) )
	{
		require( validID( d.at( "id" ) ) && destinations.insert( d.at( "id" ) ).second, "Invalid or duplicate Destination ID." );
		require( d.at( "name" ).is_string() && ( !d.contains( "usesOSC" ) || d.at( "usesOSC" ).is_boolean() ), "Invalid Destination." );
		require( !d.contains( "host" ) || d.at( "host" ).is_string(), "Invalid OSC host." );
		require( !d.contains( "port" ) || ( d.at( "port" ).is_number_integer() && d.at( "port" ) >= 0 && d.at( "port" ) <= 65535 ), "Invalid OSC port." );
		if( d.value( "usesOSC", true ) )
		{
			auto host = d.at( "host" ).get< std::string >();
			in_addr address{};
			require( host.find( '\0' ) == std::string::npos && inet_pton( AF_INET, host.c_str(), &address ) == 1, "Use an IPv4 address for OSC." );
			require( d.at( "port" ) > 0, "Invalid OSC port." );
		}
	}
	for( const auto& song : set.at( "songs" ) )
	{
		require( validID( song.at( "id" ) ) && songs.insert( song.at( "id" ) ).second, "Invalid or duplicate Song ID." );
		require( song.at( "name" ).is_string(), "Invalid Song name." );
		if( song.contains( "start" ) || song.contains( "end" ) )
			require( song.at( "start" ).is_string() && song.at( "end" ).is_string(), "Give a Song both Start and End or neither." );
		for( auto field : { "startActions", "stopActions" } )
		{
			require( song.at( field ).is_array(), "Expected an array of Actions." );
			for( const auto& action : song.at( field ) )
			{
				require( validID( action.at( "id" ) ) && actions.insert( action.at( "id" ) ).second, "Invalid or duplicate Action ID." );
				require( validID( action.at( "destination" ) ) && destinations.count( action.at( "destination" ) ), "Action needs a Destination." );
				require( action.at( "type" ).is_string() && action.at( "type" ) != "", "Invalid Action type." );
				if( action.at( "type" ) != "osc" )
					continue; // Other Actions are preserved as-is.
				const auto& args = action.at( "osc" ).at( "arguments" );
				require( args.is_array() && args.size() <= 65507, "Invalid OSC arguments." );
				for( const auto& arg : args )
					require( arg.is_object() && arg.size() == 1, "Expected one value per OSC argument." );
			}
		}
	}
}

struct Command
{
	JSON request;
	std::string op, value;
	int64_t revision = 0;
	std::promise< std::string > reply;
	std::shared_future< std::string > result = reply.get_future().share();
	std::chrono::steady_clock::time_point submitted = std::chrono::steady_clock::now();

	explicit Command( const std::string& input )
	{
		require( input.size() <= 4 * 1024 * 1024, "Command exceeds 4 MiB." );
		request = parseJSON( input );
		op = request.at( "op" ).get< std::string >();
		if( op == "arm" && !request.at( "armed" ).get< bool >() )
		{
			op = "disarm";
			return;
		}
		require( request.at( "revision" ).is_number_unsigned(), "Refresh the current Set." );
		revision = request.at( "revision" ).get< int64_t >();
		if( op == "go" )
			value = request.at( "id" ).get< std::string >();
		else if( op == "apply" )
		{
			const auto& document = request.at( "document" );
			validateDocument( document );
			value = document.dump();
			request = nullptr; // Do not retain a second copy of this Set in the queue.
		}
		else
			require( op == "restore" || op == "arm" || op == "options" || op == "clearRecordings", "Unknown command." );
	}
};
}

struct Core::Impl
{
	mutable std::mutex mutex;//Guards everything the host's threads share with ours.
	Status status;
	std::vector< std::string > log;
	std::string pendingText, pendingPath, pendingCuePort;
	std::vector< std::pair< std::string, std::string > > pendingCues;
	bool hasPendingCues = false;
	bool hasPendingText = false, hasPendingPath = false, hasPendingArmed = false, pendingArmed = false;
	std::atomic< uint16_t > boundPort{ 0 };
	std::atomic< bool > running{ true };
	std::deque< std::shared_ptr< Command > > commands;
	std::atomic< bool > inhibit{ false }; // Stop output even mid-batch on a Disarm.
	bool ending = false; // Guarded by mutex, prevents late re-arming during teardown.
	std::atomic< uint64_t > disarms{ 0 };
	std::shared_ptr< const std::string > webStatus, webSet;

	//Our thread's own.
	lua_State* lua = nullptr;
	std::unique_ptr< ShowTools > tools;
	bool usesDante = false;
	JSON activeDocument;
	std::string fields, extras, history = "[]";
	double nextDiagnostics = 0;
	Socket input = NO_SOCKET, output = NO_SOCKET;
#ifdef _WIN32
	bool winsock = false;
#endif
	std::thread thread;
	std::string notice;//A problem of ours to show instead of the engine's last message.

	static double now()
	{
		return std::chrono::duration< double >( std::chrono::steady_clock::now().time_since_epoch() ).count();
	}

	void say( const std::string& message )
	{
		std::lock_guard< std::mutex > lock( mutex );
		status.message = message;
		// The host may not be drawing (and draining the Fire Log) for a while.
		if( log.size() == 256 )
			log.erase( log.begin() );
		log.push_back( message );
	}

	static int logMessage( lua_State* L )
	{
		auto* self = static_cast< Impl* >( lua_touserdata( L, lua_upvalueindex( 1 ) ) );
		self->say( luaL_checkstring( L, 1 ) );
		return 0;
	}

	/// host.send(address, port, bytes): one UDP datagram; true if it went out.
	static int send( lua_State* L )
	{
		Impl* self = static_cast< Impl* >( lua_touserdata( L, lua_upvalueindex( 1 ) ) );
		size_t size    = 0;
		const char* address = luaL_checkstring( L, 1 );
		lua_Integer port    = luaL_checkinteger( L, 2 );
		const char* bytes   = luaL_checklstring( L, 3, &size );
		sockaddr_in to{};
		to.sin_family = AF_INET;
		to.sin_port   = htons( static_cast< uint16_t >( port ) );
		bool sent     = !self->inhibit && self->output != NO_SOCKET && port > 0 && port < 65536 &&
		                inet_pton( AF_INET, address, &to.sin_addr ) == 1 &&
		                sendto( self->output, bytes, static_cast< int >( size ), 0, reinterpret_cast< sockaddr* >( &to ), sizeof to ) == static_cast< int >( size );
		lua_pushboolean( L, sent );
		return 1;
	}

	bool startLua()
	{
		lua = luaL_newstate();
		if( !lua )
			return false;
		//No io, os or package: the Set is data and the scripts are built in.
		luaL_requiref( lua, LUA_GNAME, luaopen_base, 1 );
		luaL_requiref( lua, LUA_STRLIBNAME, luaopen_string, 1 );
		luaL_requiref( lua, LUA_TABLIBNAME, luaopen_table, 1 );
		luaL_requiref( lua, LUA_MATHLIBNAME, luaopen_math, 1 );
		luaL_requiref( lua, LUA_UTF8LIBNAME, luaopen_utf8, 1 );
		lua_settop( lua, 0 );

		if( luaL_loadbuffer( lua, bootstrap, sizeof bootstrap - 1, "=bootstrap" ) != LUA_OK )
			return false;
		lua_newtable( lua );
		for( const EmbeddedLua& module : embeddedLua )
		{
			std::string chunkName = std::string( "=" ) + module.name;
			if( luaL_loadbuffer( lua, reinterpret_cast< const char* >( module.data ), module.size, chunkName.c_str() ) != LUA_OK )
				return false;
			lua_setfield( lua, -2, module.name );
		}
		if( lua_pcall( lua, 1, 0, 0 ) != LUA_OK )
			return false;
		lua_getglobal( lua, "host" );
		lua_pushlightuserdata( lua, this );
		lua_pushcclosure( lua, &Impl::send, 1 );
		lua_setfield( lua, -2, "send" );
		lua_pushlightuserdata( lua, this );
		lua_pushcclosure( lua, &Impl::logMessage, 1 );
		lua_setfield( lua, -2, "log" );
		lua_pop( lua, 1 );
		return true;
	}

	/// Calls host.<name> with the arguments pushed by `push` (which returns how many).
	template< typename Push >
	bool call( const char* name, int results, Push push )
	{
		lua_getglobal( lua, "host" );
		lua_getfield( lua, -1, name );
		lua_remove( lua, -2 );
		int arguments = push();
		if( lua_pcall( lua, arguments, results, 0 ) == LUA_OK )
			return true;
		const char* error = lua_tostring( lua, -1 );
		notice = std::string( "TrigIT error: " ) + ( error ? error : "?" );
		say( notice );
		lua_pop( lua, 1 );
		return false;
	}

	void openOutput()
	{
#ifdef _WIN32
		WSADATA data;
		winsock = WSAStartup( MAKEWORD( 2, 2 ), &data ) == 0;
		if( !winsock )
			return;
#endif
		int yes = 1;
		output  = socket( AF_INET, SOCK_DGRAM, 0 );
		if( output != NO_SOCKET )
			setsockopt( output, SOL_SOCKET, SO_BROADCAST, reinterpret_cast< const char* >( &yes ), sizeof yes );
	}

	void openInput( uint16_t port )
	{
		//Share the Art-Net port: the host or other software may listen on it too.
		int yes = 1;
		input = socket( AF_INET, SOCK_DGRAM, 0 );
		if( input == NO_SOCKET )
			return;
		setsockopt( input, SOL_SOCKET, SO_REUSEADDR, reinterpret_cast< const char* >( &yes ), sizeof yes );
#ifdef SO_REUSEPORT
		setsockopt( input, SOL_SOCKET, SO_REUSEPORT, reinterpret_cast< const char* >( &yes ), sizeof yes );
#endif
		sockaddr_in address{};
		address.sin_family      = AF_INET;
		address.sin_addr.s_addr = htonl( INADDR_ANY );
		address.sin_port        = htons( port );
		socklen_t length        = sizeof address;
		if( bind( input, reinterpret_cast< sockaddr* >( &address ), sizeof address ) != 0 ||
		    getsockname( input, reinterpret_cast< sockaddr* >( &address ), &length ) != 0 )
		{
			closeSocket( input );
			input = NO_SOCKET;
			return;
		}
		boundPort = ntohs( address.sin_port );
	}

	void applyPending()
	{
		std::string text, path, cuePort;
		std::vector< std::pair< std::string, std::string > > cues;
		bool loadText, loadPath, arm, armed, setCues;
		{
			std::lock_guard< std::mutex > lock( mutex );
			loadText = hasPendingText, loadPath = hasPendingPath, arm = hasPendingArmed, armed = pendingArmed;
			if( arm && armed && ( commands.empty() || commands.front()->op != "disarm" ) )
				inhibit = false;
			text.swap( pendingText );
			path.swap( pendingPath );
			setCues = hasPendingCues;
			cues.swap( pendingCues );
			cuePort.swap( pendingCuePort );
			hasPendingText = hasPendingPath = hasPendingArmed = hasPendingCues = false;
		}
		if( loadText || loadPath || setCues )
			notice.clear();
		if( loadText || loadPath )
		{
			std::string error;
			if( loadPath && !path.empty() )
			{
				try
				{
					std::ifstream file( std::filesystem::u8path( path ), std::ios::binary );
					std::stringstream contents;
					if( file && ( contents << file.rdbuf() ) && !file.bad() )
						text = contents.str(), loadText = true;
				}
				catch( const std::exception& ) {} // Invalid file name or read failure.
				if( !loadText )
					error = "Could not read " + path;
			}
			// Files can contain arbitrary JSON, including literal null metadata.
			// Keep their bytes for the dashboard only after validating UTF-8/JSON.
			if( loadText )
			{
				try
				{
					const auto document = parseJSON( text );
					validateLists( document.at( "set" ) );
					text = document.dump();
				}
				catch( const std::exception& ) { loadText = false; error = "Not a TrigIT Set file"; }
			}
			call( "load", 0, [ & ] {
				if( loadText )
					lua_pushlstring( lua, text.data(), text.size() );
				else
					lua_pushnil( lua );
				if( error.empty() )
					return 1;
				lua_pushstring( lua, error.c_str() );
				return 2;
			} );
		}
		if( setCues )
			call( "setCues", 0, [ & ] {
				lua_createtable( lua, int( cues.size() ), 0 );
				lua_createtable( lua, int( cues.size() ), 0 );
				for( size_t i = 0; i < cues.size(); ++i )
				{
					lua_pushlstring( lua, cues[ i ].first.data(), cues[ i ].first.size() );
					lua_rawseti( lua, -3, lua_Integer( i + 1 ) );
					lua_pushlstring( lua, cues[ i ].second.data(), cues[ i ].second.size() );
					lua_rawseti( lua, -2, lua_Integer( i + 1 ) );
				}
				lua_pushlstring( lua, cuePort.data(), cuePort.size() );
				return 3;
			} );
		if( arm )
			call( "setArmed", 0, [ & ] { lua_pushboolean( lua, armed ); return 1; } );
	}

	// With mutex held. A disarm supersedes even commands already queued.
	void stopOutput()
	{
		inhibit = true;
		++disarms;
		for( auto it = commands.begin(); it != commands.end(); )
		{
			if( ( *it )->op == "arm" || ( *it )->op == "go" )
			{
				( *it )->reply.set_value( reject( "Cancelled by Disarm." ) );
				it = commands.erase( it );
			}
			else
				++it;
		}
	}

	std::string configure( const Command& cmd )
	{
		if( !call( "configuration", 2, [] { return 0; } ) )
			return reject( "Engine unavailable." );
		const auto revision = lua_tointeger( lua, -2 );
		const bool armed = lua_toboolean( lua, -1 ) != 0;
		lua_pop( lua, 2 );
		if( cmd.revision != revision )
			return reject( "The Set has changed. Refresh before continuing." );
		const std::string problem = tools->command( cmd.request, armed );
		if( !problem.empty() )
			return reject( problem );
		const auto& options = tools->options();
		usesDante = options.at( "source" ) != "artnet";
		nextDiagnostics = 0;
		if( !call( "options", 0, [ & ] {
			lua_pushstring( lua, options.at( "source" ).get_ref< const std::string& >().c_str() );
			lua_pushinteger( lua, options.at( "offset" ).get< int >() );
			lua_pushboolean( lua, options.at( "rehearsal" ).get< bool >() );
			lua_pushboolean( lua, tools->locked() );
			lua_pushboolean( lua, tools->recording() );
			lua_pushboolean( lua, cmd.op == "clearRecordings" );
			return 6;
		} ) )
			return reject( "Engine rejected settings." );
		return OK;
	}

	// One ordinary command per turn, so HTTP traffic cannot starve timecode.
	void applyCommand()
	{
		std::shared_ptr< Command > cmd;
		{
			std::lock_guard< std::mutex > lock( mutex );
			if( commands.empty() )
				return;
			cmd = commands.front();
			commands.pop_front();
		}
		const auto age = std::chrono::steady_clock::now() - cmd->submitted;
		if( cmd->op != "disarm" && age > std::chrono::milliseconds( 500 ) )
		{
			cmd->reply.set_value( reject( "Command expired." ) );
			return;
		}
		std::string result;
		if( cmd->op == "options" || cmd->op == "clearRecordings" )
			result = configure( *cmd );
		else if( call( "command", 1, [ & ] {
			lua_pushstring( lua, cmd->op.c_str() );
			lua_pushinteger( lua, cmd->revision );
			lua_pushlstring( lua, cmd->value.data(), cmd->value.size() );
			return 3;
		} ) )
		{
			result = lua_isnil( lua, -1 ) ? OK : reject( lua_tostring( lua, -1 ) );
			lua_pop( lua, 1 );
		}
		else
			result = reject( "Engine rejected command." );
		if( cmd->op == "arm" && result == OK )
		{
			std::lock_guard< std::mutex > lock( mutex );
			if( !ending && !hasPendingArmed && ( commands.empty() || commands.front()->op != "disarm" ) )
				inhibit = false;
		}
		publishStatus();
		cmd->reply.set_value( std::move( result ) );
	}

	void publishStatus()
	{
		const bool unavailable = input == NO_SOCKET && !usesDante;
		if( !call( "status", 10, [ & ] {
			lua_pushboolean( lua, unavailable );
			if( notice.empty() )
				return 1;
			lua_pushstring( lua, notice.c_str() );
			return 2;
		} ) )
			return;
		Status next;
		next.playhead = lua_tostring( lua, -10 );
		next.song     = lua_tostring( lua, -9 );
		next.armed    = lua_toboolean( lua, -8 ) != 0;
		next.rehearsal = tools->options().at( "rehearsal" ).get< bool >();
		next.alert    = unavailable ? "portUnavailable" : lua_tostring( lua, -7 );
		next.message  = notice.empty() ? lua_tostring( lua, -6 ) : notice;
		next.armRevision = static_cast< uint64_t >( lua_tointeger( lua, -5 ) );
		std::shared_ptr< const std::string > snapshot, document;
		bool update = false;
		if( const auto* value = lua_tostring( lua, -4 ) )
		{
			fields = value;
			update = true;
		}
		if( const auto* value = lua_tostring( lua, -3 ) )
		{
			document = std::make_shared< std::string >( value );
			auto parsed = JSON::parse( *document, nullptr, false );
			if( parsed.contains( "document" ) )
				activeDocument = std::move( parsed[ "document" ] );
			nextDiagnostics = 0;
		}
		if( const auto* value = lua_tostring( lua, -2 ) )
			history = value;
		const bool live = lua_toboolean( lua, -1 ) != 0;
		lua_pop( lua, 10 );
		tools->capture( next.playhead, live && !next.armed );
		// Encode recordings, diagnostics and options at dashboard poll speed.
		// Keep them separate from live fields and the log to avoid re-parsing
		// the entire Set or a long take for every frame.
		const double at = now();
		if( at >= nextDiagnostics )
		{
			nextDiagnostics = at + 0.1;
			JSON info;
			tools->enrich( info, activeDocument );
			auto encoded = info.dump( -1, ' ', false, JSON::error_handler_t::replace );
			if( extras != encoded )
			{
				extras = std::move( encoded );
				update = true;
			}
		}
		if( update && !fields.empty() )
		{
			auto joined = std::make_shared< std::string >();
			joined->reserve( fields.size() + history.size() + extras.size() + 16 );
			joined->append( fields, 0, fields.size() - 1 ).append( ",\"history\":" ).append( history ).append( "," ).append( extras, 1 );
			snapshot = std::move( joined );
		}
		std::lock_guard< std::mutex > lock( mutex );
		status = std::move( next );
		if( snapshot )
			webStatus.swap( snapshot );
		if( document )
			webSet.swap( document );
	}

	void run( uint16_t port )
	{
		openOutput();
		openInput( port );
		if( !startLua() )
		{
			const char* error = lua ? lua_tostring( lua, -1 ) : nullptr;
			say( std::string( "TrigIT could not start: " ) + ( error ? error : "out of memory" ) );
			return;
		}
		const auto portError = "Art-Net port " + std::to_string( port ) + " could not be opened";
		if( input == NO_SOCKET )
			say( portError );
		tools = std::make_unique< ShowTools >();
		// Different initial revisions invalidate stale tabs after a plugin reload.
		call( "start", 0, [ & ] {
			lua_pushinteger( lua, static_cast< lua_Integer >( now() * 1000000 ) & 0xFFFFFFFFFFFFLL );
			return 1;
		} );
		publishStatus();
		char buffer[ 1500 ];
		double nextTick = now();
		double retryAt = nextTick + 1.0;
		while( running )
		{
			int size = 0;
			if( input != NO_SOCKET )
			{
#ifdef _WIN32
				fd_set set;
				FD_ZERO( &set );
				FD_SET( input, &set );
				timeval timeout{ 0, TICK_MILLISECONDS * 1000 };
				if( select( 0, &set, nullptr, nullptr, &timeout ) > 0 )
#else
				// Media hosts can have more open files than FD_SETSIZE.
				pollfd fd{ input, POLLIN, 0 };
				if( poll( &fd, 1, TICK_MILLISECONDS ) > 0 && ( fd.revents & POLLIN ) )
#endif
					size = static_cast< int >( recv( input, buffer, sizeof buffer, 0 ) );
			}
			else
				std::this_thread::sleep_for( std::chrono::milliseconds( TICK_MILLISECONDS ) );
			if( !running )
				break;
			// A Disarm or file clear while waiting must precede this packet.
			applyPending();
			applyCommand();
			const double at = now();
			// DMX packets can keep this socket continuously readable.
			if( at >= nextTick )
			{
				tools->poll( at, [ & ]( const std::string& packet ) {
					call( "packet", 0, [ & ] {
						lua_pushlstring( lua, packet.data(), packet.size() );
						lua_pushnumber( lua, at );
						lua_pushliteral( lua, "dante" );
						return 3;
					} );
				} );
				call( "tick", 0, [ & ] { lua_pushnumber( lua, at ); return 1; } );
				nextTick = at + TICK_MILLISECONDS / 1000.0;
			}
			if( size > 0 )
				call( "packet", 0, [ & ] { lua_pushlstring( lua, buffer, size ); lua_pushnumber( lua, at ); return 2; } );
			if( input == NO_SOCKET )
			{
				if( !usesDante )
					notice = portError;
				else if( notice == portError )
					notice.clear();
				if( at >= retryAt )
				{
					retryAt = at + 1.0;
					openInput( port );
					if( input != NO_SOCKET )
					{
						notice.clear();
						say( "Listening on Art-Net port " + std::to_string( port ) );
					}
				}
			}
			publishStatus();
		}
		tools.reset();
	}
};

std::shared_ptr< Core > Core::shared()
{
	static std::mutex mutex;
	static std::weak_ptr< Core > existing;
	std::lock_guard< std::mutex > lock( mutex );
	std::shared_ptr< Core > core = existing.lock();
	if( !core )
		existing = core = std::make_shared< Core >();
	return core;
}

Core::Core( uint16_t port ) :
	impl( new Impl )
{
	impl->thread = std::thread( [ this, port ] { impl->run( port ); } );
}

Core::~Core()
{
	impl->running = false;
	impl->thread.join();
	if( impl->lua )
		lua_close( impl->lua );
	if( impl->input != NO_SOCKET )
		closeSocket( impl->input );
	if( impl->output != NO_SOCKET )
		closeSocket( impl->output );
#ifdef _WIN32
	if( impl->winsock )
		WSACleanup();
#endif
}

void Core::loadSetFile( const std::string& path )
{
	std::lock_guard< std::mutex > lock( impl->mutex );
	impl->pendingPath = path, impl->hasPendingPath = true;
	impl->hasPendingText = false;
}

void Core::loadSetText( const std::string& json )
{
	std::lock_guard< std::mutex > lock( impl->mutex );
	impl->pendingText = json, impl->hasPendingText = true;
	impl->hasPendingPath = false;
}

void Core::setCues( const std::vector< std::pair< std::string, std::string > >& cues, const std::string& oscPort )
{
	std::lock_guard< std::mutex > lock( impl->mutex );
	impl->pendingCues = cues, impl->pendingCuePort = oscPort, impl->hasPendingCues = true;
}

void Core::setArmed( bool armed )
{
	std::lock_guard< std::mutex > lock( impl->mutex );
	if( impl->ending && armed )
		return;
	if( !armed )
		impl->stopOutput();
	impl->pendingArmed = armed, impl->hasPendingArmed = true;
}

void Core::endSession()
{
	std::lock_guard< std::mutex > lock( impl->mutex );
	impl->ending = true;
	impl->stopOutput();
	impl->pendingArmed = false;
	impl->hasPendingArmed = true;
}

std::string Core::dashboardStatus() const
{
	std::shared_ptr< const std::string > snapshot;
	{
		std::lock_guard< std::mutex > lock( impl->mutex );
		snapshot = impl->webStatus;
	}
	return snapshot ? *snapshot : reject( "Engine starting." );
}

std::string Core::dashboardSet() const
{
	std::shared_ptr< const std::string > document;
	{
		std::lock_guard< std::mutex > lock( impl->mutex );
		document = impl->webSet;
	}
	return document ? *document : reject( "Engine starting." );
}

std::string Core::dashboardCommand( const std::string& input )
{
	const uint64_t before = impl->disarms;
	std::shared_ptr< Command > command;
	try { command = std::make_shared< Command >( input ); }
	catch( const std::invalid_argument& error ) { return reject( error.what() ); }
	catch( const std::exception& ) { return reject( "Malformed command or missing Set fields." ); }
	auto result = command->result;
	{
		std::lock_guard< std::mutex > lock( impl->mutex );
		if( command->op == "disarm" )
		{
			impl->stopOutput();
			impl->hasPendingArmed = false;
			if( !impl->commands.empty() && impl->commands.front()->op == "disarm" )
				result = impl->commands.front()->result;
			else
				impl->commands.push_front( command );
		}
		else
		{
			if( impl->ending )
				return reject( "Dashboard session ended." );
			if( ( command->op == "arm" || command->op == "go" ) && before != impl->disarms )
				return reject( "Cancelled by Disarm." );
			if( impl->commands.size() >= 8 || ( !impl->commands.empty() && impl->commands.front()->op == "disarm" ) )
				return reject( "Engine busy. Try again." );
			impl->commands.push_back( command );
		}
	}
	if( result.wait_for( std::chrono::milliseconds( 1500 ) ) != std::future_status::ready )
		return reject( "Engine unavailable." );
	return result.get();
}

Status Core::status( std::vector< std::string >* log ) const
{
	std::lock_guard< std::mutex > lock( impl->mutex );
	if( log )
	{
		log->clear();
		log->swap( impl->log );
	}
	return impl->status;
}

uint16_t Core::port() const
{
	return impl->boundPort;
}
}
