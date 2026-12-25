#include "CStream100.h"
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOMessage.h>
#include <IOKit/usb/IOUSBLib.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define VID 0x06f8
#define PID 0xe053
#define PKT 952
#define MAX_MESSAGE 0x2c9f
#define LEAD_FRAMES 8      // minimum slack before the next USB frame (1 frame = 1 ms)
#define HORIZON_MIN 20     // how much to keep scheduled ahead: less = faster screen
#define HORIZON_MAX 64     // used for a while when the Mac is overloaded and the thread falls behind
#define CALM_TICKS 7500    // 30 s without delays before going back to the minimum
#define SLOT_NOTICE 6      // how early to ask for the next frame
#define GAP_FRAMES 40      // a gap this long blanks the panel: ask for a repaint

typedef IOUSBInterfaceInterface300 **Intf;

typedef struct lcdmsg { struct lcdmsg *next; uint64_t queued; uint32_t length; uint8_t data[]; } msg_t;
typedef struct { s100_t *owner; uint32_t packets, epoch; IOUSBIsocFrame *frames; uint8_t *data; } xfer_t;

struct s100 {
    pthread_t thread;
    pthread_mutex_t lock;
    s100_input_cb input; s100_state_cb state; void *ctx;
    CFRunLoopRef loop; CFRunLoopTimerRef timer;
    IONotificationPortRef port; io_iterator_t arrived, removed;
    Intf ctl, lcd; CFRunLoopSourceRef ctlSrc, lcdSrc;
    UInt8 ctlPipe, lcdPipe, report[64], last[64];
    bool haveLast, connected, stopping;
    UInt64 nextFrame; uint32_t slot, horizon, calm, epoch, badRow, retryTicks; atomic_bool want; uint16_t seq;
    msg_t *head, *tail; uint32_t pending;
    s100_stats_t stats; uint32_t latCount; double latSum, latWorst;
};

static uint16_t crcTable[256];
static void buildCRC(void) {
    for (int i = 0; i < 256; i++) {
        uint16_t c = (uint16_t)i;
        for (int k = 0; k < 8; k++) c = (c & 1) ? (uint16_t)((c >> 1) ^ 0x8005) : (uint16_t)(c >> 1);
        crcTable[i] = c;
    }
}
uint16_t s100_crc(const uint8_t *m, uint32_t n) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, buildCRC);
    uint16_t c = 0;
    for (uint32_t i = 0; i < n; i++) if (i != 4 && i != 5) c = crcTable[(m[i] ^ c) & 0xff] ^ (c >> 8);
    return c;
}

static void dropQueue(s100_t *d) {
    while (d->head) { msg_t *m = d->head; d->head = m->next; free(m); }
    d->tail = NULL; d->pending = 0;
}

// ---- opening and closing ----
static void setInt(CFMutableDictionaryRef m, CFStringRef k, int v) {
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberIntType, &v);
    CFDictionarySetValue(m, k, n); CFRelease(n);
}
static CFMutableDictionaryRef match(int iface) {
    CFMutableDictionaryRef m = IOServiceMatching("IOUSBHostInterface");
    setInt(m, CFSTR("idVendor"), VID); setInt(m, CFSTR("idProduct"), PID);
    setInt(m, CFSTR("bInterfaceNumber"), iface); setInt(m, CFSTR("bConfigurationValue"), 1);
    return m;
}
static Intf openInterface(int n) {
    io_service_t s = IOServiceGetMatchingService(kIOMainPortDefault, match(n));
    if (!s) return NULL;
    IOCFPlugInInterface **pl = NULL; SInt32 score; Intf i = NULL;
    kern_return_t k = IOCreatePlugInInterfaceForService(s, kIOUSBInterfaceUserClientTypeID, kIOCFPlugInInterfaceID, &pl, &score);
    IOObjectRelease(s);
    if (k || !pl) return NULL;
    (*pl)->QueryInterface(pl, CFUUIDGetUUIDBytes(kIOUSBInterfaceInterfaceID300), (LPVOID *)&i);
    (*pl)->Release(pl);
    if (i && (*i)->USBInterfaceOpen(i) != kIOReturnSuccess) { (*i)->Release(i); i = NULL; }
    return i;
}
static UInt8 findPipe(Intf i, UInt8 wantDir, UInt8 wantType) {
    UInt8 n = 0; (*i)->GetNumEndpoints(i, &n);
    for (UInt8 p = 1; p <= n; p++) {
        UInt8 dir, num, type, ival; UInt16 max;
        if (!(*i)->GetPipeProperties(i, p, &dir, &num, &type, &max, &ival) && dir == wantDir && type == wantType) return p;
    }
    return 0;
}
static void closeOne(s100_t *d, Intf *i, CFRunLoopSourceRef *src) {
    if (*src) { CFRunLoopRemoveSource(d->loop, *src, kCFRunLoopDefaultMode); *src = NULL; }
    if (*i) { (**i)->USBInterfaceClose(*i); (**i)->Release(*i); *i = NULL; }
}
static void closeDevice(s100_t *d) {
    bool was = d->connected;
    d->connected = false; d->epoch++; d->haveLast = false;
    closeOne(d, &d->ctl, &d->ctlSrc); closeOne(d, &d->lcd, &d->lcdSrc);
    pthread_mutex_lock(&d->lock); dropQueue(d); pthread_mutex_unlock(&d->lock);
    if (was && d->state) d->state(d->ctx, S100_DISCONNECTED);
}

