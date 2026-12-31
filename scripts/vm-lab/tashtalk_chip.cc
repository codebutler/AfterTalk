// The microcontroller of one TashTalk adapter (PIC12F1840), running the adapter's real firmware in gpsim.
//
// This is a shared object that tashtalk_cable.cc loads once for each adapter, because gpsim keeps its clock in global
// variables, so one copy of it can simulate only one chip.
#include <algorithm>
#include <cstdio>
#include <deque>
#include <iostream>
#include <utility>

#include <gpsim/breakpoints.h>
#include <gpsim/gpsim_time.h>
#include <gpsim/interface.h>
#include <gpsim/p1xf1xxx.h>
#include <gpsim/sim_context.h>
#include <gpsim/stimuli.h>

#include "tashtalk_chip.h"

namespace {

const uint64_t BIT = CYCLES_PER_SECOND / 1000000;  // The serial port runs at 1 Mbit/s
enum Register : unsigned { PIR1_ADDRESS = 0x11, TMR2_ADDRESS = 0x1a, PR2_ADDRESS = 0x1b, T2CON_ADDRESS = 0x1c, TXREG_ADDRESS = 0x19a };
enum InterruptFlag : unsigned { TMR2IF = 0x02, TXIF = 0x10 };  // In PIR1

// gpsim ignores the TRIS instruction on this kind of PIC, and the firmware turns its line driver on and off with it.
struct Chip : P12F1840 {
    Chip() : P12F1840("tashtalk", "TashTalk") {}
    void tris_instruction(unsigned int port) override {
        if (port == 5) m_trisa->put(Wreg->value.get());
    }
};

Chip *chip;
ChipEvents events;

uint64_t now() { return get_cycles().get(); }

// A wire on one pin of the chip.
class Wire : public stimulus {
public:
    enum Kind { INPUT, OUTPUT };

    Wire(int pin, const char *name, Kind kind)
        : stimulus(name, kind == INPUT ? 5.0 : 0.0, kind == INPUT ? 1e5 : 1e9), node(new Stimulus_Node(name)) {
        node->attach_stimulus(chip->get_pin(pin));
        node->attach_stimulus(this);
    }

    // The chip's own output is stronger, so this has no effect while the pin is an output.
    void drive(bool high) {
        set_Vth(high ? 5.0 : 0.0);
        node->update();
    }

    void set_nodeVoltage(double volts) override {
        stimulus::set_nodeVoltage(volts);
        if ((volts > 2.5) == level) return;
        level = !level;
        if (changed) changed();
    }

    bool level = true;
    void (*changed)() = nullptr;

private:
    Stimulus_Node *node;
};

Wire *line, *driver_enable, *serial_in, *hold;  // `hold` is high while the host must not send

// Changes of the line made by other adapters, each delivered at its own cycle.
struct LineInput : TriggerObject {
    std::deque<std::pair<uint64_t, bool>> due;

    void add(uint64_t when, bool level) {
        due.emplace_back(when, level);
        if (due.size() == 1) wait();
    }
    void wait() { get_cycles().set_break(std::max(due.front().first, now() + 1), this); }
    void callback() override {
        line->drive(due.front().second);
        due.pop_front();
        if (!due.empty()) wait();
    }
} line_input;

// The host's side of the serial port. It starts no byte while the chip asks it to hold.
struct Host : TriggerObject {
    std::deque<uint8_t> waiting;
    unsigned bits = 0;
    bool sending = false;

    void send() {
        if (sending || waiting.empty() || hold->level) return;
        sending = true;
        bits = 0x200 | waiting.front() << 1;  // Start bit, eight data bits, stop bit
        waiting.pop_front();
        get_cycles().set_break(now() + 1, this);
    }
    void callback() override {
        if (bits) {
            serial_in->drive(bits & 1);
            bits >>= 1;
            get_cycles().set_break(now() + BIT, this);
        } else {
            sending = false;
            send();
        }
    }
} host;

void set_flag(InterruptFlag flag, bool on) {
    RegisterValue &flags = chip->registers[PIR1_ADDRESS]->value;
    flags.put((flags.get() & ~flag) | (on ? flag : 0));
}

// The chip's serial transmitter: TXREG and the shift register behind it. gpsim's own loses the second of two bytes
// written in consecutive instructions, which is how the firmware writes its escape sequences.
struct Transmitter : sfr_register, TriggerObject {
    bool sending = false, full = false;
    uint8_t shifting = 0;

