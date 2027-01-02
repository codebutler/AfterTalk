// Drag.c
// Text dragged out of a conversation, to the Finder or another program, and text dropped in the field to write
// in. The Drag Manager is part of System 7.5 and later. Without it, a drag in a text selects, as always.
//
// References:
// - The Drag Manager as Apple's sample program "MenuScripter" uses it (MSDrag.c). No code was taken from it
// - Inside Macintosh: Text, Chapter 2 "TextEdit"

#include "Chat.h"

enum {
    kTheText = 1,                 // We drag one item at a time. Its number is ours to choose
    kLongestDrop = 32000,
};

static Boolean gIsLit;            // The field that a drop would go in

static Boolean CanDrag(void) {
    static char known;            // 1 for no, 2 for yes
    long answer;
    if (known == 0) known = Ask('drag', &answer) && (answer & 1) != 0 ? 2 : 1;
    return known == 2;
}

// MARK: - Dropping

// Finds a file, which can go to one person.
static Boolean FindFile(DragRef drag, HFSFlavor *file) {
    DragItemRef item;
    Size size = sizeof *file;
    UInt16 count = 0;
    CountDragItems(drag, &count);
    // One at a time. A folder or a disk has a type of its own, and can't be sent.
    return count == 1 && GetDragItemReferenceNumber(drag, 1, &item) == noErr
        && GetFlavorData(drag, item, flavorTypeHFS, file, &size, 0) == noErr && file->fileType != 'fold' && file->fileType != 'disk';
}

// Finds words, in UTF-8 if there are some.
static Boolean FindWords(DragRef drag, DragItemRef *item, Size *size, FlavorType *type) {
    UInt16 count = 0, i;
    CountDragItems(drag, &count);
    for (i = 1; i <= count; i++) {
        if (GetDragItemReferenceNumber(drag, i, item) != noErr) continue;
        *type = kTextFlavor;
        if (GetFlavorDataSize(drag, *item, *type, size) == noErr && *size > 0) return true;
        *type = 'TEXT';
        if (GetFlavorDataSize(drag, *item, *type, size) == noErr && *size > 0) return true;
    }
    return false;
}

static pascal OSErr Track(DragTrackingMessage message, WindowRef window, void *reference, DragRef drag) {
    DragItemRef item;
    Size size;
    FlavorType type;
    Point where;
    Rect frame;
    RgnHandle region;
    Boolean isInside;
    HFSFlavor file;
    (void)reference;
    switch (message) {
    case kDragTrackingEnterHandler:
        gIsLit = false;
        return FindWords(drag, &item, &size, &type) || (CanSendFile(window) && FindFile(drag, &file)) ? noErr : dragNotAcceptedErr;
    case kDragTrackingInWindow:
        SetPort(window);
        GetInputFrame(window, &frame);
        GetDragMouse(drag, &where, NULL);
        GlobalToLocal(&where);
        isInside = PtInRect(where, &frame);
        if (isInside == gIsLit) break;
        gIsLit = isInside;
        if (!isInside) {
            HideDragHilite(drag);
        } else if ((region = NewRgn()) != NULL) {
            RectRgn(region, &frame);
            ShowDragHilite(drag, region, true);
            DisposeRgn(region);
        }
        break;
    case kDragTrackingLeaveWindow:
        if (gIsLit) HideDragHilite(drag);
        gIsLit = false;
        break;
    }
    return noErr;
}

static pascal OSErr Receive(WindowRef window, void *reference, DragRef drag) {
    DragItemRef item;
    Size size;
    FlavorType type;
    Point where;
    Rect frame;
    Handle words;
    OSErr error;
    HFSFlavor file;
    (void)reference;
    SetPort(window);
    GetInputFrame(window, &frame);
    GetDragMouse(drag, &where, NULL);
    GlobalToLocal(&where);
    // The Drag Manager lets the outline fly back then.
    if (!PtInRect(where, &frame)) return dragNotAcceptedErr;
    if (CanSendFile(window) && FindFile(drag, &file)) {
        if (gIsLit) HideDragHilite(drag);
        gIsLit = false;
        return DropFile(window, file.fileSpec.vRefNum, file.fileSpec.parID, file.fileSpec.name) ? noErr : dragNotAcceptedErr;
    }
    if ( !FindWords(drag, &item, &size, &type) || size > kLongestDrop) return dragNotAcceptedErr;
    if (gIsLit) HideDragHilite(drag);
    gIsLit = false;
    words = NewHandle(size);
    if (words == NULL) return memFullErr;
    HLock(words);
    error = GetFlavorData(drag, item, type, *words, &size, 0);
    HUnlock(words);
    if (error == noErr && !DropInChatWindow(window, words, type == kTextFlavor, where)) error = dragNotAcceptedErr;
    DisposeHandle(words);
    return error;
}

