// What tashtalk_cable.cc and its copies of tashtalk_chip.cc know about each other. Times are in instruction cycles.
#pragma once
#include <cstddef>
#include <cstdint>

const uint64_t CYCLES_PER_SECOND = 8000000;  // The firmware sets the chip's clock to 32 MHz

struct ChipEvents {
    void (*line)(uint64_t when, bool driving, bool level);  // The chip drives the LocalTalk line, or lets go of it
    void (*serial)(uint8_t byte);                           // The chip has sent a byte to its host
};

extern "C" {
bool chip_open(const char *firmware, ChipEvents events);
void chip_run(uint64_t until);
void chip_line(uint64_t when, bool level);                     // Another adapter changes the line
size_t chip_serial(const uint8_t *bytes, size_t count);        // The host sends bytes; returns how many still wait
}
