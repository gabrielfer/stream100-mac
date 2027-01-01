#ifndef FAKEUSB_H
#define FAKEUSB_H
#include <stdint.h>

// A Stream 100 that exists only in the tests: it answers in place of the two USB interfaces. There is only one of it.
struct IOUSBInterfaceStruct300;

// What can go wrong. `value` is explained in each one; 0 puts it back to normal.
typedef enum {
    FakeUSBMissing,      // 1 + the number of the interface that is not there
    FakeUSBNoAlternate,  // 1: the screen does not accept its setting
    FakeUSBNoPipe,       // 1 + the number of the interface without the expected pipe
    FakeUSBNoSource,     // 1 + the number of the interface that cannot report back
    FakeUSBNoReading,    // 1: asking for a report fails
    FakeUSBNoClock,      // 1: the frame number of the bus cannot be read
    FakeUSBRefusal,      // the error every write gets
    FakeUSBBadPacket,    // the error the last packet of every write gets
    FakeUSBTooOld,       // how many of the next writes arrive late for their frame
    FakeUSBFaults
} FakeUSBFault;

void fake_usb_reset(void);
struct IOUSBInterfaceStruct300 **fake_usb_open(int number);
void fake_usb_set(FakeUSBFault fault, int value);
// The knobs and buttons moved.
void fake_usb_report(const uint8_t *report, uint32_t length);
// The wait for a report ends with this error, as when the cable is pulled.
void fake_usb_break(int error);
// The Mac was too busy to send anything for this long.
void fake_usb_skip(uint32_t milliseconds);
// How long before its frame the last write came, in milliseconds.
uint64_t fake_usb_ahead(void);
// How many interfaces are open now.
int fake_usb_opened(void);
// The oldest write not taken yet, whole, and the frame it was meant for. Returns its length, or 0.
uint32_t fake_usb_take(uint8_t *out, uint32_t room, uint64_t *frame);
#endif