    Transmitter() : sfr_register(chip, "txreg", "USART Transmit Register") { set_flag(TXIF, true); }

    void put(unsigned int byte) override {
        value.put(byte & 0xff);
        full = true;
        set_flag(TXIF, false);
        if (!sending) callback();
    }
    void put_value(unsigned int byte) override { put(byte); }
    void callback() override {
        if (sending) events.serial(shifting);
        sending = full;
        if (!sending) return;
        shifting = value.get();
        full = false;
        set_flag(TXIF, true);
        get_cycles().set_break(now() + 10 * BIT, this);
    }
};

// Timer2, which the firmware uses for its delays: it sets PR2, turns the timer on, clears TMR2 and waits for TMR2IF.
// With gpsim's own, writing PR2 can set the end of the period in the past, and then all of gpsim's clock events stop.
// Nothing reads TMR2, so it does not count here.
struct Timer2 : TriggerObject {
    struct Setting : sfr_register {
        Timer2 *timer;
        bool restarts;  // Whether writing it clears the prescaler and postscaler
        Setting(Timer2 *timer, const char *name, bool restarts)
            : sfr_register(chip, name, "Timer2"), timer(timer), restarts(restarts) {}
        void put(unsigned int byte) override {
            value.put(byte & 0xff);
            if (restarts) timer->restart();
        }
        void put_value(unsigned int byte) override { put(byte); }
    };

    Setting count{this, "tmr2", true}, period{this, "pr2", false}, control{this, "t2con", true};
    bool running = false;

    void restart() {
        if (running) get_cycles().clear_break(this);
        unsigned bits = control.value.get();
        running = bits & 4;
        if (!running) return;
        const unsigned prescale[] = {1, 4, 16, 64};
        unsigned postscale = (bits >> 3 & 15) + 1;
        get_cycles().set_break(now() + (period.value.get() + 1) * prescale[bits & 3] * postscale, this);
    }
    void callback() override {
        running = false;
        set_flag(TMR2IF, true);
        restart();
    }
};

struct Stop : TriggerObject {
    void callback() override { bp.halt(); }
} stop;

}  // namespace

bool chip_open(const char *firmware, ChipEvents callbacks) {
    events = callbacks;
    // gpsim reports writes to addresses without memory. The firmware makes them for every frame, because it copies all
    // of it to where only the start fits, and the chip ignores them.
    std::cout.setstate(std::ios::failbit);
    initialize_gpsim_core();
    chip = new Chip;
    chip->create(0x7f, 256, 0x1b80);  // As in P12F1840::construct
    chip->create_invalid_registers();
    chip->create_symbols();
    CSimulationContext::GetContext()->add_processor(chip);
    FILE *file = fopen(firmware, "rb");
    bool loaded = file && chip->LoadProgramFile(firmware, file, "tashtalk");
    if (file) fclose(file);
    if (!loaded) return false;

    line = new Wire(2, "line", Wire::INPUT);
    driver_enable = new Wire(3, "driver enable", Wire::OUTPUT);
    hold = new Wire(5, "hold", Wire::OUTPUT);
    serial_in = new Wire(6, "serial in", Wire::INPUT);
    for (Wire *wire : {line, driver_enable, hold, serial_in}) wire->updateNode();
    line->changed = [] {
        if (driver_enable->level) events.line(now(), true, line->level);
    };
    driver_enable->changed = [] { events.line(now(), driver_enable->level, line->level); };
    hold->changed = [] { host.send(); };
    chip->registers[TXREG_ADDRESS] = new Transmitter;
    auto *timer = new Timer2;
    chip->registers[TMR2_ADDRESS] = &timer->count;
    chip->registers[PR2_ADDRESS] = &timer->period;
    chip->registers[T2CON_ADDRESS] = &timer->control;
    return true;
}

void chip_run(uint64_t until) {
    if (now() >= until) return;
    get_cycles().set_break(until, &stop);
    while (now() < until) chip->run(false);  // It can return early
}

void chip_line(uint64_t when, bool level) { line_input.add(when, level); }

size_t chip_serial(const uint8_t *bytes, size_t count) {
    host.waiting.insert(host.waiting.end(), bytes, bytes + count);
    host.send();
    return host.waiting.size();
}
