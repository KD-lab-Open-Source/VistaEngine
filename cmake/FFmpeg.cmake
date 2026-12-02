# FFmpeg — the video decoder behind Video/.
#
# The game plays Bink 1 (.bik: the intro, the mission cutscenes, the briefing panels) and
# uses .avi as an animated-*texture* container (snowflakes, water rings, coast bubbles).
# Both were Windows-only: Bink through RAD's binkw32.dll, whose calls KD-lab stripped out of
# the source release, and AVI through Video-for-Windows. ffmpeg decodes both, on all three
# platforms, and is the only third-party decoder that does.
#
# What we ask of it is tiny, and the configure line says so: of ffmpeg's ~2000 components we
# build 2 demuxers and 3 decoders, and the result is under 3 MB of static library.
#
#   bink + avi      demuxers  the two containers
#   bink            decoder   Bink 1 video ("BIKi") — every .bik in the game is one
#   binkaudio_dct   decoder   the soundtrack inside a .bik (all of them are DCT, none RDFT)
#   rawvideo        decoder   the .avi textures: uncompressed 32-bit BGRA DIB frames
#   swscale                   YUV(A)420P -> BGRA, the byte order the textures want
#
# No protocols, deliberately: every file is opened through the game's own VFS with a custom
# AVIOContext (Video/VideoFile.cpp), so assets inside the .pak archives are reachable and
# ffmpeg never touches the filesystem itself. A protocol-less build is not an oversight —
# with the file protocol in, an avformat_open_input(path) would quietly bypass the VFS
# instead of failing, and only the loose copies of the assets would ever be found.
#
# --disable-x86asm keeps nasm off the dependency list on all three platforms. It costs decode
# speed we do not need: the largest video is 800x600@30 and the pure-C decoder handles that
# in a couple of ms a frame. Turn it back on (and add nasm to CI) only if that stops holding.
#
# FFmpeg has no CMake build, so this is its own configure + make wrapped in ExternalProject.
# On Windows that needs a shell: --toolchain=msvc makes cl.exe the compiler and lib.exe the
# archiver, so the libraries are MSVC-native and link into the Visual Studio build directly,
# but *running* configure still wants bash and make from MSYS2 (.github/workflows/windows.yaml).

include(ExternalProject)

# Link order matters for static libraries, and it is the dependency order: avformat needs
# avcodec, both need avutil. The file names are the same on every platform — the win32 branch
# of ffmpeg's configure renames only the *shared* libraries, so even lib.exe emits libavcodec.a.
set(FFMPEG_COMPONENTS avformat avcodec swscale avutil)

# The libraries an ffmpeg installed into <install_dir> consists of, in link order.
function(ffmpeg_libraries out install_dir)
    set(libraries "")
    foreach(component ${FFMPEG_COMPONENTS})
        list(APPEND libraries "${install_dir}/lib/lib${component}.a")
    endforeach()
    set(${out} ${libraries} PARENT_SCOPE)
endfunction()

set(FFMPEG_CONFIGURE_FLAGS
    --prefix=<INSTALL_DIR>
    --disable-everything          # ... and then add back, by name, only what we decode
    --enable-demuxer=bink,avi
    --enable-decoder=bink,binkaudio_dct,rawvideo
    --disable-autodetect          # no zlib/iconv/videotoolbox/... probing: a hermetic build
    --disable-programs            # no ffmpeg/ffplay/ffprobe binaries
    --disable-doc
    --disable-network
    --disable-avdevice
    --disable-avfilter
    --disable-swresample          # bink audio is planar float; interleaving it is ten lines
    --disable-postproc
    --enable-static
    --disable-shared
    --enable-pic                  # Linux links these into a PIE executable
    --disable-x86asm              # see above: nobody has to install nasm
    --disable-debug
)

