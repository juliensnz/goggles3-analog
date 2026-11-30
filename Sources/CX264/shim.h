// x264 (GPL-2.0-or-later, Homebrew: brew install x264) for the analog relay's software encoder.
// x264_encoder_open is a macro carrying the build number; Swift sees this wrapper instead.
#include <stdint.h>
#include <x264.h>

static inline x264_t *cx264_encoder_open(x264_param_t *param) { return x264_encoder_open(param); }
