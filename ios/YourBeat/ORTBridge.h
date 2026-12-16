// Minimal C wrapper around the ONNX Runtime C API for the stem separation model.
#ifndef ORTBridge_h
#define ORTBridge_h
#include <stdint.h>

typedef struct YBSession YBSession;

/// Creates a session for the model at `path`. low_memory: 0 off, 1 lean memory options, 2 also basic graph optimization only.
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

#endif