if(WIN32)
    # MSYS2's bash and make, driving MSVC. Both are taken by ABSOLUTE PATH, and MSYS2's bin
    # directory is put on PATH for ffmpeg's build steps *only*. Neither half of that is fuss:
    #
    #  - A `make` found on PATH is not necessarily MSYS2's. The Windows CI image carries another
    #    GNU make, and a *native* one cannot resolve the POSIX source path ("/d/a/...") that
    #    configure — being a shell script — bakes into the Makefile it writes. It fails with
    #    "No rule to make target '/d/a/.../Makefile'", which is how this was found. NO_DEFAULT_PATH
    #    below is what stops a stray make from being picked up at all.
    #  - But MSYS2 does have to be on PATH while make runs, because ffmpeg's Makefile shells out
    #    to sed, awk and the rest. Scoping that to these commands keeps it away from the game's
    #    own link step, where MSYS2's coreutils link.exe would shadow MSVC's linker of the same
    #    name. ffmpeg itself is immune to that: its linker is the compat/windows/mslink wrapper,
    #    which looks for link.exe next to cl.exe rather than trusting PATH.
    #
    # And nothing here sets MSYS2_ARG_CONV_EXCL, which is the obvious thing to reach for and is
    # wrong. MSYS2 rewrites POSIX paths into Windows ones when an MSYS2 program spawns a native
    # one, and the MSVC build *depends* on it: make hands cl.exe a source path of "/d/a/...c",
    # which cl would otherwise read as an option ("ignoring unknown option", then "missing source
    # filename"). This is also why ffmpeg spells every MSVC flag with a dash -- -nologo, not
    # /nologo -- so that the same rewriting cannot mistake an option for a path. Turning the
    # conversion off breaks the build it is holding up.
    set(MSYS2_ROOT "$ENV{MSYS2_ROOT}" CACHE PATH
        "MSYS2 installation: ffmpeg's configure is a shell script and needs its bash and make")

    set(MSYS2_BIN_HINTS "${MSYS2_ROOT}/usr/bin" "$ENV{RUNNER_TEMP}/msys64/usr/bin" "C:/msys64/usr/bin")
    find_program(FFMPEG_BASH NAMES bash HINTS ${MSYS2_BIN_HINTS} NO_DEFAULT_PATH)
    find_program(FFMPEG_MAKE NAMES make HINTS ${MSYS2_BIN_HINTS} NO_DEFAULT_PATH)

    if(NOT FFMPEG_BASH OR NOT FFMPEG_MAKE)
        message(FATAL_ERROR
            "ffmpeg needs MSYS2's bash and make: its configure is a shell script (the compiler "
            "stays MSVC). Install MSYS2, run 'pacman -S make diffutils', and re-run cmake with "
            "-DMSYS2_ROOT=<msys2 dir> if it is somewhere other than C:/msys64.")
    endif()

    get_filename_component(MSYS2_BIN "${FFMPEG_MAKE}" DIRECTORY)
    # Forward slashes, NOT a native path: ExternalProject writes this command into a generated
    # .cmake script, and CMake re-reads "D:\a\_temp\msys64\usr\bin" as escape sequences -- the
    # script then fails to parse. Windows searches PATH entries with forward slashes quite
    # happily, and MSYS2's own tools convert them anyway.
    set(FFMPEG_ENV ${CMAKE_COMMAND} -E env
        --modify "PATH=path_list_prepend:${MSYS2_BIN}")
    set(FFMPEG_SHELL ${FFMPEG_BASH})
    list(APPEND FFMPEG_CONFIGURE_FLAGS --toolchain=msvc --target-os=win64 --arch=x86_64)

    # The C runtime: the DLL one (/MD), CMake's default for everything else in the build.
    # ffmpeg's configure names none, so cl.exe used its own default, the static runtime (/MT),
    # and the game's link warned "LNK4098: defaultlib 'LIBCMT' conflicts with use of other
    # libs" -- two C runtimes in one program. A Debug build, which wants /MDd, still links this
    # release-runtime ffmpeg: it is built once, the same way for every configuration.
    list(APPEND FFMPEG_CONFIGURE_FLAGS --extra-cflags=-MD)
