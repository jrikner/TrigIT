// SPDX-License-Identifier: GPL-3.0-or-later
// Drives the Core as a show would: Art-Net Timecode in over loopback UDP, the
// Set's OSC out to a socket we listen on. The OSC bytes expected are the OSC
// 1.0 specification's examples, as Tests/TrigITProtocolsTests/OSCTests.swift.
#include "TrigITCore.h"
#include <nlohmann/json.hpp>

#include <atomic>
#include <chrono>
#include <cstdio>
#include <string>
#include <thread>
#include <vector>

#ifdef _WIN32
#include <winsock2.h>
#include <ws2tcpip.h>
typedef SOCKET Socket;
typedef int socklen_t;
#else
#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <unistd.h>
typedef int Socket;
#endif

static int failures = 0;

static void check( bool ok, const std::string& what )
{
	std::printf( "%s %s\n", ok ? "ok  " : "FAIL", what.c_str() );
	if( !ok )
		++failures;
}

static sockaddr_in loopback( uint16_t port )
{
	sockaddr_in address{};
	address.sin_family      = AF_INET;
	address.sin_addr.s_addr = htonl( INADDR_LOOPBACK );
	address.sin_port        = htons( port );
	return address;
}

static void sendTimecode( Socket s, uint16_t port, int h, int m, int sec, int f, int type )
{
	std::string packet( "Art-Net\0\0\x97\0\x0e\0\0", 14 );
	packet += { char( f ), char( sec ), char( m ), char( h ), char( type ) };
	sockaddr_in to = loopback( port );
	sendto( s, packet.data(), int( packet.size() ), 0, reinterpret_cast< sockaddr* >( &to ), sizeof to );
}

/// The next datagram within `milliseconds`, empty if none came.
static std::string receive( Socket s, int milliseconds )
{
	fd_set set;
	FD_ZERO( &set );
	FD_SET( s, &set );
	timeval timeout{ milliseconds / 1000, ( milliseconds % 1000 ) * 1000 };
	char buffer[ 1500 ];
	if( select( int( s ) + 1, &set, nullptr, nullptr, &timeout ) <= 0 )
		return "";
	int size = int( recv( s, buffer, sizeof buffer, 0 ) );
	return size > 0 ? std::string( buffer, size ) : "";
}

template< typename Condition >
static bool eventually( Condition condition )
{
	for( int i = 0; i < 200 && !condition(); ++i )
		std::this_thread::sleep_for( std::chrono::milliseconds( 10 ) );
	return condition();
}