static void armInput(s100_t *d);
static void onInput(void *ctx, IOReturn r, void *arg) {
    s100_t *d = ctx; uint32_t n = (uint32_t)(uintptr_t)arg;
    if (!d->connected) return;
    if (r != kIOReturnSuccess) { if (r != kIOReturnAborted) { d->stats.last_error = r; closeDevice(d); } return; }
    // Only passes on reports where knobs or buttons changed (bytes 0..10).
    if (n >= 11 && (!d->haveLast || memcmp(d->last, d->report, 11))) {
        memcpy(d->last, d->report, 11); d->haveLast = true;
        if (d->input) d->input(d->ctx, d->report, n);
    }
    if (d->connected) armInput(d);
}
static void armInput(s100_t *d) {
    if ((*d->ctl)->ReadPipeAsync(d->ctl, d->ctlPipe, d->report, sizeof d->report, onInput, d)) closeDevice(d);
}

static bool openDevice(s100_t *d) {
    if (d->connected) return true;
    d->ctl = openInterface(0); d->lcd = openInterface(1);
    if (!d->ctl || !d->lcd || (*d->lcd)->SetAlternateInterface(d->lcd, 1)) goto fail;
    d->ctlPipe = findPipe(d->ctl, kUSBIn, kUSBInterrupt);
    d->lcdPipe = findPipe(d->lcd, kUSBOut, kUSBIsoc);
    if (!d->ctlPipe || !d->lcdPipe) goto fail;
    if ((*d->ctl)->CreateInterfaceAsyncEventSource(d->ctl, &d->ctlSrc) ||
        (*d->lcd)->CreateInterfaceAsyncEventSource(d->lcd, &d->lcdSrc)) goto fail;
    CFRunLoopAddSource(d->loop, d->ctlSrc, kCFRunLoopDefaultMode);
    CFRunLoopAddSource(d->loop, d->lcdSrc, kCFRunLoopDefaultMode);
    d->nextFrame = 0; d->seq = 1; d->badRow = 0; d->connected = true;
    armInput(d);
    if (d->connected && d->state) d->state(d->ctx, S100_CONNECTED);
    return d->connected;
fail:
    closeDevice(d);
    return false;
}

