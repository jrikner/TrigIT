// SPDX-License-Identifier: GPL-3.0-or-later
#include "Feedback.h"

#include <algorithm>
#include <array>
#include <charconv>
#include <cmath>
#include <cstring>
#include <map>
#include <set>
#include <string_view>
#include <utility>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
#ifdef __APPLE__
#include <libproc.h>
#else
#include <fstream>
#include <sstream>
#endif
#endif

namespace trigit
{
namespace
{
#ifdef _WIN32
using Socket = SOCKET;
constexpr Socket invalid = INVALID_SOCKET;
void closeSocket( Socket socket ) { closesocket( socket ); }
#else
using Socket = int;
constexpr Socket invalid = -1;
void closeSocket( Socket socket ) { close( socket ); }
#endif

bool makeNonblocking( Socket socket )
{
#ifdef _WIN32
	int yes = 1;
	u_long mode = 1;
	return setsockopt( socket, SOL_SOCKET, SO_EXCLUSIVEADDRUSE, reinterpret_cast< const char* >( &yes ), sizeof yes ) == 0 &&
	       ioctlsocket( socket, FIONBIO, &mode ) == 0;
#else
	return fcntl( socket, F_SETFD, FD_CLOEXEC ) == 0 && fcntl( socket, F_SETFL, O_NONBLOCK ) == 0;
#endif
}

uint32_t readWord( const char* bytes )
{
	uint32_t word;
	std::memcpy( &word, bytes, sizeof word );
	return ntohl( word );
}

int press( std::string_view message )
{
	constexpr std::string_view prefix = "/composition/columns/";
	constexpr std::string_view suffix = "/connect";
	size_t end = message.find( '\0' );
	if( end == message.npos || end <= prefix.size() + suffix.size() ||
	    message.substr( 0, prefix.size() ) != prefix || message.substr( end - suffix.size(), suffix.size() ) != suffix )
		return 0;
	int column = 0;
	const char* last = message.data() + end - suffix.size();
	auto parsed = std::from_chars( message.data() + prefix.size(), last, column );
	if( parsed.ec != std::errc{} || parsed.ptr != last || column <= 0 )
		return 0;

	size_t tags = ( end + 4 ) & ~size_t( 3 );
	for( size_t i = end; i < tags; ++i )
		if( message[ i ] != '\0' )
			return 0;
	message.remove_prefix( tags );
	if( message == std::string_view( ",T\0\0", 4 ) )
		return column;
	if( message.size() != 8 || message[ 0 ] != ',' || message[ 2 ] || message[ 3 ] )
		return 0;
	auto word = readWord( message.data() + 4 );
	if( message[ 1 ] == 'i' )
		return word > 0 && word <= INT32_MAX ? column : 0;
	if( message[ 1 ] == 'f' )
	{
		float value;
		std::memcpy( &value, &word, sizeof value );
		return std::isfinite( value ) && value > 0 ? column : 0;
	}
	return 0;
}

// OSC 1.0 bundle lengths and numbers are big-endian. Bound work per tick
// and discard a malformed bundle as a unit, including any earlier presses.
bool decode( std::string_view packet, std::vector< int >& columns, int& budget, int depth = 0 )
{
	if( packet.empty() || packet.size() % 4 || depth > 8 || --budget < 0 )
		return false;
	if( packet.substr( 0, 8 ) != std::string_view( "#bundle\0", 8 ) )
	{
		int column = press( packet );
		if( column && std::find( columns.begin(), columns.end(), column ) == columns.end() )
			columns.push_back( column );
		return true;
	}
	if( packet.size() < 16 )
		return false;
	packet.remove_prefix( 16 ); // Bundle header and timetag. Record the incoming playhead.
	while( !packet.empty() )
	{
		auto size = readWord( packet.data() );
		packet.remove_prefix( 4 );
		if( size > packet.size() || !decode( packet.substr( 0, size ), columns, budget, depth + 1 ) )
			return false;
		packet.remove_prefix( size );
	}
	return true;
}

using Listeners = std::map< uint16_t, std::set< std::string > >;

#if defined( __APPLE__ ) || defined( _WIN32 )
std::string owner( uint32_t pid )
{
	std::string name;
#ifdef __APPLE__
	char buffer[ 256 ] = {};
	if( proc_name( int( pid ), buffer, sizeof buffer ) > 0 )
		name = buffer;
#else
	HANDLE process = OpenProcess( PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid );
	if( process )
	{
		char path[ MAX_PATH ];
		DWORD size = sizeof path;
		if( QueryFullProcessImageNameA( process, 0, path, &size ) )
		{
			name.assign( path, size );
			name.erase( 0, name.find_last_of( "\\/" ) + 1 );
		}
		CloseHandle( process );
	}
#endif
	// Process names can be truncated or in the Windows local code page.
	for( auto& ch : name )
		if( static_cast< unsigned char >( ch ) < 32 || static_cast< unsigned char >( ch ) > 126 )
			ch = '?';
	return ( name.empty() ? "" : name + " " ) + "(PID " + std::to_string( pid ) + ")";
}
#endif

bool relevant( uint16_t port, uint32_t address )
{
	// Art-Net can listen on a specific NIC. A loopback OSC Destination needs
	// an IPv4 wildcard or loopback binding.
	return port == 6454 || address == INADDR_ANY || ntohl( address ) == INADDR_LOOPBACK;
}

// Passive snapshots only. Permissions can hide processes and a UDP binding
// alone cannot establish that the receiver understands OSC.
bool inspect( Listeners& ports )
{
#ifdef __APPLE__
	std::vector< pid_t > pids( 8192 );
	int bytes = proc_listpids( PROC_UID_ONLY, getuid(), pids.data(), int( pids.size() * sizeof( pid_t ) ) );
	if( bytes <= 0 )
		return false;
	std::vector< proc_fdinfo > fds( 8192 );
	for( int i = 0; i < bytes / int( sizeof( pid_t ) ); ++i )
	{
		auto pid = pids[ i ];
		int count = proc_pidinfo( pid, PROC_PIDLISTFDS, 0, fds.data(), int( fds.size() * sizeof( proc_fdinfo ) ) );
		for( int j = 0; j < count / int( sizeof( proc_fdinfo ) ); ++j )
		{
			if( fds[ j ].proc_fdtype != PROX_FDTYPE_SOCKET )
				continue;
			socket_fdinfo info{};
			if( proc_pidfdinfo( pid, fds[ j ].proc_fd, PROC_PIDFDSOCKETINFO, &info, sizeof info ) != sizeof info )
				continue;
			const auto& sock = info.psi;
			if( sock.soi_kind != SOCKINFO_IN || sock.soi_protocol != IPPROTO_UDP )
				continue;
			// An AF_INET6 wildcard socket may own the IPv4 port too.
			const auto& in = sock.soi_proto.pri_in;
			if( !( in.insi_vflag & INI_IPV4 ) )
				continue;
			auto found = ports.find( ntohs( uint16_t( in.insi_lport ) ) );
			if( found != ports.end() && !in.insi_fport && relevant( found->first, in.insi_laddr.ina_46.i46a_addr4.s_addr ) )
				found->second.insert( owner( pid ) );
		}
	}
	return true;
#elif defined( _WIN32 )
	DWORD size = 0;
	if( GetExtendedUdpTable( nullptr, &size, FALSE, AF_INET, UDP_TABLE_OWNER_PID, 0 ) != ERROR_INSUFFICIENT_BUFFER )
		return false;
	// Socket churn between the size query and the snapshot can grow the
	// table. Retry with the updated size, keeping the diagnostic bounded.
	std::vector< unsigned char > buffer;
	DWORD result = ERROR_INSUFFICIENT_BUFFER;
	for( int attempt = 0; attempt < 3 && result == ERROR_INSUFFICIENT_BUFFER; ++attempt )
	{
		buffer.resize( size );
		result = GetExtendedUdpTable( buffer.data(), &size, FALSE, AF_INET, UDP_TABLE_OWNER_PID, 0 );
	}
	if( result != NO_ERROR || buffer.size() < sizeof( DWORD ) )
		return false;
	auto table = reinterpret_cast< const MIB_UDPTABLE_OWNER_PID* >( buffer.data() );
	for( DWORD i = 0; i < table->dwNumEntries; ++i )
	{
		const auto& row = table->table[ i ];
		auto found = ports.find( ntohs( uint16_t( row.dwLocalPort ) ) );
		if( found != ports.end() && relevant( found->first, row.dwLocalAddr ) )
			found->second.insert( owner( row.dwOwningPid ) );
	}
	return true;
#else
	std::ifstream file( "/proc/net/udp" );
	std::string line;
	if( !std::getline( file, line ) )
		return false;
	while( std::getline( file, line ) )
	{
		std::istringstream row( line );
		std::string index, remote;
		uint32_t address;
		uint16_t port;
		char colon;
		if( !( row >> index >> std::hex >> address >> colon >> port >> remote ) ||
		    colon != ':' || remote != "00000000:0000" )
			continue;
		auto found = ports.find( port );
		if( found != ports.end() && relevant( port, address ) )
			found->second.insert( "UDP listener present" );
	}
	return true;
#endif
}
}

struct Feedback::Impl
{
	Socket socket = invalid;
	uint16_t port = 0;
	std::array< char, 65536 > packet;
#ifdef _WIN32
	WSADATA data;
	bool started = WSAStartup( MAKEWORD( 2, 2 ), &data ) == 0;
#endif