static void dashboardTest( Socket sender, Socket receiver, const std::string& port )
{
	using Json = nlohmann::json;
	trigit::Core core( 0 );
	auto status = [ & ] { return Json::parse( core.dashboardStatus() ); };
	auto snapshot = [ & ] { return Json::parse( core.dashboardSet() ); };
	auto accepted = [ & ]( const Json& request ) {
		return Json::parse( core.dashboardCommand( request.dump() ) ).value( "ok", false );
	};
	if( !eventually( [ & ] { return status().contains( "revision" ); } ) )
	{
		check( false, "dashboard initialises" );
		return;
	}
	check( status().at( "signal" ) == "waiting" && snapshot()["document"]["set"]["songs"].empty(), "dashboard starts with an empty Set and no signal" );
	core.setCues( { { "00:00:59:28", "/start" }, { "00:01:00:02", "/end" } }, port );
	check( eventually( [ & ] { return status()["source"] == "cues"; } ), "dashboard follows the effective Cues" );
	auto initial = snapshot();
	const auto old = initial["revision"];
	auto document = initial["document"];
	auto& songs = document["set"]["songs"];
	check( songs[ 0 ]["id"] == "1" && songs[ 1 ]["end"] == "23:59:59:29", "typed Cues expose decimal IDs and valid end frames" );
	const Json arm = { { "op", "arm" }, { "armed", true }, { "revision", old } };
	const Json disarm = { { "op", "arm" }, { "armed", false } };
	const Json go = { { "op", "go" }, { "id", "1" }, { "revision", old } };
	check( !accepted( go ) && receive( receiver, 50 ).empty(), "manual GO requires Armed" );
	check( accepted( arm ) && core.status().armed && core.status().armRevision == 1, "dashboard arm reaches FFGL status" );
	const std::string start( "/start\0\0,\0\0\0", 12 );
	check( accepted( go ) && receive( receiver, 500 ) == start, "manual GO fires typed Cue by ID" );
	const auto manual = status()["history"][ 0 ];
	check( manual["kind"] == "manual" && manual["songID"] == "1" && manual["revision"] == old &&
	       manual["reason"] == "manualFire", "manual log identifies the Song and Set even when names repeat" );
	sendTimecode( sender, core.port(), 0, 0, 59, 29, 2 );
	check( receive( receiver, 500 ) == start && eventually( [ & ] { return status()["current"] == "1"; } ) &&
	           status()["next"] == "2" && status()["countdown"] == "00:00:00:01", "drop-frame countdown skips frame labels 00 and 01" );
	check( !accepted( { { "op", "apply" }, { "revision", old }, { "document", document } } ), "editing while armed is refused" );
	check( status()["sentIDs"] == Json::array( { "1" } ), "automatic and manual sends share one Song marker" );
	check( accepted( disarm ) && !core.status().armed && core.status().armRevision == 2, "emergency disarm needs no revision" );
	check( status()["sentIDs"] == Json::array(), "disarming clears the previous run's markers" );
	sendTimecode( sender, core.port(), 0, 1, 0, 2, 2 );
	check( receive( receiver, 50 ).empty() && !accepted( go ), "emergency disarm stops automatic and manual sends" );

	auto apply = [ & ] { return accepted( { { "op", "apply" }, { "revision", old }, { "document", document } } ); };
	songs[ 0 ]["id"] = "18446744073709551616";
	check( !apply(), "rejects overflowing Song ID" );
	songs[ 0 ]["id"] = "18446744073709551615";
	songs[ 0 ]["end"] = "00:00:59:30";
	check( !apply(), "rejects illegal frames in the dashboard" );
	songs[ 0 ]["end"] = "00:00:59:29";
	songs[ 0 ]["startActions"][ 0 ]["osc"]["arguments"] = Json::array( { { { "int", 2147483648LL } } } );
	check( !apply() && snapshot() == initial, "a malformed edit cannot replace the running Set" );
	songs[ 0 ]["startActions"][ 0 ]["osc"]["arguments"] = Json::array();
	auto& destinations = document["set"]["destinations"];
	destinations[ 0 ]["dmxInterface"] = nullptr;
	songs[ 0 ]["startNote"] = { { "channel", 1 }, { "note", 60 } };
	songs[ 1 ]["stopActions"].push_back( { { "type", "midiNote" }, { "id", "3" }, { "destination", "1" },
	                                     { "midiNote", { { "channel", 1 }, { "note", 60 }, { "velocity", 75 } } } } );
	for( int i = 3; i <= 25; ++i )
		songs.push_back( { { "id", std::to_string( i ) }, { "name", "Extra" }, { "startActions", Json::array() }, { "stopActions", Json::array() } } );
	check( apply() && snapshot()["document"] == document && status()["source"] == "dashboard", "preserves 25 Songs, uint64 IDs, null metadata and unsupported Actions" );
	check( !apply() && !accepted( arm ), "refuses stale edits and stale Arm" );
	auto revision = snapshot()["revision"];
	core.setCues( { { "01:00:00:00", "/end" } }, port );
	check( accepted( { { "op", "arm" }, { "armed", true }, { "revision", revision } } ) && snapshot()["document"] == document, "host edits do not replace the browser override" );
	check( !accepted( go ) && accepted( { { "op", "go" }, { "id", "18446744073709551615" }, { "revision", revision } } ) &&
	           receive( receiver, 500 ) == start && receive( receiver, 50 ).empty(), "GO targets the active revision only" );
	check( accepted( disarm ) && accepted( { { "op", "restore" }, { "revision", revision } } ) && status()["source"] == "cues" &&
	           snapshot()["document"]["set"]["songs"][ 0 ]["start"] == "01:00:00:00", "restore uses the latest FFGL Cues" );
	check( core.dashboardCommand( R"({"op":"arm","armed":true,"armed":false})" ).find( "error" ) != std::string::npos, "ambiguous and malformed commands rejected" );

	auto options = [ & ]( const Json& values ) {
		return accepted( { { "op", "options" }, { "revision", status()["revision"] }, { "options", values } } );
	};
	auto armCurrent = [ & ] { return accepted( { { "op", "arm" }, { "armed", true }, { "revision", status()["revision"] } } ); };
	check( status()["options"]["source"] == "artnet" && status()["diagnostics"].is_array() && !options( { { "offset", 301 } } ),
	       "starts on Art-Net and rejects invalid settings" );
	check( options( { { "offset", 1 }, { "rehearsal", true }, { "locked", true } } ) && armCurrent(), "locks a rehearsal with one frame of advance" );
	sendTimecode( sender, core.port(), 0, 59, 59, 24, 1 );
	check( eventually( [ & ] { return status()["playhead"] == "01:00:00:00"; } ) && status()["current"] == "1" &&
	           status()["artnetHealthy"] && status()["signal"] == "live" && status()["liveSource"] == "artnet" &&
	           core.status().message.find( "Rehearsal" ) == 0 && receive( receiver, 50 ).empty(), "automatic rehearsal aligns by frame and mutes OSC" );
	check( accepted( { { "op", "go" }, { "id", "1" }, { "revision", status()["revision"] } } ) && receive( receiver, 50 ).empty(),
	       "manual GO is muted in rehearsal too" );
	check( !options( { { "locked", false } } ) && accepted( disarm ), "disarm stays available under lock" );
	auto frozen = snapshot();
	core.setCues( { { "00:00:00:00", "/start" } }, port );
	check( !options( { { "offset", 2 } } ) && !accepted( { { "op", "restore" }, { "revision", status()["revision"] } } ) &&
	           !accepted( { { "op", "apply" }, { "revision", status()["revision"] }, { "document", document } } ) &&
	           snapshot() == frozen, "show lock holds FFGL edits and rejects other changes" );
	check( options( { { "locked", false } } ) && snapshot()["document"]["set"]["songs"][ 0 ]["start"] == "00:00:00:00",
	       "unlock accepts the deferred FFGL changes" );
	check( options( { { "offset", -1 }, { "rehearsal", false } } ) && status()["signal"] == "waiting" && armCurrent(), "changing offset clears old timecode" );
	sendTimecode( sender, core.port(), 0, 1, 0, 2, 2 );
	check( receive( receiver, 500 ) == start && eventually( [ & ] { return status()["playhead"] == "00:00:59:29"; } ) &&
	           accepted( disarm ), "live output resumes with exact drop-frame delay" );

	Socket feedback = socket( AF_INET, SOCK_DGRAM, 0 );
	sockaddr_in address = loopback( 0 );
	socklen_t length = sizeof address;
	bind( feedback, reinterpret_cast< sockaddr* >( &address ), sizeof address );
	getsockname( feedback, reinterpret_cast< sockaddr* >( &address ), &length );
	const auto feedbackPort = ntohs( address.sin_port );
	check( !options( { { "recordPort", feedbackPort } } ) && status()["options"]["recordPort"] == 0, "busy feedback port leaves settings intact" );
#ifdef _WIN32
	closesocket( feedback );
#else
	close( feedback );
#endif
	check( options( { { "recordPort", feedbackPort }, { "offset", 0 } } ) && !armCurrent(), "record mode blocks dashboard arming" );
	const auto armRevision = core.status().armRevision;
	core.setArmed( true );
	check( eventually( [ & ] { return core.status().armRevision > armRevision; } ) && !core.status().armed, "record mode blocks FFGL arming and updates the host" );
	auto triggerColumn = [ & ] {
		std::string packet( "/composition/columns/2/connect\0\0,i\0\0\0\0\0\x01", 40 );
		sendto( sender, packet.data(), int( packet.size() ), 0, reinterpret_cast< sockaddr* >( &address ), sizeof address );
	};
	triggerColumn();
	std::this_thread::sleep_for( std::chrono::milliseconds( 50 ) );
	sendTimecode( sender, core.port(), 0, 0, 3, 21, 1 );
	check( eventually( [ & ] { return status()["playhead"] == "00:00:03:21"; } ), "recording follows live timecode" );
	triggerColumn();
	check( eventually( [ & ] { return !status()["recordings"].empty(); } ) && status()["recordings"].size() == 1 &&
	           status()["recordings"][ 0 ]["column"] == 2 && status()["recordings"][ 0 ]["timecode"] == "00:00:03:21" &&
	           receive( receiver, 50 ).empty(), "only live column feedback is recorded, without sending OSC" );
	check( options( { { "recordPort", 0 } } ) && status()["recordings"].size() == 1 &&
	           accepted( { { "op", "clearRecordings" }, { "revision", status()["revision"] } } ) && status()["recordings"].empty(),
	       "stopping keeps the take until clear" );

	// Issue more requests than the queue has slots. Interleave simultaneous
	// emergency disarms. All callers must return and no delayed GO may escape.
	check( armCurrent(), "arms after recording stops" );
	const Json liveGo = { { "op", "go" }, { "id", "1" }, { "revision", status()["revision"] } };
	std::atomic< int > ready{ 0 }, stopped{ 0 };
	std::atomic< bool > release{ false };
	std::vector< std::thread > callers;
	for( int i = 0; i < 12; ++i )
		callers.emplace_back( [ & ] {
			++ready;
			while( !release )
				std::this_thread::yield();
			accepted( liveGo );
		} );
	eventually( [ & ] { return ready == 12; } );
	release = true;
	std::this_thread::sleep_for( std::chrono::milliseconds( 2 ) );
	for( int i = 0; i < 3; ++i )
		callers.emplace_back( [ & ] {
			if( accepted( disarm ) && !core.status().armed )
				++stopped;
		} );
	for( auto& caller : callers )
		caller.join();
	while( !receive( receiver, 0 ).empty() ) {}
	check( stopped == 3 && !accepted( liveGo ) && receive( receiver, 100 ).empty(), "disarm takes priority under concurrent GO load" );
	check( armCurrent(), "a normal disarm allows an intentional re-arm" );
	core.endSession();
	core.setArmed( true );
	check( !armCurrent() && !accepted( liveGo ) && eventually( [ & ] { return !core.status().armed; } ),
	       "stopping a host blocks late arm and GO requests" );
	core.setCues( {}, port );
	core.loadSetText( R"({"format":"TrigIT Set","version":1,"set":{"songs":[null]}})" );
	check( eventually( [ & ] { return status()["source"] == "empty" && core.status().message == "Not a TrigIT Set file"; } ),
	       "file with missing Song data cannot expose a truncated Set" );
}