// ---- screen ----
static void onLCD(void *ctx, IOReturn r, void *arg) {
    xfer_t *x = ctx; s100_t *d = x->owner; (void)arg;
    bool ok = r == kIOReturnSuccess;
    for (uint32_t i = 0; ok && i < x->packets; i++) if (x->frames[i].frStatus) { ok = false; r = x->frames[i].frStatus; }
    if (ok) { d->stats.completed++; d->badRow = 0; }
    else if (x->epoch == d->epoch) { d->stats.failed++; d->stats.last_error = r; d->badRow++; }
    free(x->frames); free(x->data); free(x);
}
static bool submit(s100_t *d, const uint8_t *ops, uint32_t n) {
    uint32_t len = 8 + n + 1, body = (len + PKT - 1) / PKT, packets = 1 + body;
    xfer_t *x = calloc(1, sizeof *x);
    x->owner = d; x->packets = packets; x->epoch = d->epoch;
    x->frames = calloc(packets, sizeof *x->frames); x->data = calloc(packets, PKT);
    for (uint32_t i = 0; i < packets; i++) x->frames[i].frReqCount = PKT;
    memcpy(x->data, "HERCULES", 8);
    uint8_t *m = x->data + PKT;
    m[0] = 'S'; m[1] = 'M'; m[2] = len & 0xff; m[3] = len >> 8; m[6] = d->seq & 0xff; m[7] = d->seq >> 8;
    if (n) memcpy(m + 8, ops, n);
    uint16_t c = s100_crc(m, len); m[4] = c & 0xff; m[5] = c >> 8;
    IOReturn r = (*d->lcd)->WriteIsochPipeAsync(d->lcd, d->lcdPipe, x->data, d->nextFrame, packets, x->frames, onLCD, x);
    if (r == kIOReturnIsoTooOld) {  // the thread fell behind: reschedule instead of losing the message
        UInt64 now = 0; AbsoluteTime at;
        (*d->lcd)->GetBusFrameNumber(d->lcd, &now, &at);
        d->nextFrame = now + 2 * LEAD_FRAMES;
        r = (*d->lcd)->WriteIsochPipeAsync(d->lcd, d->lcdPipe, x->data, d->nextFrame, packets, x->frames, onLCD, x);
    }
    if (r) {
        d->stats.failed++; d->stats.last_error = r; d->badRow++;
        free(x->frames); free(x->data); free(x);
        return false;
    }
    d->seq++; d->stats.sent++;
    uint32_t step = packets + 2 > d->slot ? packets + 2 : d->slot;
    d->nextFrame += step;
    return true;
}
static void onTimer(CFRunLoopTimerRef t, void *ctx) {
    s100_t *d = ctx; (void)t;
    if (d->stopping) { CFRunLoopStop(d->loop); return; }
    if (!d->connected) { if (++d->retryTicks >= 250) { d->retryTicks = 0; openDevice(d); } return; }
    UInt64 now = 0; AbsoluteTime at;
    if ((*d->lcd)->GetBusFrameNumber(d->lcd, &now, &at)) { closeDevice(d); return; }
    if (d->horizon > HORIZON_MIN && ++d->calm > CALM_TICKS) d->horizon = HORIZON_MIN;
    if (d->nextFrame < now + LEAD_FRAMES) {
        if (d->nextFrame) { d->stats.late++; d->horizon = HORIZON_MAX; d->calm = 0; }
        bool gap = d->nextFrame && now + LEAD_FRAMES - d->nextFrame > GAP_FRAMES;
        d->nextFrame = now + LEAD_FRAMES;
        if (gap) {
            d->stats.gaps++;
            pthread_mutex_lock(&d->lock); dropQueue(d); pthread_mutex_unlock(&d->lock);
            if (d->state) d->state(d->ctx, S100_REPAINT);
        }
    }
    if (d->nextFrame < now + d->horizon + SLOT_NOTICE && atomic_load(&d->want)) {
        pthread_mutex_lock(&d->lock); bool empty = !d->head; pthread_mutex_unlock(&d->lock);
        if (empty) { atomic_store(&d->want, false); if (d->state) d->state(d->ctx, S100_SLOT); }
    }
    while (d->connected && d->nextFrame < now + d->horizon) {
        pthread_mutex_lock(&d->lock);
        msg_t *m = d->head;
        if (m) { d->head = m->next; if (!d->head) d->tail = NULL; d->pending--; }
        pthread_mutex_unlock(&d->lock);
        bool ok = m ? submit(d, m->data, m->length) : submit(d, NULL, 0);
        if (m && ok && m->queued) {
            uint32_t len = 8 + m->length + 1, packets = 1 + (len + PKT - 1) / PKT, step = packets + 2 > d->slot ? packets + 2 : d->slot;
            double ms = (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - m->queued) / 1e6 + (double)(d->nextFrame - step + packets) - (double)now;
            pthread_mutex_lock(&d->lock);
            d->latCount++; d->latSum += ms; if (ms > d->latWorst) d->latWorst = ms;
            pthread_mutex_unlock(&d->lock);
        }
        free(m);
        if (!ok) break;
    }
    if (d->badRow > 100) closeDevice(d);  // the device is gone or stuck: reopen from scratch
}