else()
    set(FFMPEG_ENV "")
    set(FFMPEG_SHELL "")
    set(FFMPEG_MAKE make)
    # Match the toolchain CMake was pointed at: CI builds Linux with clang, not the distro
    # gcc that ffmpeg's configure would otherwise find on its own.
    list(APPEND FFMPEG_CONFIGURE_FLAGS --cc=${CMAKE_C_COMPILER})

    # ... which on macOS means handing over the SDK as well. CMAKE_C_COMPILER there is the
    # compiler *inside* the Xcode toolchain, and that binary does not find the SDK by itself:
    # the /usr/bin/cc shim is what normally runs xcrun to locate one. Give ffmpeg's configure
    # the raw compiler without a sysroot and its very first check fails, with the compiler
    # unable to link so much as an empty main against libSystem.
    #
    # The host flags are not the same flags twice: ffmpeg compiles a few code generators to run
    # on the build machine, and for a native build its configure sets host_cc to our --cc while
    # leaving host_cflags alone -- so without these the *host* compiler check is the one that
    # fails, and it reports itself as "Host compiler lacks C11 support".
    if(APPLE AND CMAKE_OSX_SYSROOT)
        list(APPEND FFMPEG_CONFIGURE_FLAGS
            --extra-cflags=-isysroot${CMAKE_OSX_SYSROOT}
            --extra-ldflags=-isysroot${CMAKE_OSX_SYSROOT}
            --host-cflags=-isysroot${CMAKE_OSX_SYSROOT}
            --host-ldflags=-isysroot${CMAKE_OSX_SYSROOT})
    endif()

    # And the oldest macOS the game is built for. configure names none, so clang built for
    # the SDK's own macOS, and the game's link warned that ffmpeg's objects were "built for
    # newer macOS version than being linked". (configure hands --extra-cflags to the
    # assembler too, so this reaches the aarch64 .S files.)
    if(APPLE AND CMAKE_OSX_DEPLOYMENT_TARGET)
        list(APPEND FFMPEG_CONFIGURE_FLAGS
            --extra-cflags=-mmacosx-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET}
            --extra-ldflags=-mmacosx-version-min=${CMAKE_OSX_DEPLOYMENT_TARGET})
    endif()
endif()

# The source tarball is fetched here, at configure time, not by ExternalProject at build
# time. ExternalProject retries only the errors that happen before a transfer starts (no DNS,
# no connection, a timeout); ffmpeg.org resetting the connection mid-transfer -- curl error
# 56, which has failed a Windows CI job at 99% -- ends its download on the first attempt.
# Here every failure is retried after a pause, and what arrives is checked against the
# pinned hash before anything uses it.
#
# A tarball already in FFMPEG_DOWNLOAD_DIR with the right hash is not downloaded again. The
# CI workflows cache that directory (build/_downloads), so ffmpeg.org is only asked when
# this file changes.
set(FFMPEG_VERSION 7.1.1)
set(FFMPEG_SHA256  733984395e0dbbe5c046abda2dc49a5544e7e0e1e2366bba849222ae9e3a03b1)
set(FFMPEG_DOWNLOAD_DIR "${PROJECT_BINARY_DIR}/_downloads" CACHE PATH
    "Where the ffmpeg source tarball is kept; point several build trees at one to download it once")
set(FFMPEG_TARBALL "${FFMPEG_DOWNLOAD_DIR}/ffmpeg-${FFMPEG_VERSION}.tar.xz")

set(_ffmpeg_hash "")
if(EXISTS "${FFMPEG_TARBALL}")
    file(SHA256 "${FFMPEG_TARBALL}" _ffmpeg_hash)
endif()
if(NOT _ffmpeg_hash STREQUAL FFMPEG_SHA256)
    set(_ffmpeg_url "https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.xz")
    set(_ffmpeg_errors "")
    foreach(_attempt 1 2 3 4 5)
        message(STATUS "Downloading ${_ffmpeg_url} (attempt ${_attempt} of 5)")
        file(DOWNLOAD "${_ffmpeg_url}" "${FFMPEG_TARBALL}.part"
            TLS_VERIFY ON
            INACTIVITY_TIMEOUT 60   # a stalled transfer fails, and is retried, rather than hangs
            STATUS _status)
        list(GET _status 0 _code)
        list(GET _status 1 _reason)
        if(_code EQUAL 0)
            file(SHA256 "${FFMPEG_TARBALL}.part" _ffmpeg_hash)
            if(_ffmpeg_hash STREQUAL FFMPEG_SHA256)
                file(RENAME "${FFMPEG_TARBALL}.part" "${FFMPEG_TARBALL}")
                break()
            endif()
            set(_reason "downloaded, but its SHA256 is ${_ffmpeg_hash}")
        else()
            set(_reason "curl error ${_code}, ${_reason}")
        endif()
        string(APPEND _ffmpeg_errors "\n  attempt ${_attempt}: ${_reason}")
        file(REMOVE "${FFMPEG_TARBALL}.part")
        if(_attempt LESS 5)
            math(EXPR _pause "10 * ${_attempt}")
            execute_process(COMMAND "${CMAKE_COMMAND}" -E sleep ${_pause})
        endif()
    endforeach()
    if(NOT _ffmpeg_hash STREQUAL FFMPEG_SHA256)
        message(FATAL_ERROR "Could not download ${_ffmpeg_url}:${_ffmpeg_errors}")
    endif()