int main()
{
	trigit::Core core( 0 );
	check( eventually( [ & ] { return core.port() != 0; } ), "follows a UDP port" );

	Socket receiver   = socket( AF_INET, SOCK_DGRAM, 0 );
	sockaddr_in bound = loopback( 0 );
	socklen_t length  = sizeof bound;
	bind( receiver, reinterpret_cast< sockaddr* >( &bound ), sizeof bound );
	getsockname( receiver, reinterpret_cast< sockaddr* >( &bound ), &length );
	Socket sender = socket( AF_INET, SOCK_DGRAM, 0 );

	sendTimecode( sender, core.port(), 0, 0, 0, 23, 0 );
	check( eventually( [ & ] { return core.status().playhead == "00:00:00:23"; } ), "timecode works before a Set or Cue is configured" );

	core.loadSetText( "this is not a Set" );
	check( eventually( [ & ] { return core.status().message == "Not a TrigIT Set file"; } ), "refuses a file that is not a Set" );

	std::string port = std::to_string( ntohs( bound.sin_port ) );
	core.loadSetText( R"({"format":"TrigIT Set","version":1,"set":{"id":"1","name":"Test","stopTime":2,
		"destinations":[{"id":"100","name":"Resolume","host":"127.0.0.1","port":)" + port + R"(,"usesOSC":true,"usesMIDI":true,"usesDMX":false}],
		"songs":[
		 {"id":"10","name":"Intro","start":"01:00:00:00","end":"01:04:00:00","stopActions":[],"startActions":[
		   {"id":"1","destination":"100","type":"osc","osc":{"address":"/foo","arguments":[{"int":1000},{"int":-1},{"string":"hello"},{"float":1.234},{"float":5.678}]}}]},
		 {"id":"11","name":"Drop","start":"02:00:00:00","end":"02:01:00:00","stopActions":[],"startActions":[
		   {"id":"2","destination":"100","type":"midiNote","midiNote":{"channel":0,"note":60,"velocity":127}},
		   {"id":"3","destination":"100","type":"osc","osc":{"address":"/oscillator/4/frequency","arguments":[{"float":440.0}]}}]}]}})" );
	check( eventually( [ & ] { return core.status().message == "Loaded Test: 2 Songs, 1 Actions are not OSC and will not be sent"; } ),
	       "loads a Set and counts the Actions it can't send" );

	sendTimecode( sender, core.port(), 1, 0, 0, 0, 1 );
	check( receive( receiver, 300 ).empty(), "sends nothing while disarmed" );
	check( core.status().playhead == "01:00:00:00" && core.status().song == "Intro", "shows the Playhead and current Song" );

	core.setArmed( true );
	check( eventually( [ & ] { return core.status().armed; } ), "arms" );
	check( receive( receiver, 100 ).empty(), "arming inside a Song fires nothing" );

	sendTimecode( sender, core.port(), 2, 0, 0, 0, 1 );
	std::string frequency( "/oscillator/4/frequency\0,f\0\0\x43\xdc\0\0", 32 );
	check( receive( receiver, 1000 ) == frequency, "entering a Song sends its OSC Action, byte for byte" );
	check( receive( receiver, 100 ).empty(), "and nothing for the MIDI Action" );

	sendTimecode( sender, core.port(), 1, 0, 0, 5, 1 );
	std::string foo( "/foo\0\0\0\0,iisff\0\0\0\0\x03\xe8\xff\xff\xff\xffhello\0\0\0\x3f\x9d\xf3\xb6\x40\xb5\xb2\x2d", 40 );
	check( receive( receiver, 1000 ) == foo, "int, string and float arguments match the OSC specification's example" );

	sendTimecode( sender, core.port(), 1, 0, 0, 6, 1 );
	check( receive( receiver, 100 ).empty(), "playing on inside a Song fires nothing more" );
	sendTimecode( sender, core.port(), 1, 0, 0, 30, 1 );
	sendTimecode( sender, core.port(), 2, 0, 0, 0, 9 );
	check( receive( receiver, 100 ).empty() && core.status().playhead == "01:00:00:06", "ignores timecode that is not valid" );

	check( eventually( [ & ] { return core.status().message == "Timecode stopped"; } ), "a Stop after the Set's Stop time of silence" );

	//Cues typed into the plugin's parameters, with no Set file.
	core.setCues( { { "03:00:00:00", "2" }, { "", "" }, { "03:00:10;00", "/foo 1000 -1 hello 1.234 5.678" }, { "3 o'clock", "1" } }, port );
	check( eventually( [ & ] { return core.status().message == "Cue 4: the time must be hh:mm:ss:ff"; } ), "names the Cue it can't read" );
	sendTimecode( sender, core.port(), 3, 0, 0, 0, 1 );
	std::string column( "/composition/columns/2/connect\0\0,i\0\0\0\0\0\x01", 40 );
	check( receive( receiver, 1000 ) == column, "a Cue with a column number launches that Resolume column" );
	sendTimecode( sender, core.port(), 3, 0, 9, 24, 1 );
	check( receive( receiver, 100 ).empty(), "nothing fires before the next Cue's time" );
	sendTimecode( sender, core.port(), 3, 0, 10, 0, 1 );
	check( receive( receiver, 1000 ) == foo, "the next Cue fires on its own frame, with its OSC address and arguments" );
	core.setCues( { { "", "" } }, port );
	check( eventually( [ & ] { return core.status().message.rfind( "Loaded Test:", 0 ) == 0; } ), "with no Cues, the Set file is the Set again" );

	core.setCues( { { "03:00:00:00", "" } }, port );
	check( eventually( [ & ] { return core.status().message.find( "Cue 1:" ) == 0; } ), "reports an incomplete Cue" );
	sendTimecode( sender, core.port(), 1, 0, 0, 0, 1 );
	check( receive( receiver, 100 ).empty(), "an incomplete Cue cannot fire the hidden file" );
	core.setCues( {}, port );
	check( eventually( [ & ] { return core.status().message.find( "Loaded Test:" ) == 0; } ), "clearing incomplete Cues restores file mode" );
	core.loadSetFile( "" );
	check( eventually( [ & ] { return core.status().message == "No Set loaded"; } ), "clearing the file unloads it" );
	sendTimecode( sender, core.port(), 2, 0, 0, 0, 1 );
	check( receive( receiver, 100 ).empty(), "cleared file cannot fire" );

	const auto shortSet = R"({"format":"TrigIT Set","version":1,"set":{"name":"\u00c5ngstr\u00f6m","stopTime":0.5,
		"destinations":[{"id":"d","name":"Local","host":"127.0.0.1","port":)" + port + R"(}],
		"songs":[{"id":"a","name":"First","start":"00:00:00:00","end":"00:00:00:03",
		"startActions":[{"destination":"d","type":"osc","osc":{"address":"/start"}}],
		"stopActions":[{"destination":"d","type":"osc","osc":{"address":"/end"}}]}]}})";
	core.loadSetText( shortSet );
	check( eventually( [ & ] { return core.status().message == u8"Loaded \u00c5ngstr\u00f6m: 1 Songs"; } ), "loads escaped Unicode in a Set" );
	const std::string start( "/start\0\0,\0\0\0", 12 ), end( "/end\0\0\0\0,\0\0\0", 12 );
	sendTimecode( sender, core.port(), 0, 0, 0, 3, 1 );
	check( receive( receiver, 500 ) == start, "loaded Set fires Start" );
	auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds( 650 );
	bool alerted = false;
	while( std::chrono::steady_clock::now() < deadline )
	{
		sendTimecode( sender, core.port(), 0, 0, 0, 0, 255 );
		alerted |= core.status().alert == "allTimecodeLost";
		std::this_thread::sleep_for( std::chrono::milliseconds( 2 ) );
	}
	check( alerted && core.status().message == "Timecode stopped", "unrelated UDP traffic cannot hide loss or Stop" );
	sendTimecode( sender, core.port(), 0, 0, 0, 3, 1 );
	check( receive( receiver, 500 ) == start, "resuming after Stop retriggers once" );
	sendTimecode( sender, core.port(), 0, 0, 0, 4, 1 );
	check( receive( receiver, 500 ) == end, "playing past the end sends Stop" );
	for( bool missing : { false, true } )
	{
		core.loadSetText( shortSet );
		check( eventually( [ & ] { return core.status().message.find( "Loaded " ) == 0; } ), "loads before replacement" );
		if( missing )
			core.loadSetFile( "nonexistent-file.trigit" );
		else
			core.loadSetText( R"({"format":"TrigIT Set","version":1,"set":{"songs":[{"start":"00:00:00:00"}]}})" );
		check( eventually( [ & ] { return core.status().message.find( missing ? "Could not read" : "Not a TrigIT Set" ) == 0; } ), "reports a failed replacement" );
		sendTimecode( sender, core.port(), 0, 0, 0, 2, 1 );
		check( receive( receiver, 100 ).empty(), "failed replacement cannot leave stale actions live" );
		sendTimecode( sender, core.port(), 0, 0, 0, 5, 1 );
		check( receive( receiver, 100 ).empty(), "no stale Stop either" );
	}

	core.setCues( { { "04:00:00:30", "2" } }, port );
	check( eventually( [ & ] { return core.status().message.find( "Cue 1:" ) == 0; } ), "rejects frame 30" );
	core.setCues( { { "04:00:00:00", "2" } }, "abc" );
	check( eventually( [ & ] { return core.status().message.find( "Cue OSC port" ) == 0; } ), "bad ports cannot silently redirect to 7000" );
	core.setCues( { { "04:00:00:00", "/start" }, { "04:00:00:00", "/bad 2147483648" }, { "04:00:00:00", "/end" } }, port );
	check( eventually( [ & ] { return core.status().message == "Loaded the Cues: 1 Songs"; } ), "groups simultaneous Cues" );
	std::vector< std::string > lines;
	core.status( &lines );
	sendTimecode( sender, core.port(), 4, 0, 0, 0, 3 );
	check( receive( receiver, 500 ) == start && receive( receiver, 500 ) == end && receive( receiver, 100 ).empty(),
	       "one invalid argument does not drop later Actions or duplicate a send" );
	core.status( &lines );
	check( lines.size() == 3 && lines[ 0 ].find( "/start" ) != std::string::npos && lines[ 1 ].find( "not sent" ) != std::string::npos &&
	           lines[ 2 ].find( "/end" ) != std::string::npos, "logs every simultaneous Action in order" );
	core.status( &lines );
	check( lines.empty(), "the next render does not repeat the log" );
	core.setArmed( false );
	sendTimecode( sender, core.port(), 0, 0, 0, 0, 3 );
	sendTimecode( sender, core.port(), 4, 0, 0, 0, 3 );
	check( receive( receiver, 150 ).empty() && !core.status().armed, "disarm precedes packets that wake the worker" );
	dashboardTest( sender, receiver, port );

