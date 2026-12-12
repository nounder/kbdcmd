#include "MeetingEchoDSP.h"
#include "speex/speex_echo.h"
#include "speex/speex_preprocess.h"
#include <math.h>

enum {
    sample_rate = 16000,
    frame_size = 320,
    tail_length = 6400,
    render_lookahead = 400,
    calibration_length = 4 * sample_rate
};

static int16_t pcm_sample(const float *samples, int32_t count, int64_t index) {
    if (index >= count || !isfinite(samples[index])) {
        return 0;
    }
    float sample = fmaxf(-1, fminf(1, samples[index]));
    return (int16_t) (sample * 32767);
}

static void process_frame(
    SpeexEchoState *echo, SpeexPreprocessState *preprocess,
    const float *microphone, const float *playback, int32_t count,
    int64_t offset, int16_t *cleaned
) {
    int16_t input[frame_size];
    int16_t render[frame_size];
    for (int i = 0; i < frame_size; ++i) {
        input[i] = pcm_sample(microphone, count, offset + i);
        render[i] = pcm_sample(playback, count, offset + i + render_lookahead);
    }
    speex_echo_cancellation(echo, input, render, cleaned);
    speex_preprocess_run(preprocess, cleaned);
}

static bool playback_was_audible(const float *playback, int32_t count, int64_t position) {
    int64_t start = position > tail_length ? position - tail_length : 0;
    int64_t end = position + frame_size + render_lookahead;
    if (end > count) {
        end = count;
    }
    for (int64_t i = start; i < end; ++i) {
        if (fabsf(playback[i]) > 0.0003f) {
            return true;
        }
    }
    return false;
}

bool kbdcmd_reduce_meeting_echo(
    const float *microphone, const float *playback, int32_t count, float *output
) {
    if (!microphone || !playback || !output || count <= 0) {
        return false;
    }
    SpeexEchoState *echo = speex_echo_state_init(frame_size, tail_length);
    if (!echo) {
        return false;
    }
    SpeexPreprocessState *preprocess = speex_preprocess_state_init(frame_size, sample_rate);
    if (!preprocess) {
        speex_echo_state_destroy(echo);
        return false;
    }
    int rate = sample_rate;
    int echo_suppression = -55;
    int during_local_speech = -18;
    // Keep broadband noise attenuation mild so the residual echo filter
    // does not erase the local speaker during double-talk.
    int noise_suppression = -4;
    speex_echo_ctl(echo, SPEEX_ECHO_SET_SAMPLING_RATE, &rate);
    speex_preprocess_ctl(preprocess, SPEEX_PREPROCESS_SET_ECHO_STATE, echo);
    speex_preprocess_ctl(preprocess, SPEEX_PREPROCESS_SET_ECHO_SUPPRESS, &echo_suppression);
    speex_preprocess_ctl(preprocess, SPEEX_PREPROCESS_SET_ECHO_SUPPRESS_ACTIVE, &during_local_speech);
    speex_preprocess_ctl(preprocess, SPEEX_PREPROCESS_SET_NOISE_SUPPRESS, &noise_suppression);

    int16_t cleaned[frame_size];
    int32_t calibration_frames = count < calibration_length ? count : calibration_length;
    // Audio for this transcript chunk is already available. Fit the filter
    // before emitting the opening audio, when a cold filter leaks the most.
    for (int pass = 0; pass < 2; ++pass) {
        for (int64_t start = 0; start < calibration_frames; start += frame_size) {
            process_frame(echo, preprocess, microphone, playback, count, start, cleaned);
        }
    }

    // The overlap-add postfilter delays its output by one frame. Pad the
    // end and write that frame back to its original position.
    for (int64_t start = 0; start < (int64_t) count + frame_size; start += frame_size) {
        process_frame(echo, preprocess, microphone, playback, count, start, cleaned);
        int64_t position = start - frame_size;
        if (position >= 0) {
            // Preserve the original microphone signal when there is no
            // recent playback to cancel.
            bool has_echo_reference = playback_was_audible(playback, count, position);
            for (int i = 0; i < frame_size && position + i < count; ++i) {
                output[position + i] = has_echo_reference
                    ? cleaned[i] / 32767.0f
                    : microphone[position + i];
            }
        }
    }
    speex_preprocess_state_destroy(preprocess);
    speex_echo_state_destroy(echo);
    return true;
}
