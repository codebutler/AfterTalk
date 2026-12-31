// A LocalTalk cable with a simulated TashTalk adapter for each path given. tashtalk_cable.py builds and starts it.
//
//     tashtalk_cable tashtalk_chip.so firmware.hex /tmp/adapter-a /tmp/adapter-b
#include <dlfcn.h>
#include <fcntl.h>
#include <pty.h>
#include <sys/stat.h>
#include <termios.h>
#include <unistd.h>

#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <string>
#include <thread>
#include <vector>

#include "tashtalk_chip.h"

namespace {

using Clock = std::chrono::steady_clock;

// The chips take turns of 5 microseconds. A change of the line reaches the others a little more than one turn later,
// so it is never in their past. LocalTalk allows 200 microseconds for an answer.
const uint64_t TURN = 40, LINE_DELAY = TURN + 8;
const uint64_t SERIAL_INTERVAL = CYCLES_PER_SECOND / 1000;

struct Adapter {
    int terminal;
    decltype(&chip_run) run;
    decltype(&chip_line) line;
    decltype(&chip_serial) serial;
    bool driving = false, level = true;  // What it puts on the line
    bool hears = true;                   // What the others put there
    std::string output;
};

struct Change {
    uint64_t when;
    Adapter *from;
    bool driving, level;
};

std::vector<Adapter> adapters;
Adapter *running;
std::vector<Change> changes;

[[noreturn]] void fail(const std::string &problem) {
    fprintf(stderr, "%s\n", problem.c_str());
    exit(1);
}

void plug_in(Adapter &adapter, const char *library, const char *firmware, const char *path) {
    void *chip = dlmopen(LM_ID_NEWLM, library, RTLD_NOW);  // A copy of its own, with its own gpsim
    if (!chip) fail(dlerror());
    adapter.run = reinterpret_cast<decltype(&chip_run)>(dlsym(chip, "chip_run"));
    adapter.line = reinterpret_cast<decltype(&chip_line)>(dlsym(chip, "chip_line"));
    adapter.serial = reinterpret_cast<decltype(&chip_serial)>(dlsym(chip, "chip_serial"));
    auto open = reinterpret_cast<decltype(&chip_open)>(dlsym(chip, "chip_open"));

    int host;  // Kept open, so the device stays usable between two programs
    char name[256];
    if (openpty(&adapter.terminal, &host, name, nullptr, nullptr)) fail("No terminal device is available");
    termios settings;
    tcgetattr(host, &settings);
    cfmakeraw(&settings);
    tcsetattr(host, TCSANOW, &settings);
    fcntl(adapter.terminal, F_SETFL, O_NONBLOCK);
    struct stat existing;
    if (!lstat(path, &existing) && S_ISLNK(existing.st_mode)) unlink(path);  // Left from an earlier run
    if (symlink(name, path)) fail(std::string("Can't create ") + path);

    running = &adapter;
    bool opened = open(firmware, {
        [](uint64_t when, bool driving, bool level) { changes.push_back({when, running, driving, level}); },
        [](uint8_t byte) { running->output.push_back(byte); },
    });
    if (!opened) fail(std::string("Can't load ") + firmware);
}

void exchange_serial(Adapter &adapter) {
    uint8_t bytes[256];
    if (adapter.serial(nullptr, 0) < sizeof bytes) {  // The terminal device makes the host wait
        ssize_t count = read(adapter.terminal, bytes, sizeof bytes);
        if (count > 0) adapter.serial(bytes, count);
    }
    if (!adapter.output.empty()) {
        ssize_t count = write(adapter.terminal, adapter.output.data(), adapter.output.size());
        if (count > 0) adapter.output.erase(0, count);
    }
}

// What the receiver of `adapter` hears. An idle line reads as high (transceivers.md), and a low bit wins a collision.
bool heard_by(const Adapter &adapter) {
    return std::all_of(adapters.begin(), adapters.end(), [&](const Adapter &other) {
        return &other == &adapter || !other.driving || other.level;
    });
}

void take_turns(uint64_t until) {
    for (Adapter &adapter : adapters) {
        running = &adapter;
        adapter.run(until);
    }
    std::stable_sort(changes.begin(), changes.end(), [](const Change &a, const Change &b) { return a.when < b.when; });
    for (const Change &change : changes) {
        change.from->driving = change.driving;
        change.from->level = change.level;
        for (Adapter &adapter : adapters) {
            if (heard_by(adapter) == adapter.hears) continue;
            adapter.hears = !adapter.hears;
            adapter.line(change.when + LINE_DELAY, adapter.hears);
        }
    }
    changes.clear();
}

}  // namespace

int main(int count, char **arguments) {
    if (count < 4) fail("Usage: tashtalk_cable <chip library> <firmware> <device path>...");
    adapters.resize(count - 3);
    for (int i = 3; i < count; i++) plug_in(adapters[i - 3], arguments[1], arguments[2], arguments[i]);
    puts("ready");
    fflush(stdout);

    auto next = Clock::now();
    for (uint64_t cycle = 0;;) {
        for (Adapter &adapter : adapters) exchange_serial(adapter);
        for (uint64_t end = cycle + SERIAL_INTERVAL; cycle < end; cycle += TURN) take_turns(cycle + TURN);
        next += std::chrono::milliseconds(1);
        // On a busy computer the chips run slower than real ones, and don't hurry afterwards.
        next = std::max(next, Clock::now() - std::chrono::milliseconds(20));
        std::this_thread::sleep_until(next);
    }
}
