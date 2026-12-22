// S1 capability check: do CUDA green contexts split this GPU's SMs on Windows (WDDM), and can two processes run at once?
// Build: workloads\background\build.bat experiments\s1_spatial\gc_probe.cu experiments\s1_spatial\gc_probe.exe -lcuda
//
// Each "job" launches blocks of 256 threads; every block spins for `spin_us` microseconds of GPU wall time
// (%globaltimer) and records its SM id (%smid) and start/end timestamps. Modes:
//   solo    <sms|0> : one job alone (0 = full GPU, primary context; n = green context of n SMs)
//   pair    <smsA>  : job A in a green context of smsA SMs and job B in a green context of the remaining SMs, launched together
//   streams         : job A and job B on two streams of the primary context (no partition), launched together
//   proc    <sms|0|1000+k> <tag> <seconds> : repeated jobs for `seconds` (cross-process test: start two at once).
//                     1000+k = the remainder after splitting off k SMs.
// Output: one JSON line per job to stdout ({"mode","job","rep","ctx_sms","blocks","t0_ns","t1_ns","dur_ms","n_sm_used","sm_set"}),
// plus raw per-block rows (mode,job,rep,smid,t0_ns,t1_ns) to <dir>/<tag>_blocks.csv with --raw <dir>.
// Exit code != 0 on any CUDA error (no fallback).
#include <cuda.h>
#include <cuda_runtime.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>
#include <set>
#include <algorithm>
#include <chrono>

