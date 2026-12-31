// Minimal C wrapper around the ONNX Runtime C API for the stem separation model.
#ifndef ORTBridge_h
#define ORTBridge_h
#include <stdint.h>

typedef struct YBSession YBSession;

/// Creates a session for the model at `path`. low_memory: 0 off, 1 lean memory options, 2 also no graph optimization (least memory, a little slower),
/// 3 lean but with pre-packed weights (for models with 4-bit weights).
/// Returns NULL and fills `err` on failure.
YBSession *yb_session_create(const char *path, int threads, int use_coreml, int low_memory, char *err, int errlen);

/// Physical memory footprint of this process in bytes (what iOS's per-app memory limit counts).
uint64_t yb_memory_footprint(void);

/// Bytes this app can still allocate before iOS's per-app limit (0 if unknown).
uint64_t yb_available_memory(void);

/// Runs the model on `input` ([1, 2, frames] float) and writes the [1, 6, 2, frames] result into `output`.
/// Returns 0 on success.
int yb_session_run(YBSession *s, float *input, int64_t frames, float *output, char *err, int errlen);

void yb_session_release(YBSession *s);

/// Runs a model with several named inputs and outputs. Shapes are given 6 values per tensor (the first `ranks[i]` used).
/// Types: 1 float32, 7 int64 (ONNX element types). Outputs are written into the caller's buffers, which must match the shapes.
/// Returns 0 on success.
int yb_run(YBSession *s,
           int nin, const char *const *in_names, void *const *in_data, const int64_t *in_shapes, const int *in_ranks, const int *in_types,
           int nout, const char *const *out_names, void *const *out_data, const int64_t *out_shapes, const int *out_ranks,
           char *err, int errlen);

#endif
