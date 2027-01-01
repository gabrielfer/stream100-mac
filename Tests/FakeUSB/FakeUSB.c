#include "FakeUSB.h"
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

#define KEPT 4096
typedef struct { IOUSBInterfaceInterface300 *calls; int number, opened; CFRunLoopSourceRef source; } side_t;   // an interface is a pointer to its calls, as in IOKit
typedef struct { uint64_t frame; uint32_t length; uint8_t *data; } write_t;
typedef struct done { struct done *next; IOAsyncCallback1 back; void *ctx; IOReturn result; } done_t;

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static int faults[FakeUSBFaults];
static uint64_t clockNow = 1000000;   // it only moves when the app looks at it, so a slow Mac is not a busy one
static uint64_t ahead;
static write_t writes[KEPT]; static uint32_t first, count;
static done_t *finished;
static struct { uint8_t data[64]; uint32_t length; IOReturn error; } inbox[256]; static uint32_t inFirst, inCount;
static struct { IOAsyncCallback1 back; void *ctx; uint8_t *room; } waiting;
static side_t sides[2];
static side_t *side(void *me) { return me; }

static ULONG release(void *me) { (void)me; return 0; }
static IOReturn closeIt(void *me) {
    pthread_mutex_lock(&lock);
    side(me)->opened = 0; side(me)->source = NULL;
    done_t *left = NULL; if (side(me)->number == 1) { left = finished; finished = NULL; } else waiting.back = NULL;
    pthread_mutex_unlock(&lock);
    while (left) { done_t *d = left; left = d->next; d->back(d->ctx, kIOReturnAborted, NULL); free(d); }   // what was still on the way
    return kIOReturnSuccess;
}
static IOReturn endpoints(void *me, UInt8 *n) { (void)me; *n = 2; return kIOReturnSuccess; }
static IOReturn pipeKind(void *me, UInt8 p, UInt8 *dir, UInt8 *num, UInt8 *type, UInt16 *max, UInt8 *interval) {
    bool there = p == 2 && faults[FakeUSBNoPipe] != side(me)->number + 1, screen = side(me)->number == 1;   // the first one is of no use, to see that the kind is checked
    *dir = there ? (screen ? kUSBOut : kUSBIn) : kUSBControl; *type = there ? (screen ? kUSBIsoc : kUSBInterrupt) : kUSBBulk;
    *num = p; *max = 952; *interval = 1;
    return p == 1 && screen ? kIOReturnNoDevice : kIOReturnSuccess;
}
static IOReturn alternate(void *me, UInt8 setting) { return side(me)->number == 1 && setting == 1 && !faults[FakeUSBNoAlternate] ? kIOReturnSuccess : kIOReturnNoDevice; }
static IOReturn frameNumber(void *me, UInt64 *frame, AbsoluteTime *at) {
    (void)me; (void)at;
    pthread_mutex_lock(&lock); *frame = clockNow += 4;   // the time between two looks
    pthread_mutex_unlock(&lock);
    return faults[FakeUSBNoClock] ? kIOReturnNoDevice : kIOReturnSuccess;
}
static IOReturn writeIt(void *me, UInt8 p, void *data, UInt64 frame, UInt32 packets, IOUSBIsocFrame *frames, IOAsyncCallback1 back, void *ctx) {
    (void)p;
    pthread_mutex_lock(&lock);
    IOReturn r = faults[FakeUSBRefusal];
    if (faults[FakeUSBTooOld]) { faults[FakeUSBTooOld]--; r = kIOReturnIsoTooOld; }
    if (!r) {
        ahead = frame - clockNow;
        uint32_t n = 0; for (UInt32 i = 0; i < packets; i++) { n += frames[i].frReqCount; frames[i].frActCount = frames[i].frReqCount; frames[i].frStatus = kIOReturnSuccess; }
        frames[packets - 1].frStatus = faults[FakeUSBBadPacket];
        if (count < KEPT) { write_t *w = &writes[(first + count++) % KEPT]; w->frame = frame; w->length = n; w->data = malloc(n); memcpy(w->data, data, n); }
        done_t *d = malloc(sizeof *d); d->back = back; d->ctx = ctx; d->result = kIOReturnSuccess; d->next = finished; finished = d;
        if (side(me)->source) CFRunLoopSourceSignal(side(me)->source);
    }
    pthread_mutex_unlock(&lock);
    return r;
}
static IOReturn readIt(void *me, UInt8 p, void *room, UInt32 size, IOAsyncCallback1 back, void *ctx) {
    (void)p; (void)size;
    if (faults[FakeUSBNoReading]) return kIOReturnNoDevice;
    pthread_mutex_lock(&lock);
    waiting.back = back; waiting.ctx = ctx; waiting.room = room;
    if (inCount && side(me)->source) CFRunLoopSourceSignal(side(me)->source);
    pthread_mutex_unlock(&lock);
    return kIOReturnSuccess;
}
/// On the thread of the app, as IOKit does.
static void answer(void *info) {
    side_t *s = info;
    pthread_mutex_lock(&lock);
    if (s->number == 1) {
        done_t *all = finished; finished = NULL; pthread_mutex_unlock(&lock);
        while (all) { done_t *d = all; all = d->next; d->back(d->ctx, d->result, NULL); free(d); }
        return;
    }
    if (!inCount || !waiting.back) { pthread_mutex_unlock(&lock); return; }
    uint32_t i = inFirst++ % 256; inCount--;
    IOAsyncCallback1 back = waiting.back; waiting.back = NULL; void *ctx = waiting.ctx;
    memcpy(waiting.room, inbox[i].data, inbox[i].length); IOReturn e = inbox[i].error; uintptr_t n = inbox[i].length;
    pthread_mutex_unlock(&lock);
    back(ctx, e, (void *)n);
}
static IOReturn eventSource(void *me, CFRunLoopSourceRef *out) {
    if (faults[FakeUSBNoSource] == side(me)->number + 1) return kIOReturnNoDevice;
    CFRunLoopSourceContext c = {.info = me, .perform = answer};
    *out = CFRunLoopSourceCreate(NULL, 0, &c);
    pthread_mutex_lock(&lock); side(me)->source = *out; pthread_mutex_unlock(&lock);
    return kIOReturnSuccess;
}

