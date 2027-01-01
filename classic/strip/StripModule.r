// StripModule.r
// The file of the Control Strip module. See StripModule.c.

#include "Multiverse.r"
#include "../chat/SmallIcon.r"

data 'sdev' (0, locked) {
    $$read("ChatStrip.flt")
};

resource 'vers' (1) {
    0x00, 0x10, development, 0x01, verUS,
    "0.1",
    "0.1, AfterTalk"
};
