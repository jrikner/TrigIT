// SPDX-License-Identifier: GPL-3.0-or-later
// Check the actual plugin ABI on Mac and Windows. On Mac, also run the
// renderer through an offscreen context, including textures and teardown.
#include <ffgl/FFGL.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <OpenGL/OpenGL.h>
#include <dlfcn.h>
#endif
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <vector>

static bool loaded = false, unloaded = false, serving = false;

static void onLog( char* line )
{
	std::puts( line );
	if( std::strstr( line, "Dashboard http://127.0.0.1:7318/" ) )
		serving = true;
	if( std::strstr( line, "Loaded Example Set: 2 Songs" ) )
		loaded = true;
	if( loaded && std::strstr( line, "No Set loaded" ) )
		unloaded = true;
}

static void check( bool ok, const char* message )
{
	if( !ok )
	{
		std::fprintf( stderr, "FAIL %s\n", message );
		std::exit( 1 );
	}
}

static FFMixed pointer( void* p )
{
	FFMixed v{};
	v.PointerValue = p;
	return v;
}

int main( int argc, char** argv )
{
#ifdef _WIN32
	check( argc == 2, "plugin DLL argument" );
	HMODULE bundle = LoadLibraryA( argv[ 1 ] );
	check( bundle != nullptr, "load TrigIT.dll" );
	auto plugin = reinterpret_cast< FF_Main_FuncPtr >( GetProcAddress( bundle, "plugMain" ) );
	auto setLog = reinterpret_cast< FF_SetLogCallback_FuncPtr >( GetProcAddress( bundle, "SetLogCallback" ) );
#else
	const bool serve = argc == 4 && !std::strcmp( argv[ 3 ], "--serve" );
	check( argc == 3 || serve, "bundle executable and Set fixture arguments [--serve]" );
	void* bundle = dlopen( argv[ 1 ], RTLD_NOW | RTLD_LOCAL );
	check( bundle != nullptr, bundle ? "" : dlerror() );
	auto plugin = reinterpret_cast< FF_Main_FuncPtr >( dlsym( bundle, "plugMain" ) );
	auto setLog = reinterpret_cast< FF_SetLogCallback_FuncPtr >( dlsym( bundle, "SetLogCallback" ) );
#endif
	check( plugin && setLog, "FFGL exports" );
	setLog( onLog );
	auto* info = static_cast< PluginInfoStruct* >( plugin( FF_GET_INFO, {}, nullptr ).PointerValue );
	check( info && info->PluginType == FF_EFFECT && !std::memcmp( info->PluginUniqueID, "TRIG", 4 ), "effect identity" );
	check( plugin( FF_INITIALISE_V2, {}, nullptr ).UIntValue == FF_SUCCESS, "initialise" );
	check( plugin( FF_GET_NUM_PARAMETERS, {}, nullptr ).UIntValue == 37, "parameter count" );
	for( unsigned i = 0; i < 37; ++i )
	{
		auto type = plugin( FF_GET_PARAMETER_TYPE, { i }, nullptr ).UIntValue;
		check( type == ( i == 0 ? FF_TYPE_FILE : i <= 2 ? FF_TYPE_BOOLEAN : i == 36 ? FF_TYPE_EVENT : FF_TYPE_TEXT ), "parameter type" );
	}

#ifdef _WIN32
	check( plugin( FF_DEINITIALISE, {}, nullptr ).UIntValue == FF_SUCCESS, "deinitialise" );
	check( FreeLibrary( bundle ) != 0, "unload TrigIT.dll" );
	std::puts( "FFGL DLL exports, identity, all 37 parameters and unload passed" );
#else
	CGLPixelFormatAttribute attributes[] = {
		kCGLPFAOpenGLProfile, CGLPixelFormatAttribute( kCGLOGLPVersion_GL4_Core ), CGLPixelFormatAttribute( 0 )
	};
	CGLPixelFormatObj format = nullptr;
	GLint matches = 0;
	CGLContextObj context = nullptr;
	if( CGLChoosePixelFormat( attributes, &format, &matches ) != kCGLNoError || !format ||
	    CGLCreateContext( format, nullptr, &context ) != kCGLNoError )
	{
		std::puts( "No OpenGL 4.1 context available" );
		return 77;
	}
	CGLReleasePixelFormat( format );
	check( CGLSetCurrentContext( context ) == kCGLNoError, "make context current" );
	std::printf( "%s\n", glGetString( GL_RENDERER ) );
	constexpr GLuint w = 260, h = 132;
	FFGLViewportStruct viewport{ 0, 0, w, h };
	void* instance = plugin( FF_INSTANTIATE_GL, pointer( &viewport ), nullptr ).PointerValue;
	check( instance && instance != reinterpret_cast< void* >( FF_FAIL ), "instantiate and compile" );
	auto call = [ & ]( FFUInt32 code, void* input ) {
		check( plugin( code, pointer( input ), instance ).UIntValue == FF_SUCCESS, "FFGL call" );
	};
	auto text = [ & ]( unsigned index ) {
		return static_cast< char* >( plugin( FF_GET_PARAMETER, { index }, instance ).PointerValue );
	};
	check( !std::strcmp( text( 3 ), "7000" ) && !*text( 0 ) && !*text( 35 ), "text defaults" );
	char target[] = "/test 1";
	SetParameterStruct parameter{ 35, pointer( target ) };
	call( FF_SET_PARAMETER, &parameter );
	check( !std::strcmp( text( 35 ), target ), "last Cue round-trip" );
	check( plugin( FF_GET_PARAMETER, { 1 }, instance ).UIntValue == 0, "disarmed default" );

	// Asymmetric RGBA pattern in a padded texture catches flips and incorrect UVs.
	std::vector< unsigned char > input( w * h * 4 ), output( input.size() );
	for( size_t i = 0; i < input.size(); ++i )
		input[ i ] = ( i + i / ( w * 4 ) ) % 127;
	GLuint tex[ 2 ], fbo;
	glGenTextures( 2, tex );
	glBindTexture( GL_TEXTURE_2D, tex[ 0 ] );
	glTexParameteri( GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_NEAREST );
	glTexParameteri( GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_NEAREST );
	glTexImage2D( GL_TEXTURE_2D, 0, GL_RGBA8, 512, 256, 0, GL_RGBA, GL_UNSIGNED_BYTE, nullptr );
	glTexSubImage2D( GL_TEXTURE_2D, 0, 0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, input.data() );
	glBindTexture( GL_TEXTURE_2D, tex[ 1 ] );
	glTexImage2D( GL_TEXTURE_2D, 0, GL_RGBA8, w, h, 0, GL_RGBA, GL_UNSIGNED_BYTE, nullptr );
	glBindTexture( GL_TEXTURE_2D, 0 );
	glGenFramebuffers( 1, &fbo );
	glBindFramebuffer( GL_FRAMEBUFFER, fbo );
	glFramebufferTexture2D( GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex[ 1 ], 0 );
	check( glCheckFramebufferStatus( GL_FRAMEBUFFER ) == GL_FRAMEBUFFER_COMPLETE, "output framebuffer" );
	glViewport( 0, 0, w, h );
	FFGLTextureStruct texture{ w, h, 512, 256, tex[ 0 ] };
	auto* source = &texture;
	ProcessOpenGLStruct frame{ 1, &source, fbo };
	auto render = [ & ] {
		glClear( GL_COLOR_BUFFER_BIT );
		call( FF_PROCESS_OPENGL, &frame );
		glReadPixels( 0, 0, w, h, GL_RGBA, GL_UNSIGNED_BYTE, output.data() );
		check( glGetError() == GL_NO_ERROR, "render without GL errors" );
	};
	render();
	check( output == input, "pixel-exact RGBA pass-through" );
	char empty[] = "";
	auto setText = [ & ]( unsigned index, char* value ) {
		SetParameterStruct change{ index, pointer( value ) };
		call( FF_SET_PARAMETER, &change );
		check( !std::strcmp( text( index ), value ), "file and text round-trip" );
	};
	auto awaitLog = [ & ]( const bool& seen ) {
		for( int i = 0; i < 100 && !seen; ++i )
		{
			std::this_thread::sleep_for( std::chrono::milliseconds( 10 ) );
			render();
		}
		check( seen, "Set change reported through FFGL" );
	};
	setText( 35, empty );
	setText( 0, argv[ 2 ] );
	awaitLog( loaded );
	setText( 0, empty );
	awaitLog( unloaded );
	if( serve )
	{
		check( serving, "bound our own dashboard" );
		std::puts( "Serving empty Set for dashboard tests. Press Enter to close." );
		std::fflush( stdout );
		// The integration driver can ask the simulated host to send an
		// automation value or read back parameter changes independently.
		char line[ 16 ];
		while( std::fgets( line, sizeof line, stdin ) && line[ 0 ] != '\n' )
		{
			if( line[ 0 ] == '0' || line[ 0 ] == '1' )
			{
				float arm = float( line[ 0 ] - '0' );
				parameter.ParameterNumber = 1;
				std::memcpy( &parameter.NewParameterValue.UIntValue, &arm, sizeof arm );
				call( FF_SET_PARAMETER, &parameter );
			}
			render();
			check( input == output, "dashboard leaves video unchanged" );
			ParamEventStruct events[ 37 ]{};
			GetParamEventsStruct pending{ 37, events };
			call( FF_GET_PARAMETER_EVENTS, &pending );
			bool changed = false;
			for( unsigned i = 0; i < pending.numEvents; ++i )
				changed |= events[ i ].ParameterNumber == 1 && ( events[ i ].eventFlags & FF_EVENT_FLAG_VALUE );
			std::printf( "Host arm=%d changed=%d\n", plugin( FF_GET_PARAMETER, { 1 }, instance ).UIntValue != 0, changed );
			std::fflush( stdout );
		}
	}
	for( float show : { 1.0f, 0.0f } )
	{
		parameter.ParameterNumber = 2;
		std::memcpy( &parameter.NewParameterValue.UIntValue, &show, sizeof show );
		call( FF_SET_PARAMETER, &parameter );
		render();
		if( show == 1.0f )
		{
			check( std::count( output.begin(), output.end(), 255 ) > 100, "timecode overlay draws" );
			check( std::equal( input.begin(), input.begin() + w * 4, output.begin() ), "outer margin unchanged" );
		}
		else
			check( input == output, "overlay off restores exact input" );
	}
	glBindFramebuffer( GL_FRAMEBUFFER, 0 );
	glDeleteFramebuffers( 1, &fbo );
	glDeleteTextures( 2, tex );
	call( FF_DEINSTANTIATE_GL, nullptr );
	check( plugin( FF_DEINITIALISE, {}, nullptr ).UIntValue == FF_SUCCESS, "deinitialise" );
	CGLSetCurrentContext( nullptr );
	CGLReleaseContext( context );
	dlclose( bundle );
	std::puts( "FFGL bundle passed" );
#endif
}