// ---- thread ----
static void drain(io_iterator_t it) { io_object_t o; while ((o = IOIteratorNext(it))) IOObjectRelease(o); }
static void onArrive(void *ctx, io_iterator_t it) { drain(it); ((s100_t *)ctx)->retryTicks = 200; }
static void onRemove(void *ctx, io_iterator_t it) {
    io_object_t o; bool any = false;
    while ((o = IOIteratorNext(it))) { any = true; IOObjectRelease(o); }
    if (any) closeDevice(ctx);
}
static void *run(void *arg) {
    s100_t *d = arg;
    pthread_setname_np("stream100.usb");
    // Real time, like an audio thread: the panel goes blank if sending stops for a few frames.
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    double ms = 1e6 * tb.denom / tb.numer;
    thread_time_constraint_policy_data_t rt = {(uint32_t)(4 * ms), (uint32_t)(0.5 * ms), (uint32_t)(2 * ms), 1};
    thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&rt, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    d->loop = CFRunLoopGetCurrent();
    d->port = IONotificationPortCreate(kIOMainPortDefault);
    CFRunLoopAddSource(d->loop, IONotificationPortGetRunLoopSource(d->port), kCFRunLoopDefaultMode);
    IOServiceAddMatchingNotification(d->port, kIOMatchedNotification, match(1), onArrive, d, &d->arrived); drain(d->arrived);
    IOServiceAddMatchingNotification(d->port, kIOTerminatedNotification, match(1), onRemove, d, &d->removed); drain(d->removed);
    CFRunLoopTimerContext tc = {0, d, NULL, NULL, NULL};
    d->timer = CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent(), 0.004, 0, 0, onTimer, &tc);
    CFRunLoopAddTimer(d->loop, d->timer, kCFRunLoopDefaultMode);
    openDevice(d);
    while (!d->stopping) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1.0, false);
    d->state = NULL; closeDevice(d);
    CFRunLoopTimerInvalidate(d->timer); CFRelease(d->timer);
    IOObjectRelease(d->arrived); IOObjectRelease(d->removed); IONotificationPortDestroy(d->port);
    return NULL;
}

s100_t *s100_start(s100_input_cb input, s100_state_cb state, void *ctx) {
    s100_t *d = calloc(1, sizeof *d);
    d->input = input; d->state = state; d->ctx = ctx; d->slot = 20; d->horizon = HORIZON_MIN;
    pthread_mutex_init(&d->lock, NULL);
    if (pthread_create(&d->thread, NULL, run, d)) { free(d); return NULL; }
    return d;
}
void s100_want(s100_t *d) { atomic_store(&d->want, true); }
bool s100_send(s100_t *d, const uint8_t *ops, uint32_t n, uint64_t since) {
    if (!n || 8 + n + 1 > MAX_MESSAGE) return false;
    msg_t *m = malloc(sizeof *m + n);
    m->next = NULL; m->queued = since; m->length = n; memcpy(m->data, ops, n);
    pthread_mutex_lock(&d->lock);
    if (d->tail) d->tail->next = m; else d->head = m;
    d->tail = m; d->pending++;
    pthread_mutex_unlock(&d->lock);
    return true;
}
uint32_t s100_pending(s100_t *d) { pthread_mutex_lock(&d->lock); uint32_t n = d->pending; pthread_mutex_unlock(&d->lock); return n; }
s100_latency_t s100_take_latency(s100_t *d) {
    pthread_mutex_lock(&d->lock);
    s100_latency_t l = {d->latCount, d->latCount ? d->latSum / d->latCount : 0, d->latWorst};
    d->latCount = 0; d->latSum = d->latWorst = 0;
    pthread_mutex_unlock(&d->lock);
    return l;
}
void s100_clear(s100_t *d) { pthread_mutex_lock(&d->lock); dropQueue(d); pthread_mutex_unlock(&d->lock); }
void s100_set_slot_ms(s100_t *d, uint32_t ms) { d->slot = ms < 3 ? 3 : ms; }
s100_stats_t s100_stats(s100_t *d) { return d->stats; }
void s100_stop(s100_t *d) { d->stopping = true; pthread_join(d->thread, NULL); pthread_mutex_destroy(&d->lock); free(d); }