void AcceptDrops(WindowPtr window) {
    if (!CanDrag()) return;
    if (InstallTrackingHandler(NewDragTrackingHandlerUPP(Track), window, NULL) != noErr) return;
    if (InstallReceiveHandler(NewDragReceiveHandlerUPP(Receive), window, NULL) != noErr) {
        RemoveTrackingHandler(NewDragTrackingHandlerUPP(Track), window);
    }
}

void StopDrops(WindowPtr window) {
    if (!CanDrag()) return;
    RemoveTrackingHandler(NewDragTrackingHandlerUPP(Track), window);
    RemoveReceiveHandler(NewDragReceiveHandlerUPP(Receive), window);
}

// MARK: - Dragging

static void AddRect(RgnHandle region, short left, short top, short right, short bottom, const Rect *view) {
    RgnHandle one = NewRgn();
    Rect rect;
    if (one == NULL) return;
    SetRect(&rect, left, top, right, bottom);
    if (SectRect(&rect, view, &rect)) {
        RectRgn(one, &rect);
        UnionRgn(region, one, region);
    }
    DisposeRgn(one);
}

// The bottom left of a character.
static Point PointOf(short offset, TEHandle text) {
    long place = TEGetPoint(offset, text);
    Point point;
    point.v = place >> 16;
    point.h = place;
    return point;
}

// The selection, in the window's coordinates.
static void SelectionRegion(TEHandle text, RgnHandle region) {
    Rect view = (*text)->viewRect;
    short height = TEGetHeight(1, 1, text);
    Point first = PointOf((*text)->selStart, text), last = PointOf((*text)->selEnd, text);
    if (first.v == last.v) {
        AddRect(region, first.h, first.v - height, last.h, last.v, &view);
        return;
    }
    AddRect(region, first.h, first.v - height, view.right, first.v, &view);
    AddRect(region, view.left, first.v, view.right, last.v - height, &view);
    AddRect(region, view.left, last.v - height, last.h, last.v, &view);
}

Boolean DragSelection(TEHandle text, const EventRecord *event) {
    short start = (*text)->selStart, length = (*text)->selEnd - start;
    Point where = event->where, origin = {0, 0};
    RgnHandle region, inside;
    Rect bounds;
    DragRef drag;
    OSErr error;
    Handle words, roman;

    if (!CanDrag() || length == 0 || (region = NewRgn()) == NULL) return false;
    GlobalToLocal(&where);
    SelectionRegion(text, region);
    if (!PtInRgn(where, region) || !WaitMouseMoved(event->where)
        || !GetFieldTexts(text, start, start + length, &words, &roman)) {
        DisposeRgn(region);
        return false;
    }
    error = NewDrag(&drag);
    if (error == noErr) {
        HLock(words);
        HLock(roman);
        error = AddDragItemFlavor(drag, kTheText, 'TEXT', *roman, GetHandleSize(roman), 0);
        if (error == noErr) AddDragItemFlavor(drag, kTheText, kTextFlavor, *words, GetHandleSize(words), 0);
    } else {
        drag = 0;
    }
    DisposeHandle(words);
    DisposeHandle(roman);
    if (drag == 0) {
        DisposeRgn(region);
        return false;
    }
    LocalToGlobal(&origin);
    OffsetRgn(region, origin.h, origin.v);
    bounds = (*region)->rgnBBox;
    SetDragItemBounds(drag, kTheText, &bounds);
    // Only the outline moves with the pointer.
    inside = NewRgn();
    if (inside != NULL) {
        CopyRgn(region, inside);
        InsetRgn(inside, 1, 1);
        DiffRgn(region, inside, region);
        DisposeRgn(inside);
    }
    if (error == noErr) TrackDrag(drag, event, region);
    DisposeDrag(drag);
    DisposeRgn(region);
    return true;
}
