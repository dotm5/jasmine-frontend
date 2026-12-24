// Optional Snapdragon edition. The bridge owns one interpreter per session.
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <limits.h>
#include <math.h>
#include <dlfcn.h>
#include <string.h>
#include <sys/system_properties.h>
#include "QnnTFLiteDelegate.h"

// Public, opaque TensorFlow Lite C API (LiteRT 1.2).
typedef struct TfLiteModel TfLiteModel;
typedef struct TfLiteInterpreterOptions TfLiteInterpreterOptions;
typedef struct TfLiteInterpreter TfLiteInterpreter;
typedef struct TfLiteTensor TfLiteTensor;
extern TfLiteModel *TfLiteModelCreate(const void *,size_t);
extern void TfLiteModelDelete(TfLiteModel *);
extern TfLiteInterpreterOptions *TfLiteInterpreterOptionsCreate(void);
extern void TfLiteInterpreterOptionsDelete(TfLiteInterpreterOptions *);
extern void TfLiteInterpreterOptionsAddDelegate(TfLiteInterpreterOptions *,TfLiteDelegate *);
extern TfLiteInterpreter *TfLiteInterpreterCreate(const TfLiteModel *,const TfLiteInterpreterOptions *);
extern void TfLiteInterpreterDelete(TfLiteInterpreter *);
extern int TfLiteInterpreterAllocateTensors(TfLiteInterpreter *);
extern int TfLiteInterpreterInvoke(TfLiteInterpreter *);
extern TfLiteTensor *TfLiteInterpreterGetInputTensor(const TfLiteInterpreter *,int32_t);
extern const TfLiteTensor *TfLiteInterpreterGetOutputTensor(const TfLiteInterpreter *,int32_t);
extern size_t TfLiteTensorByteSize(const TfLiteTensor *);
extern void *TfLiteTensorData(const TfLiteTensor *);

static const uint8_t model[] __attribute__((aligned(16))) = {
#include "model.inc"
};
typedef struct {
    TfLiteModel *model;
    TfLiteDelegate *delegate;
    TfLiteInterpreter *engine;
    char directory[PATH_MAX];
    bool measured;
} Session;

void jasmine_htp_close(Session *s) {
    if (!s) return;
    if (s->engine) TfLiteInterpreterDelete(s->engine);
    if (s->delegate) TfLiteQnnDelegateDelete(s->delegate);
    if (s->model) TfLiteModelDelete(s->model);
    free(s);
}

Session *jasmine_htp_open(void) {
    char soc[PROP_VALUE_MAX]={0};
    __system_property_get("ro.soc.model",soc);
    if (strcmp(soc,"SM8650")) return NULL;
    Dl_info info;
    if (!dladdr((void*)jasmine_htp_open,&info) || !info.dli_fname) return NULL;
    Session *s=calloc(1,sizeof(*s));
    if (!s) return NULL;
    if (strlcpy(s->directory,info.dli_fname,sizeof s->directory)>=sizeof s->directory) goto fail;
    char *last=strrchr(s->directory,'/');
    if (!last) goto fail;
    *last=0;
    TfLiteQnnDelegateOptions options=TfLiteQnnDelegateOptionsDefault();
    options.backend_type=kHtpBackend;
    options.skel_library_dir=s->directory;
    options.htp_options.precision=kHtpFp16;
    options.htp_options.performance_mode=kHtpHighPerformance;
    options.htp_options.perf_ctrl_strategy=kHtpPerfCtrlManual;
    options.profiling=kBasicProfiling;
    options.log_level=kLogLevelError;
    s->model=TfLiteModelCreate(model,sizeof model);
    if (!s->model) goto fail;
    s->delegate=TfLiteQnnDelegateCreate(&options);
    if (!s->delegate) goto fail;
    TfLiteInterpreterOptions *config=TfLiteInterpreterOptionsCreate();
    if (!config) goto fail;
    TfLiteInterpreterOptionsAddDelegate(config,s->delegate);
    s->engine=TfLiteInterpreterCreate(s->model,config);
    TfLiteInterpreterOptionsDelete(config);
    if (!s->engine || TfLiteInterpreterAllocateTensors(s->engine)) goto fail;
    return s;
fail:
    jasmine_htp_close(s);
    return NULL;
}

void jasmine_htp_vote(Session *s, int active) {
    TfLiteQnnDelegateSetPerf(s->delegate, active ? kPerformanceVote : kPerformanceRelease);
}

int jasmine_htp_run(Session *s,const uint8_t *src,uint8_t *dst) {
    const int n=128*128;
    TfLiteTensor *in=TfLiteInterpreterGetInputTensor(s->engine,0);
    if (!in || TfLiteTensorByteSize(in)!=n*sizeof(float)) return -1;
    float *a=TfLiteTensorData(in);
    if (!a) return -2;
    for (int i=0;i<n;i++) a[i]=src[i]*(1.f/255.f);
    if (TfLiteInterpreterInvoke(s->engine)) return -3;
    // Require actual delegate profiling data, not just successful construction.
    if (!s->measured) {
        TfLiteQnnDelegateProfilingResult result=TfLiteQnnDelegateGetProfilingResult(s->delegate);
        if (!result.buffer || !result.buffer_length) return -4;
        s->measured=true;
    }
    TfLiteQnnDelegateClearProfilingResult(s->delegate);
    const TfLiteTensor *out=TfLiteInterpreterGetOutputTensor(s->engine,0);
    if (!out || TfLiteTensorByteSize(out)!=4*n*sizeof(float)) return -5;
    const float *b=TfLiteTensorData(out);
    if (!b) return -6;
    for (int i=0;i<4*n;i++) {
        if (!isfinite(b[i])) return -7;
        dst[i]=(uint8_t)(fminf(255.f,fmaxf(0.f,b[i]*255.f))+.5f);
    }
    return 0;
}
