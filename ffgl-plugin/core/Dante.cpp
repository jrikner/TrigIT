// SPDX-License-Identifier: GPL-3.0-or-later
// Native multicast audio and LTC matching Sources/TrigITProtocols/{Dante,LTC}.swift.
#include "Dante.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
#else
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
#endif

namespace trigit
{
bool DanteFormat::valid() const
{
	return channels >= 1 && channels <= 64 && channel >= 1 && channel <= channels &&
	       ( bits == 16 || bits == 24 || bits == 32 ) &&
	       ( sampleRate == 44100 || sampleRate == 48000 || sampleRate == 88200 ||
	         sampleRate == 96000 || sampleRate == 176400 || sampleRate == 192000 );
}

namespace
{
#ifdef _WIN32
using Socket = SOCKET;
constexpr Socket invalid = INVALID_SOCKET;
#else
using Socket = int;
constexpr Socket invalid = -1;
#endif

uint32_t read32( const uint8_t* bytes )
{
	uint32_t n;
	std::memcpy( &n, bytes, 4 );
	return ntohl( n );
}

// Bi-phase mark decoding. Track zero crossings with hysteresis and a moving
// estimate of bit length. A complete forward or reverse sync word is required.
class LTC
{
	const int rate;
	const double decay;
	double bitLength, dcIn = 0, dcOut = 0, peak = 0, lastSample = 0;
	double lastEdge = -1, halfStart = -1;
	uint64_t sample = 0;
	int polarity = 0, count = 0, cursor = 0;
	std::array< uint8_t, 80 > bits{};
	std::array< double, 80 > starts{};
	int highest = 0, wrap = 0, lastFrame = -1, lastSecond = -1;
	bool lastReverse = false;

	void word( double end, const Dante::Frame& emit )
	{
		auto at = [ & ]( int index ) { return bits[ ( cursor + index ) % 80 ]; };
		bool forward = true, reverse = true;
		for( int i = 0; i < 16; ++i )
		{
			const int expected = ( 0x3ffd >> ( 15 - i ) ) & 1;
			forward &= at( 64 + i ) == expected;
			reverse &= at( 15 - i ) == expected;
			if( !forward && !reverse )
				return;
		}
		reverse = !forward;
		count = 0;
		auto field = [ & ]( int pos, int width ) {
			int result = 0;
			for( int i = 0; i < width; ++i )
				result |= at( reverse ? 79 - pos - i : pos + i ) << i;
			return result;
		};
		auto bcd = [ & ]( int pos, int width ) {
			const int units = field( pos, 4 );
			return units <= 9 ? field( pos + 8, width ) * 10 + units : 99;
		};
		const int f = bcd( 0, 2 ), s = bcd( 16, 3 ), m = bcd( 32, 3 ), h = bcd( 48, 2 );
		const bool drop = field( 10, 1 );
		if( f >= 30 || s >= 60 || m >= 60 || h >= 24 || ( drop && m % 10 && !s && f < 2 ) )
			return;
		highest = std::max( highest, f );
		if( f >= wrap )
			wrap = 0;
		const int before = reverse ? f : lastFrame;
		if( lastFrame >= 0 && lastReverse == reverse && ( reverse ? lastFrame : f ) == 0 &&
		    ( before == 23 || before == 24 || before == 29 ) &&
		    ( reverse ? s + 1 : lastSecond + 1 ) % 60 == ( reverse ? lastSecond : s ) )
			wrap = before + 1;
		lastFrame = f;
		lastSecond = s;
		lastReverse = reverse;
		const double measured = rate / ( end - starts[ cursor ] );
		int fps = 30;
		for( int n : { 24, 25 } )
			if( n > highest && std::abs( n - measured ) < std::abs( fps - measured ) )
				fps = n;
		if( wrap )
			fps = wrap;
		const int code = drop ? 2 : fps == 24 ? 0 : fps == 25 ? 1 : 3;
		std::string packet( "Art-Net\0\0\x97\0\x0e\0\0", 14 );
		for( int byte : { f, s, m, h, code } )
			packet.push_back( static_cast< char >( byte ) );
		emit( packet );
	}

	void transition( double t, const Dante::Frame& emit )
	{
		const double previous = lastEdge;
		lastEdge = t;
		if( previous < 0 )
			return;
		const double elapsed = t - previous;
		if( elapsed > bitLength * 2.2 )
		{
			count = 0;
			halfStart = -1;
			return;
		}
		const bool half = elapsed < bitLength * 0.75;
		if( half && halfStart < 0 )
		{
			halfStart = previous;
			return;
		}
		const double start = half ? halfStart : previous;
		halfStart = -1;
		bitLength += 0.1 * ( t - start - bitLength );
		bits[ cursor ] = half;
		starts[ cursor ] = start;
		cursor = ( cursor + 1 ) % 80;
		if( ++count >= 80 )
		{
			count = 80;
			word( t, emit );
		}
	}

public:
	explicit LTC( int hz ) : rate( hz ), decay( std::exp2( -20.0 / hz ) ), bitLength( hz / ( 80.0 * 27 ) ) {}

