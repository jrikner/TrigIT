// SPDX-License-Identifier: GPL-3.0-or-later
// OSC 1.0 wire-format examples, sent only to our ephemeral loopback socket.
#include "Feedback.h"

#include <chrono>
#include <cstdio>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
using Socket = SOCKET;
constexpr Socket invalid = INVALID_SOCKET;
using AddressLength = int;
#else
#include <arpa/inet.h>
#include <sys/socket.h>
#include <unistd.h>
using Socket = int;
constexpr Socket invalid = -1;
using AddressLength = socklen_t;
#endif

namespace
{
void check( bool ok, const char* message )
{
	if( !ok )
		throw std::runtime_error( message );
	std::printf( "ok   %s\n", message );
}

sockaddr_in loopback( uint16_t port )
{
	sockaddr_in address{};
	address.sin_family = AF_INET;
	address.sin_addr.s_addr = htonl( INADDR_LOOPBACK );
	address.sin_port = htons( port );
	return address;
}

struct BoundSocket
{
	Socket fd;
	uint16_t port;

	BoundSocket()
	{
		fd = socket( AF_INET, SOCK_DGRAM, IPPROTO_UDP );
		auto address = loopback( 0 );
		AddressLength length = sizeof address;
		if( fd == invalid || bind( fd, reinterpret_cast< sockaddr* >( &address ), length ) != 0 ||
		    getsockname( fd, reinterpret_cast< sockaddr* >( &address ), &length ) != 0 )
			throw std::runtime_error( "Could not bind test socket" );
		port = ntohs( address.sin_port );
	}

	void send( uint16_t target, const std::string& data )
	{
		auto to = loopback( target );
		auto n = sendto( fd, data.data(), int( data.size() ), 0, reinterpret_cast< sockaddr* >( &to ), sizeof to );
		if( n != int( data.size() ) )
			throw std::runtime_error( "Loopback UDP send failed" );
	}

