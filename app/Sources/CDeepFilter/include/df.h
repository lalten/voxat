// C API of DeepFilterNet (https://github.com/Rikorose/DeepFilterNet, MIT/Apache-2.0),
// built from vendor/DeepFilterNet by dfn/ into libvoxat_dfn.a. Mirrors libDF/src/capi.rs.
#pragma once
#include <stddef.h>

typedef struct DFState DFState;

/// Loads a DeepFilterNet ONNX model (.tar.gz). atten_lim: max noise attenuation in dB.
DFState *df_create(const char *path, float atten_lim);
/// Hop size in samples (480 at 48 kHz).
size_t df_get_frame_length(DFState *st);
void df_set_atten_lim(DFState *st, float lim_db);
void df_set_post_filter_beta(DFState *st, float beta);
/// Processes one hop of 48 kHz mono samples. Returns the frame's local SNR.
float df_process_frame(DFState *st, float *input, float *output);
void df_free(DFState *st);
