// Shared between the server, the client and the Rust side (only `type` is read there).
#pragma once
#include <stdint.h>
#include <stddef.h>

enum {
    RD_EV_MOVE = 1,       // x, y: 0..1 within the remote screen
    RD_EV_BUTTON = 2,     // x, y, button (0 left, 1 right, 2+ other), down, clicks
                          // Both also carry keycode: the buttons held, flags: the modifiers held,
                          // so the server can let go of anything it missed the release of.
    RD_EV_SCROLL = 3,     // x, y: deltas; precise: pixels, else lines; phase, momentum: CG values
    RD_EV_KEY = 4,        // keycode, down, flags (CGEventFlags), clicks: 1 for autorepeat
    RD_EV_RELEASE_ALL = 5,
    RD_EV_KEYFRAME = 6,   // the client lost the picture
    RD_EV_AUDIO = 7,      // down: 1 to send the remote Mac's sound, 0 not to
    RD_EV_FETCH_FILES = 8,   // the client is about to paste the files copied on the server
};

#pragma pack(push, 1)
typedef struct {
    uint8_t type;
    uint8_t button;
    uint8_t down;
    uint8_t clicks;
    uint16_t keycode;
    uint8_t phase;
    uint8_t momentum;
    float x, y;
    uint64_t flags;
    uint8_t precise;
    uint8_t pad[7];
} rd_event;
#pragma pack(pop)

_Static_assert(sizeof(rd_event) == 32, "rd_event is 32 bytes on the wire");

typedef void (*rd_frame_cb)(const uint8_t *data, size_t len, int32_t key,
                            const uint8_t *sps, size_t sps_len, const uint8_t *pps, size_t pps_len);
typedef void (*rd_input_cb)(const uint8_t *ev);
typedef void (*rd_audio_cb)(const int16_t *pcm, size_t frames);   // 48 kHz, stereo, interleaved
