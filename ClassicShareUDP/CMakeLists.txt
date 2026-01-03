cmake_minimum_required(VERSION 3.9)

project(ClassicShareUDP)
enable_language(ASM)

add_executable(ClassicShareUDP_ADEV
    classicshare_udp_adev_entry.s
)

add_executable(ClassicShareUDP_ATLK
    classicshare_udp_atlk_entry.s
    classicshare_udp_atlk.c
)

if(CMAKE_SYSTEM_NAME MATCHES Retro68)
    set_target_properties(ClassicShareUDP_ADEV PROPERTIES
        OUTPUT_NAME ClassicShareUDP_ADEV.flt
        COMPILE_FLAGS "-ffunction-sections -mcpu=68020 -O2 -Wall -Wextra -Wno-unused-parameter"
        LINK_FLAGS "-Wl,--mac-flat -nostdlib")
    set_target_properties(ClassicShareUDP_ATLK PROPERTIES
        OUTPUT_NAME ClassicShareUDP_ATLK.flt
        LINK_FLAGS "-Wl,--mac-flat")
    # C file needs -mpcrel for position-independent code
    set_source_files_properties(classicshare_udp_atlk.c PROPERTIES
        COMPILE_FLAGS "-ffunction-sections -mcpu=68020 -O2 -Wall -Wextra -Wno-unused-parameter -fPIC -mpcrel")
    # Assembly file uses explicit PC-relative where needed, no -mpcrel flag
    set_source_files_properties(classicshare_udp_atlk_entry.s PROPERTIES
        COMPILE_FLAGS "-mcpu=68020")

    # ATLK needs OpenTransport libraries for UDP networking
    target_link_libraries(ClassicShareUDP_ATLK Interface OpenTransportApp OpenTransport OpenTptInet OpenTptATalk)

    if (REZ_INCLUDE_PATH)
        set(REZ_INCLUDE_FLAG -I${REZ_INCLUDE_PATH})
    endif()

    add_custom_command(
        OUTPUT ClassicShareUDP.bin ClassicShareUDP.dsk
        COMMAND ${REZ} ${REZ_INCLUDE_FLAG}
                ${CMAKE_CURRENT_SOURCE_DIR}/classicshare_udp.r
                -D ADEV_FLT=\\"ClassicShareUDP_ADEV.flt\\"
                -D ATLK_FLT=\\"ClassicShareUDP_ATLK.flt\\"
                -o ClassicShareUDP.bin
                --cc ClassicShareUDP.dsk
                --cc ClassicShareUDP
                -t adev
                -c RCB2
        DEPENDS ClassicShareUDP_ADEV ClassicShareUDP_ATLK classicshare_udp.r)
    add_custom_target(ClassicShareUDP_ADEV_BUILD ALL DEPENDS ClassicShareUDP.dsk)
endif()
