#ifndef KBDCMD_MEETING_ECHO_DSP_H
#define KBDCMD_MEETING_ECHO_DSP_H

#include <stdbool.h>
#include <stdint.h>

// Aligned, mono 16 kHz audio in the range [-1, 1]. All three arrays have count samples.
bool kbdcmd_reduce_meeting_echo(
    const float *microphone, const float *playback, int32_t count, float *output);

#endif
