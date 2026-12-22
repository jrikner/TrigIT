// SPDX-License-Identifier: GPL-3.0-or-later
#include "TrigITCore.h"
#include "EmbeddedLua.h"

#include <atomic>
#include <chrono>
#include <deque>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <sstream>
#include <thread>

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
/// Log lines kept while nobody takes them; the oldest go first.
static const size_t MAX_LOG_LINES = 500;

static const char bootstrap[] = R"(
local chunks, loaded = ..., {}
function require(name)
    if loaded[name] == nil then loaded[name] = assert(chunks[name], name)() end
    return loaded[name]
end
host = require("host")
)";

struct Core::Impl
{
	mutable std::mutex mutex;//Guards everything the host's threads share with ours.
	Status status;
	std::deque< std::string > log;
	std::string pendingText, pendingPath, pendingCuePort;
	std::vector< std::pair< std::string, std::string > > pendingCues;
	bool hasPendingCues = false;
	bool hasPendingText = false, hasPendingPath = false, hasPendingArmed = false, pendingArmed = false;
	std::atomic< uint16_t > boundPort{ 0 };
	std::atomic< bool > running{ true };

	//Our thread's own.
	lua_State* lua = nullptr;
	Socket input = NO_SOCKET, output = NO_SOCKET;
	std::thread thread;
	std::string notice;//A problem of ours to show instead of the engine's last message.

	static double now()
	{
		return std::chrono::duration< double >( std::chrono::steady_clock::now().time_since_epoch() ).count();
	}

	/// With `mutex` held.
	void addToLog( const std::string& line )
	{
		log.push_back( line );
		if( log.size() > MAX_LOG_LINES )
			log.pop_front();
	}

	void say( const std::string& message )
	{
		std::lock_guard< std::mutex > lock( mutex );
		status.message = message;
		addToLog( message );
	}

	/// Shows a problem of ours, and logs it once however often it repeats.
	void setNotice( const std::string& text )
	{
		if( text == notice )
			return;
		notice = text;
		std::lock_guard< std::mutex > lock( mutex );
		addToLog( notice );
	}

	/// Waits up to a tick for a datagram on `input`; true if one is there.
	bool waitForPacket()
	{
#ifdef _WIN32
		fd_set set;
		FD_ZERO( &set );
		FD_SET( input, &set );
		timeval timeout{ 0, TICK_MILLISECONDS * 1000 };
		return select( 0, &set, nullptr, nullptr, &timeout ) > 0;
#else
		//Not select: the host may have over 1024 files open, and FD_SET would write out of bounds.
		pollfd waiting{ input, POLLIN, 0 };
		return poll( &waiting, 1, TICK_MILLISECONDS ) > 0;
#endif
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
		bool sent     = self->output != NO_SOCKET && port > 0 && port < 65536 &&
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
		luaL_requiref( lua, LUA_UTF8LIBNAME, luaopen_utf8, 1 );//json.lua decodes \u escapes with it.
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
		setNotice( std::string( "TrigIT error: " ) + ( error ? error : "?" ) );
		lua_pop( lua, 1 );
		return false;
	}

	void openSockets( uint16_t port )
	{
#ifdef _WIN32
		WSADATA data;
		WSAStartup( MAKEWORD( 2, 2 ), &data );
#endif
		int yes = 1;
		output  = socket( AF_INET, SOCK_DGRAM, 0 );
		if( output != NO_SOCKET )
			setsockopt( output, SOL_SOCKET, SO_BROADCAST, reinterpret_cast< const char* >( &yes ), sizeof yes );

		//Share the Art-Net port: the host or other software may listen on it too.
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
			text.swap( pendingText );
			path.swap( pendingPath );
			setCues = hasPendingCues;
			cues.swap( pendingCues );
			cuePort.swap( pendingCuePort );
			hasPendingText = hasPendingPath = hasPendingArmed = hasPendingCues = false;
		}
		if( loadText || loadPath || setCues )
			notice.clear();
		if( loadPath && path.empty() )
			call( "unload", 0, [] { return 0; } );
		else if( loadPath )
		{
#ifdef _WIN32
			//The path is UTF-8; a plain string would be read in the system's code page.
			std::ifstream file( std::filesystem::u8path( path ), std::ios::binary );
#else
			std::ifstream file( path, std::ios::binary );
#endif
			std::stringstream contents;
			contents << file.rdbuf();
			if( file )
				text = contents.str(), loadText = true;
			else
				setNotice( "Could not read " + path );
		}
		if( loadText && call( "load", 1, [ & ] { lua_pushlstring( lua, text.data(), text.size() ); return 1; } ) )
			lua_pop( lua, 1 );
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

