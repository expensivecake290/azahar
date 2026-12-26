add_executable(tests
    common/bit_field.cpp
    common/file_util.cpp
    common/param_package.cpp
    common/slot_vector.cpp
    core/core_timing.cpp
    core/file_sys/path_parser.cpp
    core/hle/kernel/hle_ipc.cpp
    core/memory/memory.cpp
    core/memory/vm_manager.cpp
    core/perf_stats.cpp
    precompiled_headers.h
    audio_core/hle/hle.cpp
    audio_core/hle/source.cpp
    audio_core/lle/lle.cpp
    audio_core/audio_fixures.h
    audio_core/decoder_tests.cpp
    video_core/pica_types.cpp
    video_core/shader.cpp
    video_core/texture_codec.cpp
    audio_core/merryhime_3ds_audio/merry_audio/merry_audio.cpp
    audio_core/merryhime_3ds_audio/merry_audio/merry_audio.h
    audio_core/merryhime_3ds_audio/merry_audio/service_fixture.cpp
    audio_core/merryhime_3ds_audio/merry_audio/service_fixture.h
    audio_core/merryhime_3ds_audio/audio_test_biquad_filter.cpp
)

if (APPLE AND "arm64" IN_LIST ARCHITECTURE)
    add_library(recomp_fixture SHARED core/recomp_fixture.cpp)
    set_target_properties(recomp_fixture PROPERTIES PREFIX "" OUTPUT_NAME "0004000000000123"
        LIBRARY_OUTPUT_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}/fixtures")
    add_dependencies(tests recomp_fixture)
    target_sources(tests PRIVATE core/recomp.cpp)
    target_compile_definitions(tests PRIVATE RECOMP_TEST_LIBRARY="$<TARGET_FILE:recomp_fixture>")
endif()

create_target_directory_groups(tests)

if (BSD STREQUAL "NetBSD")
    include(DisablePaxMprotect)
    disable_pax_mprotect(tests)
endif()

target_link_libraries(tests PRIVATE citra_common citra_core video_core audio_core)
target_link_libraries(tests PRIVATE ${PLATFORM_LIBRARIES} catch2 nihstro-headers Threads::Threads)

if (ENABLE_LIBRETRO)
    target_sources(tests PRIVATE citra_libretro/video_views.cpp)
    target_link_libraries(tests PRIVATE $<TARGET_OBJECTS:citra_libretro_common> libretro)
    if (ENABLE_OPENGL)
        # citra_libretro/emu_window/libretro_window.h includes the GL headers.
        target_link_libraries(tests PRIVATE glad)
    endif()
endif()

add_test(NAME tests COMMAND tests)
if(NOT ANDROID AND (CMAKE_SYSTEM_NAME STREQUAL CMAKE_HOST_SYSTEM_NAME))
    catch_discover_tests(tests)
endif()


if (CITRA_USE_PRECOMPILED_HEADERS)
    target_precompile_headers(tests PRIVATE precompiled_headers.h)
endif()

# Bundle in-place on MSVC so dependencies can be resolved by builds.
if (MSVC)
    include(BundleTarget)
    bundle_target_in_place(tests)
endif()
