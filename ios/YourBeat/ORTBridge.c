#include "ORTBridge.h"
#include <onnxruntime/onnxruntime_c_api.h>
#include <onnxruntime/coreml_provider_factory.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

struct YBSession {
    OrtEnv *env;
    OrtSession *session;
    OrtMemoryInfo *mem;
    char *in_name;
    char *out_name;
};

static const OrtApi *api(void) { return OrtGetApiBase()->GetApi(ORT_API_VERSION); }

static int fail_status(OrtStatus *st, char *err, int errlen) {
    if (!st) return 0;
    snprintf(err, (size_t)errlen, "%s", api()->GetErrorMessage(st));
    api()->ReleaseStatus(st);
    return 1;
}

#define TRY(expr) do { if (fail_status((expr), err, errlen)) goto fail; } while (0)

static char *copy_name(OrtAllocator *alloc, char *name) {
    char *c = strdup(name);
    api()->AllocatorFree(alloc, name);
    return c;
}

YBSession *yb_session_create(const char *path, int threads, int use_coreml, char *err, int errlen) {
    YBSession *s = calloc(1, sizeof(YBSession));
    OrtSessionOptions *opts = NULL;
    OrtAllocator *alloc = NULL;
    char *name = NULL;
    if (!s) { snprintf(err, (size_t)errlen, "out of memory"); return NULL; }
    TRY(api()->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "yourbeat", &s->env));
    TRY(api()->CreateSessionOptions(&opts));
    TRY(api()->SetIntraOpNumThreads(opts, threads));
    TRY(api()->SetSessionGraphOptimizationLevel(opts, ORT_ENABLE_ALL));
    if (use_coreml) {
        OrtStatus *st = OrtSessionOptionsAppendExecutionProvider_CoreML(opts, 0);
        if (st) api()->ReleaseStatus(st); // fall back to CPU silently
    }
    TRY(api()->CreateSession(s->env, path, opts, &s->session));
    api()->ReleaseSessionOptions(opts); opts = NULL;
    TRY(api()->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &s->mem));
    TRY(api()->GetAllocatorWithDefaultOptions(&alloc));
    TRY(api()->SessionGetInputName(s->session, 0, alloc, &name));
    s->in_name = copy_name(alloc, name);
    TRY(api()->SessionGetOutputName(s->session, 0, alloc, &name));
    s->out_name = copy_name(alloc, name);
    return s;
fail:
    if (opts) api()->ReleaseSessionOptions(opts);
    yb_session_release(s);
    return NULL;
}

int yb_session_run(YBSession *s, float *input, int64_t frames, float *output, char *err, int errlen) {
    OrtValue *in = NULL, *out = NULL;
    int64_t in_shape[3] = {1, 2, frames};
    int64_t out_shape[4] = {1, 6, 2, frames};
    int rc = 1;
    TRY(api()->CreateTensorWithDataAsOrtValue(s->mem, input, (size_t)(2 * frames) * sizeof(float), in_shape, 3,
                                              ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in));
    // pre-allocated output: ORT writes straight into our buffer
    TRY(api()->CreateTensorWithDataAsOrtValue(s->mem, output, (size_t)(12 * frames) * sizeof(float), out_shape, 4,
                                              ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &out));
    const char *in_names[1] = {s->in_name};
    const char *out_names[1] = {s->out_name};
    TRY(api()->Run(s->session, NULL, in_names, (const OrtValue *const *)&in, 1, out_names, 1, &out));
    rc = 0;
fail:
    if (in) api()->ReleaseValue(in);
    if (out) api()->ReleaseValue(out);
    return rc;
}

void yb_session_release(YBSession *s) {
    if (!s) return;
    if (s->session) api()->ReleaseSession(s->session);
    if (s->mem) api()->ReleaseMemoryInfo(s->mem);
    if (s->env) api()->ReleaseEnv(s->env);
    free(s->in_name);
    free(s->out_name);
    free(s);
}
