// SPDX-License-Identifier: GPL-3.0-or-later
// Generate known LTC independently of the decoder. Only the second PCM
// channel carries audio. No multicast network or Dante hardware required.
#include "Dante.h"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <vector>

static void check( bool ok, const char* text )
{
	if( !ok )
	{
		std::fprintf( stderr, "FAIL %s\n", text );
		std::exit( 1 );
	}
}

static void bigEndian( std::vector< uint8_t >& packet, unsigned value, int bytes )
{
	for( int i = bytes - 1; i >= 0; --i )
		packet.push_back( uint8_t( value >> ( 8 * i ) ) );
}

static void run( int kind, int depth, int rate, bool reverse )
{
	const int fps = kind == 0 ? 24 : kind == 1 ? 25 : 30;
	const double actual = kind == 2 ? 30000.0 / 1001.0 : fps;
	std::vector< bool > halves;
	bool high = false;
	for( int n = 0; n < 12; ++n )
	{
		const int frame = reverse ? 11 - n : n;
		std::array< int, 80 > word{};
		auto put = [ & ]( int first, int width, int value ) {
			for( int i = 0; i < width; ++i )
				word[ first + i ] = ( value >> i ) & 1;
		};
		put( 0, 4, frame % 10 );
		put( 8, 2, frame / 10 );
		word[ 10 ] = kind == 2;
		put( 16, 4, 3 );
		put( 32, 4, 2 );
		put( 48, 4, 1 );
		put( 64, 16, 0xbffc );
		if( reverse )
			std::reverse( word.begin(), word.end() );
		for( int bit : word )
		{
			halves.push_back( high = !high );
			if( bit )
				high = !high;
			halves.push_back( high );
		}
	}
	trigit::Dante active( { 2, 2, depth, rate } ), silent( { 2, 1, depth, rate } );
	std::vector< std::string > frames;
	auto emit = [ & ]( const std::string& p ) { frames.push_back( p ); };
	const int count = int( rate * 12 / actual );
	for( int base = 0; base < count; base += 48 )
	{
		std::vector< uint8_t > packet{ 0x02 };
		bigEndian( packet, 7, 4 );
		bigEndian( packet, base, 4 );
		for( int i = base; i < std::min( base + 48, count ); ++i )
		{
			const bool positive = halves[ size_t( i * 160 * actual / rate ) ];
			bigEndian( packet, 0, depth / 8 );
			bigEndian( packet, ( positive ? 0x40u : 0xc0u ) << ( depth - 8 ), depth / 8 );
		}
		double now = base / double( rate );
		active.decode( packet.data(), packet.size(), now, emit );
		active.decode( packet.data(), packet.size(), now, emit ); // duplicate
		silent.decode( packet.data(), packet.size(), now, []( const auto& ) { check( false, "silent channel" ); } );
	}
	check( frames.size() == 10, "ten complete interior frames" );
	int n = 1;
	for( const auto& p : frames )
	{
		check( p.size() == 19 && p.substr( 0, 7 ) == "Art-Net", "in-memory timecode" );
		check( p[ 18 ] == kind && p[ 17 ] == 1 && p[ 16 ] == 2 && p[ 15 ] == 3, "rate and time" );
		check( p[ 14 ] == ( reverse ? 11 - n : n ), "continuous LTC frame sequence" );
		++n;
	}
}

int main()
{
	for( int depth : { 16, 24, 32 } )
		for( int kind : { 0, 1, 2, 3 } )
			for( int rate : { 44100, 48000, 96000, 192000 } )
				for( bool reverse : { false, true } )
					run( kind, depth, rate, reverse );
	check( !trigit::DanteFormat{ 2, 3, 24, 48000 }.valid(), "invalid channel" );
	check( !trigit::DanteFormat{ 2, 2, 20, 48000 }.valid(), "invalid depth" );
	std::puts( "Dante LTC passed 96 combinations" );
}
