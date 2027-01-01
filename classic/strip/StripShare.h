// StripShare.h
// What AfterTalk Chat and its Control Strip module know together. The module keeps one record in the system heap
// and tells where with `Gestalt` and the program's creator, 'ATch'. The program writes in it, if it is there.

#ifndef AFTERTALK_STRIP_SHARE_H
#define AFTERTALK_STRIP_SHARE_H

enum { kChatCreator = 'ATch', kShareVersion = 1 };

typedef struct {
    short version;
    short unread;  // Messages that came in the background
} StripShare;

#endif
