// Speech.c
// Reads messages aloud, if the person wants that, with a voice for each person. The Speech Manager is an extension
// for System 7 and a part of later systems. Without it, its item is not in the menu.
//
// References:
// - Inside Macintosh: Sound, Chapter 4 "Speech Manager"

#include "Chat.h"

enum {
    kSpeakers = 24,               // Whose voices are remembered
    kWaiting = 4,                 // More would fall behind what is on the screen
    kSpareMemory = 40 * 1024L,    // What a voice must leave for everything else
};

typedef struct {
    Str63 name;
    short voice;                  // For `GetIndVoice`, which counts from 1. 0 is the voice of the system
} Speaker;

typedef struct {
    short voice;
    short length;
    unsigned char text[kMaxText + 250];  // Emoji become longer. What is too long is not said to its end
} Speech;

static Speaker gSpeakers[kSpeakers];
static short gSpeakerCount, gVoiceCount;
static Speech *gQueue;            // The first is being spoken while there is a channel: it must not move
static short gQueued;
static SpeechChannel gChannel;
static Str63 gLastSpeaker;        // Whose name need not be said again

Boolean CanSpeak(void) {
    static char known;            // 1 for no, 2 for yes
    long answer;
    if (known == 0) {
        known = Gestalt(gestaltSpeechAttr, &answer) == noErr && (answer & 1) != 0
            && CountVoices(&gVoiceCount) == noErr && gVoiceCount > 0 ? 2 : 1;
    }
    return known == 2;
}

// MARK: - Voices

// Voices that are no man or woman are mostly for fun: bells, bubbles, whispers.
static Boolean IsGoodVoice(short voice) {
    VoiceSpec spec;
    VoiceDescription about;
    about.length = sizeof about;
    return GetIndVoice(voice, &spec) == noErr && GetVoiceDescription(&spec, &about, sizeof about) == noErr
        && about.gender != 0 && about.script == smRoman;
}

static Boolean IsTaken(short voice) {
    short i;
    for (i = 0; i < gSpeakerCount; i++) if (gSpeakers[i].voice == voice) return true;
    return false;
}

// The name decides, so that somebody mostly sounds the same the next day. A voice that somebody else has is
// only taken when there is no other.
static short ChooseVoice(ConstStringPtr name) {
    unsigned short sum = 0;
    short i, round;
    for (i = 1; i <= name[0]; i++) sum = sum * 31 + name[i];
    for (round = 0; round < 2; round++) {
        for (i = 0; i < gVoiceCount; i++) {
            short voice = 1 + (sum % gVoiceCount + i) % gVoiceCount;
            if ((round == 1 || !IsTaken(voice)) && IsGoodVoice(voice)) return voice;
        }
    }
    return 0;
}

static short VoiceOf(ConstStringPtr name) {
    short i;
    for (i = 0; i < gSpeakerCount; i++) {
        if (EqualString(gSpeakers[i].name, name, true, true)) return gSpeakers[i].voice;
    }
    if (gSpeakerCount == kSpeakers) gSpeakerCount = 0;  // Starts again. Most get the same voice
    i = ChooseVoice(name);
    CopyString(gSpeakers[gSpeakerCount].name, name, 63);
    gSpeakers[gSpeakerCount++].voice = i;
    return i;
}

// MARK: - Speaking

static void AddSpeech(Speech *speech, const unsigned char *text, short length) {
    short i = speech->length;
    speech->length += TextToRoman(text, length, speech->text + i, sizeof speech->text - i, true);
    for (; i < speech->length; i++) {
        // "[[" begins a command to the synthesizer (p. 4-23), which is not for others to give.
        if (speech->text[i] == '[' || speech->text[i] == ']' || speech->text[i] < ' ') speech->text[i] = ' ';
    }
}

static void RemoveFirst(void) {
    gQueued--;
    BlockMove((Ptr)(gQueue + 1), (Ptr)gQueue, gQueued * sizeof *gQueue);
}

void Speak(const ChatEvent *event) {
    Speech *speech;
    short from = 0, start, end;

    if (!gSettings.speaks || !CanSpeak()) return;
    if (gQueue == NULL) {
        if (FreeMem() < kSpareMemory) return;
        gQueue = (Speech *)NewPtr(kWaiting * sizeof *gQueue);
        if (gQueue == NULL) return;
    }
    if (gQueued == kWaiting) {
        // The oldest that is not being spoken.
        gQueued--;
        BlockMove((Ptr)(gQueue + 2), (Ptr)(gQueue + 1), (gQueued - 1) * sizeof *gQueue);
        gLastSpeaker[0] = 0;
    }
    speech = &gQueue[gQueued++];
    speech->voice = VoiceOf(event->name);
    speech->length = 0;
    if (event->kind == kEventAction || !EqualString(gLastSpeaker, event->name, true, true)) {
        AddSpeech(speech, event->name + 1, event->name[0]);
        AddSpeech(speech, event->kind == kEventAction ? "\p " + 1 : "\p: " + 1, event->kind == kEventAction ? 1 : 2);
    }
    CopyString(gLastSpeaker, event->name, 63);
    // Nobody wants to hear an address spelled out. 
    while (FindLink(event->text, event->length, from, &start, &end)) {
        AddSpeech(speech, event->text + from, start - from);
        AddSpeech(speech, "\plink" + 1, 4);
        from = end;
    }
    AddSpeech(speech, event->text + from, event->length - from);
}

static Boolean OpenChannel(short voice) {
    VoiceSpec spec;
    if (voice != 0 && GetIndVoice(voice, &spec) == noErr && NewSpeechChannel(&spec, &gChannel) == noErr) {
        if (FreeMem() >= kSpareMemory) return true;
        DisposeSpeechChannel(gChannel);
    }
    gChannel = NULL;
    if (NewSpeechChannel(NULL, &gChannel) == noErr) {
        if (FreeMem() >= kSpareMemory) return true;
        DisposeSpeechChannel(gChannel);
    }
    gChannel = NULL;
    return false;
}

void RunSpeech(void) {
    if (gChannel != NULL) {
        if (SpeechBusy() != 0) return;
        DisposeSpeechChannel(gChannel);
        gChannel = NULL;
        RemoveFirst();
    }
    if (gQueued == 0) return;
    if (!OpenChannel(gQueue[0].voice)) {
        RemoveFirst();
    } else if (SpeakText(gChannel, gQueue[0].text, gQueue[0].length) != noErr) {
        DisposeSpeechChannel(gChannel);
        gChannel = NULL;
        RemoveFirst();
    }
}

void EndSpeech(void) {
    if (gChannel != NULL) DisposeSpeechChannel(gChannel);  // Also stops it
    gChannel = NULL;
    gQueued = 0;
    gLastSpeaker[0] = 0;
    if (gQueue != NULL) DisposePtr((Ptr)gQueue);
    gQueue = NULL;
}
