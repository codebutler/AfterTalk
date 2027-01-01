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
    if (known == 0) known = Gestalt('drag', &answer) == noErr && (answer & 1) != 0 ? 2 : 1;
    return known == 2;
}

// MARK: - Dropping

static Boolean FindText(DragRef drag, DragItemRef *item, Size *size) {
    UInt16 count = 0, i;
    CountDragItems(drag, &count);
    for (i = 1; i <= count; i++) {
        if (GetDragItemReferenceNumber(drag, i, item) == noErr
            && GetFlavorDataSize(drag, *item, 'TEXT', size) == noErr && *size > 0) return true;
    }
    return false;
}

static pascal OSErr Track(DragTrackingMessage message, WindowRef window, void *reference, DragRef drag) {
    DragItemRef item;
    Size size;
    Point where;
    Rect frame;
    RgnHandle region;
    Boolean isInside;
    (void)reference;
    switch (message) {
    case kDragTrackingEnterHandler:
        gIsLit = false;
        return FindText(drag, &item, &size) ? noErr : dragNotAcceptedErr;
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
    Point where;
    Rect frame;
    Handle text;
    OSErr error;
    (void)reference;
    SetPort(window);
    GetInputFrame(window, &frame);
    GetDragMouse(drag, &where, NULL);
    GlobalToLocal(&where);
    // The Drag Manager lets the outline fly back then.
    if (!PtInRect(where, &frame) || !FindText(drag, &item, &size) || size > kLongestDrop) return dragNotAcceptedErr;
    if (gIsLit) HideDragHilite(drag);
    gIsLit = false;
    text = NewHandle(size);
    if (text == NULL) return memFullErr;
    HLock(text);
    error = GetFlavorData(drag, item, 'TEXT', *text, &size, 0);
    HUnlock(text);
    if (error == noErr && !DropInChatWindow(window, text, where)) error = dragNotAcceptedErr;
    DisposeHandle(text);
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

    if (!CanDrag() || length == 0 || (region = NewRgn()) == NULL) return false;
    GlobalToLocal(&where);
    SelectionRegion(text, region);
    if (!PtInRgn(where, region) || !WaitMouseMoved(event->where) || NewDrag(&drag) != noErr) {
        DisposeRgn(region);
        return false;
    }
    HLock((*text)->hText);
    error = AddDragItemFlavor(drag, kTheText, 'TEXT', *(*text)->hText + start, length, 0);
    HUnlock((*text)->hText);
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