	void publishStatus()
	{
		if( !call( "status", 5, [] { return 0; } ) )
			return;
		Status next;
		next.playhead = lua_tostring( lua, -5 );
		next.song     = lua_tostring( lua, -4 );
		next.armed    = lua_toboolean( lua, -3 ) != 0;
		next.alert    = lua_tostring( lua, -2 );
		next.message  = notice.empty() ? lua_tostring( lua, -1 ) : notice;
		lua_pop( lua, 5 );
		std::vector< std::string > lines;
		if( call( "takeLog", 1, [] { return 0; } ) )
		{
			lua_Integer count = luaL_len( lua, -1 );
			for( lua_Integer i = 1; i <= count; ++i )
			{
				if( lua_rawgeti( lua, -1, i ) == LUA_TSTRING )
					lines.push_back( lua_tostring( lua, -1 ) );
				lua_pop( lua, 1 );
			}
			lua_pop( lua, 1 );
		}
		std::lock_guard< std::mutex > lock( mutex );
		status = std::move( next );
		for( const std::string& line : lines )
			addToLog( line );
	}

	void run( uint16_t port )
	{
		openSockets( port );
		if( !startLua() )
		{
			const char* error = lua ? lua_tostring( lua, -1 ) : nullptr;
			say( std::string( "TrigIT could not start: " ) + ( error ? error : "out of memory" ) );
			return;
		}
		bool listening = input != NO_SOCKET;
		char buffer[ 1500 ];
		double lastTick = 0.0;
		while( running )
		{
			applyPending();
			if( listening )
			{
				if( waitForPacket() )
				{
					sockaddr_in from{};
					socklen_t fromSize = sizeof from;
					int size  = static_cast< int >( recvfrom( input, buffer, sizeof buffer, 0, reinterpret_cast< sockaddr* >( &from ), &fromSize ) );
					double at = now();
					if( size > 0 )
						call( "packet", 0, [ & ] { lua_pushlstring( lua, buffer, size ); lua_pushnumber( lua, at ); lua_pushinteger( lua, ntohl( from.sin_addr.s_addr ) ); return 3; } );
				}
			}
			else
				std::this_thread::sleep_for( std::chrono::milliseconds( TICK_MILLISECONDS ) );
			//By the clock, not only when the port is quiet: other Art-Net traffic
			//(ArtDmx) can arrive faster than a tick, and must not hide a Stop.
			double time = now();
			if( time - lastTick >= TICK_MILLISECONDS / 1000.0 )
			{
				lastTick = time;
				call( "tick", 0, [ & ] { lua_pushnumber( lua, time ); return 1; } );
			}
			if( !listening && notice.empty() )
				setNotice( "Art-Net port " + std::to_string( port ) + " could not be opened" );
			publishStatus();
		}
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
}

void Core::loadSetFile( const std::string& path )
{
	std::lock_guard< std::mutex > lock( impl->mutex );
	impl->pendingPath = path, impl->hasPendingPath = true;
}

void Core::loadSetText( const std::string& json )
{
	std::lock_guard< std::mutex > lock( impl->mutex );
	impl->pendingText = json, impl->hasPendingText = true;
}

void Core::setCues( const std::vector< std::pair< std::string, std::string > >& cues, const std::string& oscPort )
{
	std::lock_guard< std::mutex > lock( impl->mutex );
	impl->pendingCues = cues, impl->pendingCuePort = oscPort, impl->hasPendingCues = true;
}

void Core::setArmed( bool armed )
{
	std::lock_guard< std::mutex > lock( impl->mutex );
	impl->pendingArmed = armed, impl->hasPendingArmed = true;
}

Status Core::status() const
{
	std::lock_guard< std::mutex > lock( impl->mutex );
	return impl->status;
}

std::vector< std::string > Core::takeLog()
{
	std::lock_guard< std::mutex > lock( impl->mutex );
	std::vector< std::string > lines( impl->log.begin(), impl->log.end() );
	impl->log.clear();
	return lines;
}

uint16_t Core::port() const
{
	return impl->boundPort;
}
}
