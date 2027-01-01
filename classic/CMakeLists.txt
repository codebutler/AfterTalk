# AfterTalk's own programs for classic Macs, built with Retro68. See README.md.
cmake_minimum_required(VERSION 3.13)
project(AfterTalkClassic C)

add_application(ChatProbe
    CREATOR ATcp
    chat-probe/ChatProbe.c
    chat-probe/ChatProbe.r
    appletalk/AppleTalkDrivers.c
)
set_target_properties(ChatProbe PROPERTIES
    C_STANDARD 11
    COMPILE_OPTIONS "-Os;-Wall;-Wextra;-Wno-multichar;-Wno-pointer-sign;--param=min-pagesize=0;-ffunction-sections"
    LINK_FLAGS "-Wl,-gc-sections -Wl,--mac-single"
)

add_application(FontProbe CREATOR ATfp font-probe/FontProbe.c font-probe/FontProbe.r font-probe/Fonts.r)
set_target_properties(FontProbe PROPERTIES C_STANDARD 11 COMPILE_OPTIONS "${OPTIONS}" LINK_FLAGS "${LINKING}")
