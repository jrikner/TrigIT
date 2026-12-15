// SPDX-License-Identifier: GPL-3.0-or-later
#include "TrigITCore.h"
#include "EmbeddedLua.h"

#include <atomic>
#include <chrono>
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
	std::vector< std::string > log;
	std::string pendingText, pendingPath, pendingCuePort;
	std::vector< std::pair< std::string, std::string > > pendingCues;
	bool hasPendingCues = false;
	bool hasPendingText = false, hasPendingPath = false, hasPendingArmed = false, pendingArmed = false;
	std::atomic< uint16_t > boundPort{ 0 };
	std::atomic< bool > running{ true };

	//Our thread's own.
	lua_State* lua = nullptr;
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

	void publishStatus()
	{
		if( !call( "status", 5, [] { return 0; } ) )
			return;
		Status next;
		next.playhead = lua_tostring( lua, -5 );
		next.song     = lua_tostring( lua, -4 );
		next.armed    = lua_toboolean( lua, -3 ) != 0;
		next.alert    = input == NO_SOCKET ? "portUnavailable" : lua_tostring( lua, -2 );
		next.message  = notice.empty() ? lua_tostring( lua, -1 ) : notice;
		lua_pop( lua, 5 );
		std::lock_guard< std::mutex > lock( mutex );
		status = std::move( next );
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
			const double at = now();
			// DMX packets can keep this socket continuously readable.
			if( at >= nextTick )
			{
				call( "tick", 0, [ & ] { lua_pushnumber( lua, at ); return 1; } );
				nextTick = at + TICK_MILLISECONDS / 1000.0;
			}
			if( size > 0 )
				call( "packet", 0, [ & ] { lua_pushlstring( lua, buffer, size ); lua_pushnumber( lua, at ); return 2; } );
			if( input == NO_SOCKET )
			{
				notice = portError;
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
	impl->pendingArmed = armed, impl->hasPendingArmed = true;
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