#define CK(x) do { CUresult r_ = (x); if (r_ != CUDA_SUCCESS) { const char* s_ = nullptr; cuGetErrorString(r_, &s_); \
    fprintf(stderr, "CUDA driver error %d (%s) at %s:%d: %s\n", (int)r_, s_ ? s_ : "?", __FILE__, __LINE__, #x); exit(2); } } while (0)
#define CR(x) do { cudaError_t r_ = (x); if (r_ != cudaSuccess) { \
    fprintf(stderr, "CUDA runtime error %d (%s) at %s:%d: %s\n", (int)r_, cudaGetErrorString(r_), __FILE__, __LINE__, #x); exit(2); } } while (0)

__device__ __forceinline__ unsigned long long gtime() { unsigned long long t; asm volatile("mov.u64 %0, %%globaltimer;" : "=l"(t)); return t; }
__device__ __forceinline__ unsigned int smid() { unsigned int s; asm volatile("mov.u32 %0, %%smid;" : "=r"(s)); return s; }

// A block that is swapped out (WDDM time slice) and resumed still ends at start + spin_ns, so [t0, t1] alone would count the
// off time as running. Thread 0 therefore polls the clock continuously and records every gap longer than GAP_NS between two
// consecutive reads (up to MAXG per block): those are the moments the block was not on the GPU.
#define MAXG 64
#define GAP_NS 20000ull
__global__ void spin(unsigned long long spin_ns, unsigned long long* t0, unsigned long long* t1, unsigned int* sm,
                     unsigned long long* gaps, unsigned int* ngaps) {
    __shared__ unsigned long long start;
    if (threadIdx.x == 0) {
        start = gtime();
        unsigned long long prev = start, now; unsigned n = 0;
        unsigned long long* g = gaps + (size_t)blockIdx.x * MAXG * 2;
        do {
            now = gtime();
            if (now - prev > GAP_NS && n < MAXG) { g[2 * n] = prev; g[2 * n + 1] = now; n++; }
            prev = now;
        } while (now - start < spin_ns);
        t0[blockIdx.x] = start; t1[blockIdx.x] = now; sm[blockIdx.x] = smid(); ngaps[blockIdx.x] = n;
    }
    __syncthreads();
}

struct Ctx { CUcontext ctx = nullptr; CUgreenCtx g = nullptr; CUstream s = nullptr; unsigned sms = 0; };
struct Job { std::string name; Ctx* c; int blocks; unsigned long long* t0; unsigned long long* t1; unsigned* sm; unsigned long long* gaps; unsigned* ng; };

static CUdevice dev;
static CUcontext primary;
static unsigned total_sms;

static Ctx make_primary_stream() {
    Ctx c; c.ctx = primary; c.sms = total_sms; CK(cuCtxSetCurrent(primary)); CK(cuStreamCreate(&c.s, CU_STREAM_NON_BLOCKING)); return c;
}
static bool wq_balanced = false;     // --wq-balanced: give each green context its own workqueues where the driver can
static Ctx make_green(const CUdevResource& r) {
    Ctx c; CUdevResourceDesc d; CUdevResource rr[2]; rr[0] = r; unsigned n = 1;
    if (wq_balanced) {
        CK(cuDeviceGetDevResource(dev, &rr[1], CU_DEV_RESOURCE_TYPE_WORKQUEUE_CONFIG));
        rr[1].wqConfig.sharingScope = CU_WORKQUEUE_SCOPE_GREEN_CTX_BALANCED; n = 2;
    }
    CK(cuDevResourceGenerateDesc(&d, rr, n));
    CK(cuGreenCtxCreate(&c.g, d, dev, CU_GREEN_CTX_DEFAULT_STREAM));
    CK(cuCtxFromGreenCtx(&c.ctx, c.g));
    CK(cuGreenCtxStreamCreate(&c.s, c.g, CU_STREAM_NON_BLOCKING, 0));
    c.sms = r.sm.smCount; return c;
}
// Split the device SMs into one group of n SMs and the remainder.
static void split(unsigned n, CUdevResource& a, CUdevResource& rest) {
    CUdevResource all; CK(cuDeviceGetDevResource(dev, &all, CU_DEV_RESOURCE_TYPE_SM));
    unsigned groups = 1; CK(cuDevSmResourceSplitByCount(&a, &groups, &all, &rest, 0, n));
    if (groups != 1) { fprintf(stderr, "split returned %u groups\n", groups); exit(2); }
}
static Job make_job(const char* name, Ctx* c, int blocks) {
    Job j; j.name = name; j.c = c; j.blocks = blocks;
    CK(cuCtxSetCurrent(c->ctx));
    CR(cudaMalloc(&j.t0, blocks * 8)); CR(cudaMalloc(&j.t1, blocks * 8)); CR(cudaMalloc(&j.sm, blocks * 4));
    CR(cudaMalloc(&j.gaps, (size_t)blocks * MAXG * 16)); CR(cudaMalloc(&j.ng, blocks * 4));
    return j;
}
static void launch(Job& j, unsigned long long spin_ns) {
    CK(cuCtxSetCurrent(j.c->ctx));
    spin<<<j.blocks, 256, 0, (cudaStream_t)j.c->s>>>(spin_ns, j.t0, j.t1, j.sm, j.gaps, j.ng);
    CR(cudaGetLastError());
}
static FILE* raw = nullptr;
static void report(const char* mode, Job& j, int rep, bool sync = true) {
    CK(cuCtxSetCurrent(j.c->ctx)); if (sync) CK(cuStreamSynchronize(j.c->s));
    std::vector<unsigned long long> a(j.blocks), b(j.blocks); std::vector<unsigned> s(j.blocks);
    CR(cudaMemcpy(a.data(), j.t0, j.blocks * 8, cudaMemcpyDeviceToHost));
    CR(cudaMemcpy(b.data(), j.t1, j.blocks * 8, cudaMemcpyDeviceToHost));
    CR(cudaMemcpy(s.data(), j.sm, j.blocks * 4, cudaMemcpyDeviceToHost));
    std::vector<unsigned long long> g((size_t)j.blocks * MAXG * 2); std::vector<unsigned> ng(j.blocks);
    CR(cudaMemcpy(g.data(), j.gaps, g.size() * 8, cudaMemcpyDeviceToHost));
    CR(cudaMemcpy(ng.data(), j.ng, j.blocks * 4, cudaMemcpyDeviceToHost));
    unsigned long long gap_ns = 0; unsigned gap_n = 0;
    for (int i = 0; i < j.blocks; i++) for (unsigned k = 0; k < ng[i]; k++) { gap_ns += g[(size_t)i * MAXG * 2 + 2 * k + 1] - g[(size_t)i * MAXG * 2 + 2 * k]; gap_n++; }
    std::set<unsigned> ss(s.begin(), s.end());
    unsigned long long t0 = *std::min_element(a.begin(), a.end()), t1 = *std::max_element(b.begin(), b.end());
    printf("{\"mode\":\"%s\",\"job\":\"%s\",\"rep\":%d,\"ctx_sms\":%u,\"blocks\":%d,\"t0_ns\":%llu,\"t1_ns\":%llu,\"dur_ms\":%.3f,\"n_sm_used\":%zu,\"sm_set\":[",
           mode, j.name.c_str(), rep, j.c->sms, j.blocks, t0, t1, (t1 - t0) / 1e6, ss.size());
    bool first = true; for (unsigned x : ss) { printf(first ? "%u" : ",%u", x); first = false; }
    printf("],\"gaps\":%u,\"gap_ms_sum\":%.3f}\n", gap_n, gap_ns / 1e6); fflush(stdout);
    if (raw) for (int i = 0; i < j.blocks; i++) {
        fprintf(raw, "%s,%s,%d,%u,%llu,%llu,", mode, j.name.c_str(), rep, s[i], a[i], b[i]);
        for (unsigned k = 0; k < ng[i]; k++) fprintf(raw, "%s%llu-%llu", k ? ";" : "", g[(size_t)i * MAXG * 2 + 2 * k], g[(size_t)i * MAXG * 2 + 2 * k + 1]);
        fprintf(raw, "\n");
    }
}

int main(int argc, char** argv) {
    if (argc < 2) { fprintf(stderr, "usage: gc_probe solo|pair|streams|proc ... [--blocks-per-sm n] [--spin-us n] [--reps n] [--raw dir]\n"); return 1; }
    std::string mode = argv[1];
    int bps = 6, reps = 5; double spin_us = 2000; const char* rawdir = nullptr;
    std::vector<std::string> pos;
    for (int i = 2; i < argc; i++) {
        if (!strcmp(argv[i], "--blocks-per-sm")) bps = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--spin-us")) spin_us = atof(argv[++i]);
        else if (!strcmp(argv[i], "--reps")) reps = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--raw")) rawdir = argv[++i];
        else if (!strcmp(argv[i], "--wq-balanced")) wq_balanced = true;
        else pos.push_back(argv[i]);
    }
    CK(cuInit(0)); CK(cuDeviceGet(&dev, 0));
    CR(cudaSetDevice(0)); CR(cudaFree(0)); CK(cuCtxGetCurrent(&primary));
    CUdevResource all; CK(cuDeviceGetDevResource(dev, &all, CU_DEV_RESOURCE_TYPE_SM)); total_sms = all.sm.smCount;
    char name[256]; CK(cuDeviceGetName(name, 256, dev)); int drv; CK(cuDriverGetVersion(&drv));
    fprintf(stderr, "{\"device\":\"%s\",\"driver_cuda\":%d,\"total_sms\":%u,\"min_partition\":%u,\"cosched_align\":%u}\n",
            name, drv, total_sms, all.sm.minSmPartitionSize, all.sm.smCoscheduledAlignment);
    unsigned long long spin_ns = (unsigned long long)(spin_us * 1000);
    std::string tag = mode;
    if ((mode == "proc" || mode == "procq") && pos.size() >= 2) tag = pos[1];
    if (rawdir) { std::string p = std::string(rawdir) + "/" + tag + "_blocks.csv"; raw = fopen(p.c_str(), "w"); if (!raw) { perror(p.c_str()); return 1; }
                  fprintf(raw, "mode,job,rep,smid,t0_ns,t1_ns,gaps\n"); }

    // Job A is sized for a 12-SM share: 4 waves there, about 1.3 waves on the full GPU.
    const int blocksA = bps * 12 * 4;
    if (mode == "solo") {
        unsigned n = pos.empty() ? 0 : atoi(pos[0].c_str());
        Ctx c; CUdevResource a, rest;
        if (n) { split(n, a, rest); c = make_green(a); } else c = make_primary_stream();
        Job j = make_job("A", &c, blocksA);
        for (int r = 0; r < reps; r++) { launch(j, spin_ns); report("solo", j, r); }
    } else if (mode == "pair" || mode == "streams") {
        Ctx ca, cb;
        if (mode == "pair") { unsigned n = pos.empty() ? 12 : atoi(pos[0].c_str()); CUdevResource a, rest; split(n, a, rest); ca = make_green(a); cb = make_green(rest); }
        else { ca = make_primary_stream(); cb = make_primary_stream(); }
        Job ja = make_job("A", &ca, blocksA), jb = make_job("B", &cb, bps * (int)(mode == "pair" ? cb.sms : 24) * 4);
        for (int r = 0; r < reps; r++) { launch(ja, spin_ns); launch(jb, spin_ns); report(mode.c_str(), ja, r); report(mode.c_str(), jb, r); }
    } else if (mode == "late") {
        // B (remainder SMs) starts a long kernel (one wave spinning `long_ms`); `gap_ms` later A (12 SMs) submits a short one.
        // Concurrent if A starts before B ends. Tests whether work submitted while another green context is busy waits in a shared queue.
        double long_ms = pos.size() >= 1 ? atof(pos[0].c_str()) : 300, gap_ms = pos.size() >= 2 ? atof(pos[1].c_str()) : 20;
        CUdevResource a, rest; split(12, a, rest); Ctx ca = make_green(a), cb = make_green(rest);
        Job jb = make_job("B_long", &cb, bps * (int)cb.sms), ja = make_job("A_late", &ca, bps * 12);
        for (int r = 0; r < reps; r++) {
            launch(jb, (unsigned long long)(long_ms * 1e6));
            CK(cuStreamQuery(cb.s) == CUDA_ERROR_NOT_READY ? CUDA_SUCCESS : CUDA_SUCCESS);   // flush the submission
            auto until = std::chrono::steady_clock::now() + std::chrono::microseconds((long long)(gap_ms * 1000));
            while (std::chrono::steady_clock::now() < until) { }
            launch(ja, spin_ns);
            report(wq_balanced ? "late_wqbal" : "late", ja, r); report(wq_balanced ? "late_wqbal" : "late", jb, r);
        }
    } else if (mode == "proc") {
        unsigned n = pos.empty() ? 0 : atoi(pos[0].c_str());
        double secs = pos.size() >= 3 ? atof(pos[2].c_str()) : 3.0;
        Ctx c; CUdevResource a, rest;
        if (n > 1000) { split(n - 1000, a, rest); c = make_green(rest); }
        else if (n) { split(n, a, rest); c = make_green(a); } else c = make_primary_stream();
        Job j = make_job(tag.c_str(), &c, bps * (int)c.sms * 4);
        int reps_p = (int)(secs * 1e6 / (spin_us * 4)) + 1;
        for (int r = 0; r < reps_p; r++) { launch(j, spin_ns); report("proc", j, r); }
    } else if (mode == "procq") {
        // Like proc on the full GPU, but QD jobs stay queued: job r uses ring slot r % QD, and a slot is read back (after its event)
        // only when it is about to be reused, so the GPU never waits for the host between jobs (E1c, journal 0083).
        const int QD = 4;
        double secs = pos.size() >= 3 ? atof(pos[2].c_str()) : 3.0;
        Ctx c = make_primary_stream();
        std::vector<Job> ring; std::vector<CUevent> ev(QD);
        for (int k = 0; k < QD; k++) { ring.push_back(make_job(tag.c_str(), &c, bps * (int)c.sms * 4)); CK(cuEventCreate(&ev[k], CU_EVENT_DISABLE_TIMING)); }
        int reps_p = (int)(secs * 1e6 / (spin_us * 4)) + 1;
        for (int r = 0; r < reps_p + QD; r++) {
            int k = r % QD;
            if (r >= QD) { CK(cuEventSynchronize(ev[k])); report("procq", ring[k], r - QD, false); }
            if (r < reps_p) { launch(ring[k], spin_ns); CK(cuEventRecord(ev[k], c.s)); }
        }
    } else { fprintf(stderr, "unknown mode %s\n", mode.c_str()); return 1; }
    if (raw) fclose(raw);
    return 0;
}
