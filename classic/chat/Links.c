// Links.c
// Web addresses in messages, which a click opens. Internet Config knows the person's web browser. It is part of
// the system from Mac OS 8 on, and an extension that many people installed before that. Without it, addresses are
// plain text.
//
// References:
// - Inside Macintosh: More Macintosh Toolbox, Chapter 6 "Component Manager"
// - Internet Config Programming Documentation, and the numbers of its routines as published in the public domain
//   in ICComponentSelectors.h and ICCAPI.h of Apple's sample "PGPuam"

#include "Chat.h"

enum {
    kConfigType = 'PREF', kConfigSubtype = 'ICAp',
};

// The trap words are from the assembly-language summary of the Component Manager.
pascal ComponentInstance OpenConfig(OSType type, OSType subtype) M68K_INLINE(0x7021, 0xA82A);  // _OpenDefaultComponent
pascal OSErr CloseConfig(ComponentInstance config) M68K_INLINE(0x7008, 0xA82A);                // _CloseComponent
// Routines of the component: the size of the parameters after the first, the number of the routine, and the trap.
pascal long ConfigStart(ComponentInstance config, OSType creator) M68K_INLINE(0x2F3C, 4, 0, 0x7000, 0xA82A);
pascal long ConfigStop(ComponentInstance config) M68K_INLINE(0x2F3C, 0, 1, 0x7000, 0xA82A);
pascal long ConfigFindFile(ComponentInstance config, short count, Ptr folders) M68K_INLINE(0x2F3C, 6, 2, 0x7000, 0xA82A);
pascal long ConfigLaunch(ComponentInstance config, ConstStringPtr hint, Ptr text, long length, long *start, long *end)
    M68K_INLINE(0x2F3C, 20, 17, 0x7000, 0xA82A);

static ComponentInstance OpenInternetConfig(void) {
    ComponentInstance config;
    long answer;
    if (Gestalt('cpnt', &answer) != noErr) return NULL;
    config = OpenConfig(kConfigType, kConfigSubtype);
    if (config == NULL) return NULL;
    if (ConfigStart(config, 'ATch') == noErr) {
        // No folders of our own: the Preferences folder.
        if (ConfigFindFile(config, 0, NULL) == noErr) return config;
        ConfigStop(config);
    }
    CloseConfig(config);
    return NULL;
}

static void CloseInternetConfig(ComponentInstance config) {
    ConfigStop(config);
    CloseConfig(config);
}

Boolean CanOpenLinks(void) {
    static char known;  // 1 for no, 2 for yes
    if (known == 0) {
        ComponentInstance config = OpenInternetConfig();
        known = config == NULL ? 1 : 2;
        if (config != NULL) CloseInternetConfig(config);
    }
    return known == 2;
}

static Boolean StartsWith(const unsigned char *text, short length, ConstStringPtr start) {
    short i;
    if (length <= start[0]) return false;  // There must be something after it
    for (i = 0; i < start[0]; i++) {
        unsigned char letter = text[i];
        if (letter >= 'A' && letter <= 'Z') letter += 'a' - 'A';
        if (letter != start[i + 1]) return false;
    }
    return true;
}

static Boolean IsLetterOrDigit(unsigned char c) {
    return (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c >= 0x80;
}

// Addresses that only show something. Others, such as `file:` or `afp:`, could do more than the person expects.
static Boolean IsLinkStart(const unsigned char *text, short length) {
    return StartsWith(text, length, "\phttp://") || StartsWith(text, length, "\phttps://")
        || StartsWith(text, length, "\pftp://") || StartsWith(text, length, "\pgopher://")
        || StartsWith(text, length, "\pwww.");
}

Boolean FindLink(const unsigned char *text, short length, short from, short *start, short *end) {
    short i, stop;
    short open;  // Brackets
    for (i = from; i < length; i++) {
        if (i > 0 && IsLetterOrDigit(text[i - 1])) continue;
        if (!IsLinkStart(text + i, length - i)) continue;
        open = 0;
        for (stop = i; stop < length; stop++) {
            unsigned char c = text[stop];
            if (c <= ' ' || c >= 0x7F || c == '<' || c == '>' || c == '"') break;
            if (c == '(') open++;
            if (c == ')') open--;
        }
        // The end of a sentence is not part of the address, nor is a bracket that was opened before it.
        while (stop > i) {
            unsigned char c = text[stop - 1];
            if (c != '.' && c != ',' && c != ';' && c != ':' && c != '!' && c != '?' && c != '\''
                && !(c == ')' && open < 0)) break;
            if (c == ')') open++;
            stop--;
        }
        if (stop - i > kMaxLink || !IsLinkStart(text + i, stop - i)) continue;
        *start = i;
        *end = stop;
        return true;
    }
    return false;
}

void OpenLink(const unsigned char *text, short length) {
    Str255 link;
    ComponentInstance config;
    long start = 0, end, error = -1;
    if (length > kMaxLink) return;
    CopyString(link, StartsWith(text, length, "\pwww.") ? "\phttp://" : "\p", 255);
    BlockMove((Ptr)text, (Ptr)link + 1 + link[0], length);
    link[0] += length;
    end = link[0];
    config = OpenInternetConfig();
    if (config != NULL) {
        error = ConfigLaunch(config, "\p", (Ptr)link + 1, link[0], &start, &end);
        CloseInternetConfig(config);
    }
    if (error != noErr) {
        Str255 more;
        NumToString(error, link);
        CopyString(more, "\p Choose a web browser in the Internet control panel or in Internet Config. (Error ", 255);
        AppendString(more, link, 255);
        AppendString(more, "\p)", 255);
        Tell("\pThe web page could not be opened.", more);
    }
}
