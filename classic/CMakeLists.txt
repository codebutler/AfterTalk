# AfterTalk's own programs for classic Macs, built with Retro68. See README.md.
cmake_minimum_required(VERSION 3.13)
project(AfterTalkClassic C)

set(OPTIONS "-Os;-Wall;-Wextra;-Wno-multichar;-Wno-pointer-sign;--param=min-pagesize=0;-ffunction-sections")
set(LINKING "-Wl,-gc-sections -Wl,--mac-single")

# The chat program for people.
add_application(AfterTalkChat
    TYPE APPL
    CREATOR ATch
    chat/Main.c
    chat/ChatWindow.c
    chat/Connection.c
    chat/Drag.c
    chat/Glyphs.c
    chat/Links.c
    chat/Palette.c
    chat/Files.c
    chat/Pictures.c
    chat/PeopleList.c
    chat/RoomList.c
    chat/Script.c
    chat/Speech.c
    chat/Support.c
    chat/Chat.r
    appletalk/AppleTalkDrivers.c
)
set_target_properties(AfterTalkChat PROPERTIES C_STANDARD 11 COMPILE_OPTIONS "${OPTIONS}" LINK_FLAGS "${LINKING}")

# Its module for the Control Strip: one piece of code in a resource of a file of type `sdev`.
add_executable(ChatStrip strip/StripModule.c)
set_target_properties(ChatStrip PROPERTIES OUTPUT_NAME ChatStrip.flt C_STANDARD 11 COMPILE_OPTIONS "${OPTIONS}"
    LINK_FLAGS "-Wl,--mac-flat -Wl,-eCHATSTRIP -Wl,-gc-sections")
add_custom_command(
    OUTPUT AfterTalkChatStrip.bin
    COMMAND ${REZ} -I${REZ_INCLUDE_PATH} ${CMAKE_CURRENT_SOURCE_DIR}/strip/StripModule.r
        -o AfterTalkChatStrip.bin -t sdev -c ATch
    DEPENDS ChatStrip strip/StripModule.r chat/SmallIcon.r)
add_custom_target(AfterTalkChatStrip ALL DEPENDS AfterTalkChatStrip.bin)

add_application(ChatProbe
    CREATOR ATcp
    chat-probe/ChatProbe.c
    chat-probe/ChatProbe.r
    appletalk/AppleTalkDrivers.c
)
set_target_properties(ChatProbe PROPERTIES C_STANDARD 11 COMPILE_OPTIONS "${OPTIONS}" LINK_FLAGS "${LINKING}")