#ifndef _WIN32
	// On Windows SO_REUSEADDR allows the second bind, so this is POSIX only.
	Socket busy = socket( AF_INET, SOCK_DGRAM, 0 );
	sockaddr_in address{};
	address.sin_family = AF_INET;
	check( bind( busy, reinterpret_cast< sockaddr* >( &address ), sizeof address ) == 0 &&
	           getsockname( busy, reinterpret_cast< sockaddr* >( &address ), &length ) == 0, "reserve a port" );
	trigit::Core retry( ntohs( address.sin_port ) );
	check( eventually( [ & ] { return retry.status().message.find( "could not be opened" ) != std::string::npos; } ), "reports an unavailable Art-Net port" );
	close( busy );
	check( eventually( [ & ] { return retry.port() == ntohs( address.sin_port ); } ), "automatically recovers when port becomes available" );
	sendTimecode( sender, retry.port(), 1, 1, 0, 0, 2 );
	sendTimecode( sender, retry.port(), 1, 1, 0, 2, 2 );
	check( eventually( [ & ] { return retry.status().playhead == "01:01:00:02"; } ), "receives drop-frame timecode after recovery" );
	close( sender );
	close( receiver );
#else
	closesocket( sender );
	closesocket( receiver );
#endif

	std::printf( failures ? "%d FAILED\n" : "all passed\n", failures );
	return failures ? 1 : 0;
}
