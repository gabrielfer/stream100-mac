#ifndef CSTREAM100_H
#define CSTREAM100_H
#include <stdbool.h>
#include <stdint.h>

// USB transport for the Hercules Stream 100 (06f8:e053): controls on interface 0
// (interrupt IN 0x81) and the screen on interface 1 alt 1 (isochronous OUT 0x01).
typedef struct s100 s100_t;
typedef void (*s100_input_cb)(void *ctx, const uint8_t *report, uint32_t length);
// S100_REPAINT: sending failed for long enough to blank the panel; redraw everything.
// S100_SLOT: the answer to s100_want; now is the time to build and send the next frame.
enum { S100_DISCONNECTED = 0, S100_CONNECTED = 1, S100_REPAINT = 2, S100_SLOT = 3 };
typedef void (*s100_state_cb)(void *ctx, int state);

typedef struct { uint64_t sent, completed, failed, gaps, late; int32_t last_error; } s100_stats_t;

// Opens one of the two USB interfaces, or returns NULL. The tests answer with a device that exists only there.
struct IOUSBInterfaceStruct300;
typedef struct IOUSBInterfaceStruct300 **(*s100_open_cb)(int number);

// Starts its own thread. The callbacks run on that thread. `open`: NULL for the real device.
s100_t *s100_start(s100_open_cb open, s100_input_cb input, s100_state_cb state, void *ctx);
// Queues a message of screen commands (the 0x00 terminator is added here).
// `since` (CLOCK_UPTIME_RAW, ns) is when the event behind this frame happened, to measure the delay; 0 = do not measure.
bool s100_send(s100_t *d, const uint8_t *ops, uint32_t length, uint64_t since);
// Asks for an S100_SLOT notice right before the next frame, with the queue empty, so the frame carries the latest state.
void s100_want(s100_t *d);
uint32_t s100_pending(s100_t *d);
void s100_clear(s100_t *d);
s100_stats_t s100_stats(s100_t *d);
void s100_stop(s100_t *d);
// Delay between the event and the frame leaving on the cable, in ms, since the last call (which resets the count).
typedef struct { uint32_t count; double average, worst; } s100_latency_t;
s100_latency_t s100_take_latency(s100_t *d);
uint16_t s100_crc(const uint8_t *message, uint32_t length);
#endif