	~BoundSocket()
	{
#ifdef _WIN32
		closesocket( fd );
#else
		close( fd );
#endif
	}
};

std::string word( uint32_t value )
{
	auto bytes = htonl( value );
	return std::string( reinterpret_cast< char* >( &bytes ), 4 );
}

std::string message( std::string column, char type = 'i', uint32_t value = 1 )
{
	auto packet = "/composition/columns/" + column + "/connect";
	packet.resize( ( packet.size() + 4 ) & ~size_t( 3 ), '\0' );
	packet.append( { ',', type, 0, 0 } );
	if( type != 'T' && type != 'F' )
		packet += word( value );
	return packet;
}

std::string bundle( const std::vector< std::string >& children )
{
	std::string packet( "#bundle\0\0\0\0\0\0\0\0\1", 16 );
	for( const auto& child : children )
		packet += word( uint32_t( child.size() ) ) + child;
	return packet;
}

std::vector< int > receive( trigit::Feedback& receiver, size_t count )
{
	std::vector< int > result;
	for( int i = 0; i < 250 && result.size() < count; ++i )
	{
		auto next = receiver.drain();
		result.insert( result.end(), next.begin(), next.end() );
		if( next.empty() )
			std::this_thread::sleep_for( std::chrono::milliseconds( 2 ) );
	}
	return result;
}

#ifdef __APPLE__
// Logic Pro and other macOS apps can own an IPv4 port through a dual-stack
// socket. Use a mapped loopback address so no physical interface is exposed.
void testDualStack()
{
	auto fd = socket( AF_INET6, SOCK_DGRAM, IPPROTO_UDP );
	int zero = 0;
	sockaddr_in6 address{};
	address.sin6_family = AF_INET6;
	inet_pton( AF_INET6, "::ffff:127.0.0.1", &address.sin6_addr );
	socklen_t size = sizeof address;
	if( fd < 0 || setsockopt( fd, IPPROTO_IPV6, IPV6_V6ONLY, &zero, sizeof zero ) != 0 ||
	    bind( fd, reinterpret_cast< sockaddr* >( &address ), size ) != 0 ||
	    getsockname( fd, reinterpret_cast< sockaddr* >( &address ), &size ) != 0 )
		throw std::runtime_error( "Could not bind dual-stack loopback socket" );
	auto report = trigit::Feedback::diagnose( { ntohs( address.sin6_port ) } );
	close( fd );
	check( report.size() == 1 && report[ 0 ].find( "PID " + std::to_string( getpid() ) ) != std::string::npos,
	       "detects an IPv6 socket owning the IPv4 port" );
}
#endif

void testFeedback()
{
	trigit::Feedback receiver;
	BoundSocket sender;
	uint16_t port = BoundSocket().port;
	check( receiver.drain().empty(), "recording defaults off" );
	check( receiver.listen( port ) && receiver.listen( port ), "opens a loopback listener" );
	trigit::Feedback duplicate;
	check( !duplicate.listen( port ), "exclusive bind" );
	check( !receiver.listen( sender.port ), "rejects a busy replacement port" );
	sender.send( port, message( "17" ) );
	sender.send( port, message( "2", 'f', 0x3f800000 ) );
	sender.send( port, message( "42", 'T' ) );
	check( receive( receiver, 3 ) == std::vector< int >{ 17, 2, 42 }, "reads positive integer, float and true presses on the original port" );

	auto report = trigit::Feedback::diagnose( { port, port, 0 } );
	check( report.size() == 1 && report[ 0 ].find( std::to_string( port ) ) != std::string::npos, "deduplicates diagnostic ports" );
	std::printf( "     %s\n", report[ 0 ].c_str() );
#if defined( __APPLE__ ) || defined( _WIN32 )
	check( report[ 0 ].find( "PID " ) != std::string::npos, "reports the UDP port owner" );
#else
	check( report[ 0 ].find( "listener present" ) != std::string::npos, "detects the UDP listener" );
#endif

	sender.send( port, bundle( { message( "7" ), bundle( { message( "7" ), message( "13" ) } ) } ) );
	sender.send( port, message( "7" ) );
	check( receive( receiver, 3 ) == std::vector< int >{ 7, 13, 7 }, "deduplicates nested bundles without swallowing subsequent presses" );
	auto malformed = bundle( { message( "1" ) } ) + word( 0xfffffffc );
	auto deep = message( "6" );
	for( int i = 0; i < 10; ++i )
		deep = bundle( { deep } );
	sender.send( port, malformed );
	sender.send( port, deep );
	sender.send( port, bundle( { message( "0" ), message( "-3" ), message( "12x" ), message( "123456789123456789" ),
	                             message( "1", 'i', 0 ), message( "2", 'i', 0xffffffff ), message( "3", 'F' ),
	                             message( "4", 'f', 0 ), message( "5", 'f', 0xbf800000 ), message( "6", 'f', 0x7f800000 ),
	                             message( "7", 'f', 0x7fc00000 ), message( "8", 's' ), message( "9" ) + word( 0 ) } ) );
	sender.send( port, message( "10" ).substr( 0, 13 ) );
	sender.send( port, message( "11" ).replace( 13, 7, "targets" ) );
	sender.send( port, message( "99" ) );
	check( receive( receiver, 1 ) == std::vector< int >{ 99 }, "ignores releases, wrong addresses, invalid values and malformed bundles" );

	check( receiver.listen( 0 ) && receiver.drain().empty(), "recording stops cleanly" );
	auto after = trigit::Feedback::diagnose( { port } );
	check( after.size() == 1 && after[ 0 ].find( "no visible" ) != std::string::npos, "closed port disappears from diagnostics" );
	check( duplicate.listen( port ), "releases the port for immediate reuse" );
}
}

int main()
{
	try
	{
		testFeedback();
#ifdef __APPLE__
		testDualStack();
#endif
		return 0;
	}
	catch( const std::exception& exception )
	{
		std::fprintf( stderr, "FAIL %s\n", exception.what() );
		return 1;
	}
}