endif()

# One ffmpeg, built under <build>/<dir>, configured with the flags above plus any given
# after the install directory.
function(ffmpeg_build name dir install_dir)
    ffmpeg_libraries(libraries "${install_dir}")
    ExternalProject_Add(${name}
        URL      "${FFMPEG_TARBALL}"
        URL_HASH SHA256=${FFMPEG_SHA256}
        DOWNLOAD_EXTRACT_TIMESTAMP TRUE
        PREFIX      "${PROJECT_BINARY_DIR}/${dir}"
        INSTALL_DIR "${install_dir}"
        CONFIGURE_COMMAND ${FFMPEG_ENV} ${FFMPEG_SHELL} <SOURCE_DIR>/configure ${FFMPEG_CONFIGURE_FLAGS} ${ARGN}
        BUILD_COMMAND     ${FFMPEG_ENV} ${FFMPEG_MAKE} -j4
        INSTALL_COMMAND   ${FFMPEG_ENV} ${FFMPEG_MAKE} install
        BUILD_BYPRODUCTS  ${libraries}   # Ninja will not schedule a step whose output it cannot name
        LOG_CONFIGURE TRUE
        LOG_BUILD     TRUE
        LOG_INSTALL   TRUE
        LOG_OUTPUT_ON_FAILURE TRUE
    )
endfunction()

# The flags for one macOS architecture. The compiler is told with -arch (configure passes
# --extra-cflags on to the assembler as well) and configure with --arch. An architecture
# other than the build machine's is a cross-compile: configure then runs nothing it builds,
# and its host compiler, which builds the code generators that do run here, would be gcc
# unless named.
function(ffmpeg_macos_arch_flags out arch)
    set(flags --arch=${arch} "--extra-cflags=-arch ${arch}" "--extra-ldflags=-arch ${arch}")
    if(NOT arch STREQUAL CMAKE_HOST_SYSTEM_PROCESSOR)
        list(APPEND flags --enable-cross-compile --host-cc=${CMAKE_C_COMPILER})
    endif()
    set(${out} ${flags} PARENT_SCOPE)
endfunction()

# The macOS architectures to build for are CMAKE_OSX_ARCHITECTURES: empty means the
# compiler's own, and "arm64;x86_64" a universal game. CMake builds the game's code for
# both in one pass of clang; ffmpeg's configure cannot, because it settles on one
# architecture and writes it into config.h (ARCH_AARCH64 or ARCH_X86_64, and which of
# their code is built). So each architecture named gets an ffmpeg of its own, built in
# ffmpeg_<arch>/ and installed into ffmpeg_<arch>-install/, and for a universal game lipo
# joins their libraries into ffmpeg-universal-install/. The headers come from the first:
# what ffmpeg installs is the same for every architecture (avconfig.h says little-endian
# and fast unaligned access for both).
#
# No two architectures share a folder, nor do a single and a universal game share the
# folder they link from, because neither half of ffmpeg's build starts afresh. Its makefile
# adds objects to the existing .a (ar rc), so a tree rebuilt for another architecture came
# out with both, the stale one included; and going back to a setting whose build is up to
# date installs nothing, so a shared install folder would still hold the other setting's
# libraries. (One architecture's ffmpeg is the same build whether the game is built for it
# alone or is universal, so those two share it.) FFMPEG_INSTALL_DIR is what this setting
# links.
set(FFMPEG_ARCHITECTURES "")
if(APPLE)
    set(FFMPEG_ARCHITECTURES ${CMAKE_OSX_ARCHITECTURES})
endif()
list(LENGTH FFMPEG_ARCHITECTURES _ffmpeg_arch_count)

if(_ffmpeg_arch_count EQUAL 0)
    set(FFMPEG_INSTALL_DIR "${PROJECT_BINARY_DIR}/ffmpeg-install")
    ffmpeg_build(ffmpeg_external ffmpeg "${FFMPEG_INSTALL_DIR}")
