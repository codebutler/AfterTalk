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
    chat/Links.c
    chat/RoomList.c
    chat/Script.c
    chat/Speech.c
    chat/Support.c
    chat/Chat.r
    appletalk/AppleTalkDrivers.c
)
set_target_properties(AfterTalkChat PROPERTIES C_STANDARD 11 COMPILE_OPTIONS "${OPTIONS}" LINK_FLAGS "${LINKING}")

add_application(ChatProbe
    CREATOR ATcp
    chat-probe/ChatProbe.c
    chat-probe/ChatProbe.r
    appletalk/AppleTalkDrivers.c
)
set_target_properties(ChatProbe PROPERTIES C_STANDARD 11 COMPILE_OPTIONS "${OPTIONS}" LINK_FLAGS "${LINKING}")