static IOUSBInterfaceInterface300 calls = {
    .Release = release, .CreateInterfaceAsyncEventSource = eventSource, .USBInterfaceClose = closeIt, .GetNumEndpoints = endpoints, .GetPipeProperties = pipeKind,
    .SetAlternateInterface = alternate, .GetBusFrameNumber = frameNumber, .WriteIsochPipeAsync = writeIt, .ReadPipeAsync = readIt,
};
struct IOUSBInterfaceStruct300 **fake_usb_open(int n) {
    if (faults[FakeUSBMissing] == n + 1) return NULL;
    pthread_mutex_lock(&lock); sides[n] = (side_t){&calls, n, 1, NULL}; pthread_mutex_unlock(&lock);
    return &sides[n].calls;
}
void fake_usb_reset(void) {
    pthread_mutex_lock(&lock);
    memset(faults, 0, sizeof faults); inFirst = inCount = 0; waiting.back = NULL;
    while (count) { free(writes[first % KEPT].data); first++; count--; }
    first = 0;
    pthread_mutex_unlock(&lock);
}
void fake_usb_set(FakeUSBFault f, int value) { pthread_mutex_lock(&lock); faults[f] = value; pthread_mutex_unlock(&lock); }
static void arrive(const uint8_t *r, uint32_t n, IOReturn error) {
    pthread_mutex_lock(&lock);
    uint32_t i = (inFirst + inCount++) % 256; inbox[i].length = n; inbox[i].error = error; if (n) memcpy(inbox[i].data, r, n);
    if (sides[0].source) CFRunLoopSourceSignal(sides[0].source);   // the app's timer wakes its thread every 4 ms
    pthread_mutex_unlock(&lock);
}
void fake_usb_report(const uint8_t *r, uint32_t n) { arrive(r, n, kIOReturnSuccess); }
void fake_usb_break(int error) { arrive(NULL, 0, error); }
void fake_usb_skip(uint32_t ms) { pthread_mutex_lock(&lock); clockNow += ms; pthread_mutex_unlock(&lock); }
uint64_t fake_usb_ahead(void) { pthread_mutex_lock(&lock); uint64_t n = ahead; pthread_mutex_unlock(&lock); return n; }
int fake_usb_opened(void) { pthread_mutex_lock(&lock); int n = sides[0].opened + sides[1].opened; pthread_mutex_unlock(&lock); return n; }
uint32_t fake_usb_take(uint8_t *out, uint32_t room, uint64_t *frame) {
    pthread_mutex_lock(&lock);
    uint32_t n = 0;
    if (count) { write_t *w = &writes[first++ % KEPT]; count--; n = w->length < room ? w->length : room; memcpy(out, w->data, n); *frame = w->frame; free(w->data); }
    pthread_mutex_unlock(&lock);
    return n;
}
