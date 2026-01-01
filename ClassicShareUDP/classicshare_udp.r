#include "Types.r"
#include "Dialogs.r"
#include "Controls.r"
#include "Finder.r"
#include "Icons.r"
#include "Retro68.r"

type 'adev' {
    RETRO68_CODE_TYPE
};

type 'atlk' {
    RETRO68_CODE_TYPE
};

resource 'adev' (172, "adev", locked) {
    dontBreakAtEntry, $$read(ADEV_FLT)
};

resource 'atlk' (172, "atlk", locked, sysHeap) {
    dontBreakAtEntry, $$read(ATLK_FLT)
};

resource 'STR ' (129, "Username") {
    "user"
};

resource 'STR ' (130, "Password") {
    "pass"
};

resource 'STR ' (-4032, "ADEV Name") {
    "ClassicShare UDP"
};

resource 'FREF' (-4032) {
    'adev',
    0,
    ""
};

resource 'BNDL' (-4032) {
    'atlk',
    0,
    {
        'ICN#',
        {
            0, -4032
        },
        'FREF',
        {
            0, -4032
        }
    }
};

resource 'ICN#' (-4032) {
    {
        $"0000 0000 0000 0000 0000 0000 0000 0000"
        $"0000 0000 0000 0000 0000 0000 0000 0000"
        $"0000 0000 0000 0000 0000 0000 0000 0000"
        $"0000 0000 0000 0000 0000 0000 0000 0000"
        $"0000 0000 0000 0000 0000 0000 0000 0000"
        $"0000 0000 0000 0000 0000 0000 0000 0000"
        $"0000 0000 0000 0000 0000 0000 0000 0000"
        $"0000 0000 0000 0000 0000 0000 0000 0000"
    }
};


resource 'DLOG' (128, "ClassicShare UDP Options") {
    {64, 72, 232, 392},
    dBoxProc,
    visible,
    goAway,
    0x0,
    128,
    "ClassicShare UDP Options",
    centerMainScreen
};

resource 'DITL' (128, "ClassicShare UDP Options") {
    {
        {12, 12, 28, 300},
        CheckBox { enabled, "Bridge to EtherTalk" };

        {32, 12, 48, 300},
        CheckBox { enabled, "Bridge to LocalTalk" };

        {52, 12, 68, 300},
        CheckBox { enabled, "Enable full bridge (TODO)" };

        {72, 12, 88, 300},
        CheckBox { enabled, "Use node-map (TODO)" };

        {92, 12, 108, 300},
        CheckBox { enabled, "Use multicast bus (TODO)" };

        {112, 12, 128, 60},
        StaticText { enabled, "Debug:" };

        {112, 70, 128, 150},
        RadioButton { enabled, "Disabled" };

        {112, 152, 128, 228},
        RadioButton { enabled, "MacsBug" };

        {112, 230, 128, 300},
        RadioButton { enabled, "Serial" };

        {132, 12, 148, 300},
        CheckBox { enabled, "Trace packets (noisy)" };

        {152, 12, 168, 300},
        StaticText { enabled, "Status: unknown" };

        {172, 12, 204, 300},
        StaticText { enabled, "Full bridge can create loops. Node-map and multicast are disabled until implemented." };

        {208, 164, 228, 224},
        Button { enabled, "OK" };

        {208, 236, 228, 306},
        Button { enabled, "Cancel" };
    }
};

resource 'ALRT' (129, "ClassicShare UDP Error") {
    {80, 80, 200, 440},
    129,
    {
        OK, visible, sound1,
        OK, visible, sound1,
        OK, visible, sound1,
        OK, visible, sound1
    },
    alertPositionMainScreen
};

resource 'DITL' (129, "ClassicShare UDP Error") {
    {
        {16, 16, 80, 344},
        StaticText { enabled, "^0" };

        {88, 140, 108, 220},
        Button { enabled, "OK" };
    }
};