	void push( double input, const Dante::Frame& emit )
	{
		dcOut = input - dcIn + 0.999 * dcOut;
		dcIn = input;
		peak = std::max( std::abs( dcOut ), peak * decay );
		const double level = std::max( 0.005, peak * 0.3 );
		const int next = dcOut > level ? 1 : dcOut < -level ? -1 : polarity;
		if( next != polarity )
		{
			if( polarity )
			{
				const double fraction = ( next * level - lastSample ) / ( dcOut - lastSample );
				transition( static_cast< double >( sample ) - 1 + std::clamp( fraction, 0.0, 1.0 ), emit );
			}
			polarity = next;
		}
		lastSample = dcOut;
		++sample;
	}
};
}

struct Dante::Impl
{
	explicit Impl( DanteFormat f ) : format( f ), ltc( new LTC( f.sampleRate ) ) {}
	DanteFormat format;
	std::unique_ptr< LTC > ltc;
	Socket fd = invalid;
	uint32_t nextSample = 0;
	double lastArrival = -1;
	~Impl()
	{
		if( fd != invalid )
#ifdef _WIN32
			closesocket( fd );
#else
			close( fd );
#endif
	}
};

Dante::Dante( DanteFormat format ) : impl( format.valid() ? new Impl( format ) : nullptr ) {}
Dante::~Dante() = default;

bool Dante::listen( const std::string& group, const std::string& localAddress )
{
	if( !impl || impl->fd != invalid )
		return false;
	ip_mreq membership{};
	if( inet_pton( AF_INET, group.c_str(), &membership.imr_multiaddr ) != 1 ||
	    ( ntohl( membership.imr_multiaddr.s_addr ) >> 16 ) != 0xefff ||
	    inet_pton( AF_INET, localAddress.c_str(), &membership.imr_interface ) != 1 )
		return false;
	auto fd = impl->fd = socket( AF_INET, SOCK_DGRAM, IPPROTO_UDP );
	if( fd == invalid )
		return false;
	const int yes = 1;
	if( setsockopt( fd, SOL_SOCKET, SO_REUSEADDR, reinterpret_cast< const char* >( &yes ), sizeof yes ) != 0 )
		return false;
	sockaddr_in address{};
	address.sin_family = AF_INET;
	address.sin_port = htons( 4321 );
#ifdef _WIN32
	u_long enabled = 1;
	if( ioctlsocket( fd, FIONBIO, &enabled ) != 0 )
		return false;
#else
	// Separate different multicast flows sharing UDP 4321 on this host.
	address.sin_addr = membership.imr_multiaddr;
#ifdef __APPLE__
	if( setsockopt( fd, SOL_SOCKET, SO_REUSEPORT, &yes, sizeof yes ) != 0 )
		return false;
#endif
#ifdef IP_MULTICAST_ALL
	const int no = 0;
	if( setsockopt( fd, IPPROTO_IP, IP_MULTICAST_ALL, &no, sizeof no ) != 0 )
		return false;
#endif
	if( fcntl( fd, F_SETFL, O_NONBLOCK ) == -1 )
		return false;
#endif
	return bind( fd, reinterpret_cast< sockaddr* >( &address ), sizeof address ) == 0 &&
	       setsockopt( fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, reinterpret_cast< const char* >( &membership ), sizeof membership ) == 0;
}

void Dante::poll( double now, const Frame& emit )
{
	if( !impl || impl->fd == invalid )
		return;
	// Bound work per tick even if unrelated UDP traffic floods the socket.
	for( int i = 0; i < 512; ++i )
	{
		uint8_t bytes[ 1501 ];
		const auto size = recv( impl->fd, reinterpret_cast< char* >( bytes ), sizeof bytes, 0 );
		if( size < 0 )
			break;
		decode( bytes, static_cast< size_t >( size ), now, emit );
	}
}

void Dante::decode( const uint8_t* data, size_t size, double now, const Frame& emit )
{
	if( !impl || !data || size <= 9 || size > 1500 )
		return;
	const auto& format = impl->format;
	const size_t width = format.bits / 8;
	const size_t stride = width * format.channels;
	const auto offset = read32( data + 5 );
	if( ( size - 9 ) % stride || offset >= static_cast< uint32_t >( format.sampleRate ) )
		return;
	const uint32_t position = read32( data + 1 ) * format.sampleRate + offset;
	if( impl->lastArrival >= 0 )
	{
		const bool timeout = now - impl->lastArrival > 0.25;
		if( !timeout && static_cast< int32_t >( position - impl->nextSample ) < 0 )
			return;
		if( timeout || position != impl->nextSample )
			impl->ltc.reset( new LTC( format.sampleRate ) ); // Never splice discontinuous words.
	}
	impl->lastArrival = now;
	impl->nextSample = position + static_cast< uint32_t >( ( size - 9 ) / stride );
	for( size_t i = 9 + ( format.channel - 1 ) * width; i < size; i += stride )
	{
		uint32_t word = 0;
		for( size_t b = 0; b < width; ++b )
			word |= uint32_t( data[ i + b ] ) << ( 24 - 8 * b );
		impl->ltc->push( static_cast< int32_t >( word ) / 2147483648.0, emit );
	}
}
}