	~Impl()
	{
		if( socket != invalid )
			closeSocket( socket );
#ifdef _WIN32
		if( started )
			WSACleanup();
#endif
	}
};

Feedback::Feedback() : impl( std::make_unique< Impl >() ) {}
Feedback::~Feedback() = default;

bool Feedback::listen( uint16_t port )
{
	if( impl->port == port )
		return true;
	Socket next = invalid;
	if( port )
	{
		next = socket( AF_INET, SOCK_DGRAM, IPPROTO_UDP );
		if( next == invalid )
			return false;
		sockaddr_in address{};
		address.sin_family = AF_INET;
		address.sin_port = htons( port );
		address.sin_addr.s_addr = htonl( INADDR_LOOPBACK );
		if( !makeNonblocking( next ) || bind( next, reinterpret_cast< sockaddr* >( &address ), sizeof address ) != 0 )
		{
			closeSocket( next );
			return false;
		}
	}
	if( impl->socket != invalid )
		closeSocket( impl->socket );
	impl->socket = next;
	impl->port = port;
	return true;
}

std::vector< int > Feedback::drain()
{
	std::vector< int > result, columns;
	if( impl->socket == invalid )
		return result;
	int budget = 512;
	for( int i = 0; i < 32 && budget > 0; ++i )
	{
		auto length = recv( impl->socket, impl->packet.data(), int( impl->packet.size() ), 0 );
		if( length < 0 )
			break;
		columns.clear();
		if( decode( { impl->packet.data(), size_t( length ) }, columns, budget ) )
			result.insert( result.end(), columns.begin(), columns.end() );
	}
	return result;
}

std::vector< std::string > Feedback::diagnose( const std::vector< uint16_t >& ports )
{
	Listeners listeners;
	for( auto port : ports )
		if( port )
			listeners[ port ];
	std::vector< std::string > result;
	if( listeners.empty() )
		return result;
	bool available = inspect( listeners );
	for( const auto& entry : listeners )
	{
		std::string summary = "UDP " + std::to_string( entry.first ) + " - ";
		if( entry.second.empty() )
			summary += !available ? "check unavailable" : "no visible IPv4 listener";
		for( auto it = entry.second.begin(); it != entry.second.end(); ++it )
			summary += ( it == entry.second.begin() ? "" : ", " ) + *it;
		result.push_back( std::move( summary ) );
	}
	return result;
}
}
