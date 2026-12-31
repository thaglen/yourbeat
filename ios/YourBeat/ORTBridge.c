#include "ORTBridge.h"
#include <onnxruntime/onnxruntime_c_api.h>
#include <onnxruntime/coreml_provider_factory.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <mach/mach.h>
#include <os/proc.h>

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

YBSession *yb_session_create(const char *path, int threads, int use_coreml, int low_memory, char *err, int errlen) {
    YBSession *s = calloc(1, sizeof(YBSession));
    OrtSessionOptions *opts = NULL;
    OrtAllocator *alloc = NULL;
    char *name = NULL;
    if (!s) { snprintf(err, (size_t)errlen, "out of memory"); return NULL; }
    TRY(api()->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "yourbeat", &s->env));
    TRY(api()->CreateSessionOptions(&opts));
    TRY(api()->SetIntraOpNumThreads(opts, threads));
    // low_memory 2: no graph optimization. While loading, it folds constants into large new tensors, which is what
    // took the 7.8 s separation model past iOS's limit. The output is the same without it, and each part a little slower.
    TRY(api()->SetSessionGraphOptimizationLevel(opts, low_memory == 2 ? ORT_DISABLE_ALL : ORT_ENABLE_ALL));
    if (low_memory) {
        // iOS kills apps that pass a per-app memory limit (about 3.5 GB on an iPhone 17 Pro Max, less on others).
        TRY(api()->DisableCpuMemArena(opts));       // give freed tensors back instead of keeping a growing arena
        TRY(api()->DisableMemPattern(opts));        // don't pre-plan one big block for every intermediate tensor
        // no second, pre-packed copy of the weights. low_memory 3 keeps it: a model with 4-bit weights would unpack them
        // again for every single run without it, which is many times slower
        if (low_memory != 3) TRY(api()->AddSessionConfigEntry(opts, "session.disable_prepacking", "1"));
    }
    if (use_coreml) {
        OrtStatus *st = OrtSessionOptionsAppendExecutionProvider_CoreML(opts, 0);
        if (st) api()->ReleaseStatus(st); // fall back to CPU silently
    }
    TRY(api()->CreateSession(s->env, path, opts, &s->session));
    api()->ReleaseSessionOptions(opts); opts = NULL;
    TRY(api()->CreateCpuMemoryInfo(OrtDeviceAllocator, OrtMemTypeDefault, &s->mem));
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

static size_t elem_size(int type) { return type == 7 ? 8 : 4; }

int yb_run(YBSession *s,
           int nin, const char *const *in_names, void *const *in_data, const int64_t *in_shapes, const int *in_ranks, const int *in_types,
           int nout, const char *const *out_names, void *const *out_data, const int64_t *out_shapes, const int *out_ranks,
           char *err, int errlen) {
    OrtValue *ins[16] = {0}, *outs[16] = {0};
    int rc = 1;
    if (nin > 16 || nout > 16) { snprintf(err, (size_t)errlen, "too many tensors"); return 1; }
    for (int i = 0; i < nin; i++) {
        const int64_t *sh = in_shapes + 6 * i;
        size_t n = 1;
        for (int d = 0; d < in_ranks[i]; d++) n *= (size_t)sh[d];
        TRY(api()->CreateTensorWithDataAsOrtValue(s->mem, in_data[i], n * elem_size(in_types[i]), sh, (size_t)in_ranks[i],
                                                  (ONNXTensorElementDataType)in_types[i], &ins[i]));
    }
    for (int i = 0; i < nout; i++) {
        const int64_t *sh = out_shapes + 6 * i;
        size_t n = 1;
        for (int d = 0; d < out_ranks[i]; d++) n *= (size_t)sh[d];
        TRY(api()->CreateTensorWithDataAsOrtValue(s->mem, out_data[i], n * 4, sh, (size_t)out_ranks[i],
                                                  ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &outs[i]));
    }
    TRY(api()->Run(s->session, NULL, in_names, (const OrtValue *const *)ins, (size_t)nin, out_names, (size_t)nout, outs));
    rc = 0;
fail:
    for (int i = 0; i < 16; i++) { if (ins[i]) api()->ReleaseValue(ins[i]); if (outs[i]) api()->ReleaseValue(outs[i]); }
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

uint64_t yb_memory_footprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) != KERN_SUCCESS) return 0;
    return info.phys_footprint;
}

uint64_t yb_available_memory(void) {
    return (uint64_t)os_proc_available_memory();
}