else()
    set(_ffmpeg_arch_targets "")
    foreach(arch ${FFMPEG_ARCHITECTURES})
        ffmpeg_macos_arch_flags(_ffmpeg_flags ${arch})
        ffmpeg_build(ffmpeg_${arch} ffmpeg_${arch} "${PROJECT_BINARY_DIR}/ffmpeg_${arch}-install" ${_ffmpeg_flags})
        list(APPEND _ffmpeg_arch_targets ffmpeg_${arch})
    endforeach()

    if(_ffmpeg_arch_count EQUAL 1)
        set(FFMPEG_INSTALL_DIR "${PROJECT_BINARY_DIR}/ffmpeg_${FFMPEG_ARCHITECTURES}-install")
        # The target the rest of the engine waits on (Video/CMakeLists.txt).
        add_custom_target(ffmpeg_external)
    else()
        set(FFMPEG_INSTALL_DIR "${PROJECT_BINARY_DIR}/ffmpeg-universal-install")
        set(_ffmpeg_slices "")
        set(_ffmpeg_lipo "")
        foreach(component ${FFMPEG_COMPONENTS})
            set(_component_slices "")
            foreach(arch ${FFMPEG_ARCHITECTURES})
                list(APPEND _component_slices "${PROJECT_BINARY_DIR}/ffmpeg_${arch}-install/lib/lib${component}.a")
            endforeach()
            list(APPEND _ffmpeg_slices ${_component_slices})
            list(APPEND _ffmpeg_lipo
                COMMAND lipo -create ${_component_slices} -output "${FFMPEG_INSTALL_DIR}/lib/lib${component}.a")
        endforeach()
        list(GET FFMPEG_ARCHITECTURES 0 _ffmpeg_first_arch)
        list(JOIN FFMPEG_ARCHITECTURES " and " _ffmpeg_arch_names)
        ffmpeg_libraries(_ffmpeg_universal "${FFMPEG_INSTALL_DIR}")

        add_custom_command(
            OUTPUT  ${_ffmpeg_universal}
            COMMAND ${CMAKE_COMMAND} -E make_directory "${FFMPEG_INSTALL_DIR}/lib"
            ${_ffmpeg_lipo}
            COMMAND ${CMAKE_COMMAND} -E copy_directory
                    "${PROJECT_BINARY_DIR}/ffmpeg_${_ffmpeg_first_arch}-install/include" "${FFMPEG_INSTALL_DIR}/include"
            DEPENDS ${_ffmpeg_slices}
            COMMENT "Joining ffmpeg's ${_ffmpeg_arch_names} libraries into universal ones"
            VERBATIM)
        # The target the rest of the engine waits on (Video/CMakeLists.txt).
        add_custom_target(ffmpeg_external DEPENDS ${_ffmpeg_universal})
    endif()
    add_dependencies(ffmpeg_external ${_ffmpeg_arch_targets})
endif()

# The libraries do not exist at configure time — ExternalProject builds them — so the imported
# targets point at where they *will* be, and the include directory has to be created now, or
# CMake rejects it as non-existent when it lands on an INTERFACE property.
file(MAKE_DIRECTORY "${FFMPEG_INSTALL_DIR}/include")

add_library(FFmpeg INTERFACE)
foreach(component ${FFMPEG_COMPONENTS})
    add_library(FFmpeg::${component} STATIC IMPORTED)
    set_target_properties(FFmpeg::${component} PROPERTIES
        IMPORTED_LOCATION "${FFMPEG_INSTALL_DIR}/lib/lib${component}.a")
    target_link_libraries(FFmpeg INTERFACE FFmpeg::${component})
endforeach()
target_include_directories(FFmpeg INTERFACE "${FFMPEG_INSTALL_DIR}/include")

# What ffmpeg's own .pc files declare underneath the libraries. None of it is a new system
# dependency: bcrypt (BCryptGenRandom, libavutil/random_seed.c) and the three Apple frameworks
# ship with the OS.
if(WIN32)
    target_link_libraries(FFmpeg INTERFACE bcrypt user32)
else()
    find_package(Threads REQUIRED)
    target_link_libraries(FFmpeg INTERFACE Threads::Threads m)
endif()
if(APPLE)
    target_link_libraries(FFmpeg INTERFACE
        "-framework CoreFoundation" "-framework CoreVideo" "-framework CoreMedia")
endif()
