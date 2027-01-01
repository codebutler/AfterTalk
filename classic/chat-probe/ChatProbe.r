// Resources of the test program.
#include "Multiverse.r"

// The memory that the finished chat program should get along with: 384 KB. A System 6 Mac without
// MultiFinder ignores this and gives a program all the memory there is.
resource 'SIZE' (-1) {
    reserved,
    acceptSuspendResumeEvents,
    reserved,
    canBackground,
    doesActivateOnFGSwitch,
    backgroundAndForeground,
    dontGetFrontClicks,
    ignoreChildDiedEvents,
    is32BitCompatible,
    notHighLevelEventAware,
    onlyLocalHLEvents,
    notStationeryAware,
    dontUseTextEditServices,
    notDisplayManagerAware,
    reserved,
    reserved,
    384 * 1024,
    384 * 1024
};
