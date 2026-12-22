// E1 process B: repeated cudaMemcpyAsync for a fixed time; prints one JSON line per copy and a summary line.
// Usage: e1_copy h2d|d2h|d2d [--mib 256] [--seconds 8]
// Build: nvcc -O2 -o e1_copy.exe e1_copy.cu
#include <cuda_runtime.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <chrono>
#include <string>
#include <vector>
#include <algorithm>

#define CR(x) do { cudaError_t r_ = (x); if (r_ != cudaSuccess) { \
    fprintf(stderr, "CUDA error %d (%s) at %s:%d: %s\n", (int)r_, cudaGetErrorString(r_), __FILE__, __LINE__, #x); exit(2); } } while (0)

int main(int argc, char** argv) {
    if (argc < 2) { fprintf(stderr, "usage: e1_copy h2d|d2h|d2d [--mib n] [--seconds s]\n"); return 1; }
    std::string mode = argv[1];
    size_t mib = 256; double secs = 8; bool no_events = false;
    for (int i = 2; i < argc; i++) {
        if (!strcmp(argv[i], "--no-events")) no_events = true;
        else if (!strcmp(argv[i], "--mib")) mib = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--seconds")) secs = atof(argv[++i]);
    }
    if (mode != "h2d" && mode != "d2h" && mode != "d2d") { fprintf(stderr, "unknown mode %s\n", mode.c_str()); return 1; }
    size_t bytes = mib << 20;
    void *h = nullptr, *d0 = nullptr, *d1 = nullptr;
    CR(cudaMallocHost(&h, bytes)); CR(cudaMalloc(&d0, bytes)); CR(cudaMalloc(&d1, bytes));
    memset(h, 1, bytes); CR(cudaMemset(d0, 2, bytes));
    cudaStream_t s; CR(cudaStreamCreateWithFlags(&s, cudaStreamNonBlocking));
    cudaEvent_t e0, e1; CR(cudaEventCreate(&e0)); CR(cudaEventCreate(&e1));
    auto copy = [&]() {
        if (mode == "h2d") CR(cudaMemcpyAsync(d0, h, bytes, cudaMemcpyHostToDevice, s));
        else if (mode == "d2h") CR(cudaMemcpyAsync(h, d0, bytes, cudaMemcpyDeviceToHost, s));
        else CR(cudaMemcpyAsync(d1, d0, bytes, cudaMemcpyDeviceToDevice, s));
    };
    copy(); CR(cudaStreamSynchronize(s));   // warm-up, not reported
    // D2D moves bytes twice through DRAM (read + write); GB/s below counts the buffer size once, for every mode.
    std::vector<double> gbps;
    auto epoch_ns = []() { return (long long)std::chrono::duration_cast<std::chrono::nanoseconds>(
                                     std::chrono::system_clock::now().time_since_epoch()).count(); };
    long long ep0 = epoch_ns();
    auto start = std::chrono::steady_clock::now();
    int it = 0;
    while (std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count() < secs) {
        auto th = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
        float ms = 0;
        if (no_events) {   // host timing only: nothing but the copy is submitted
            auto h0 = std::chrono::steady_clock::now(); copy(); CR(cudaStreamSynchronize(s));
            ms = (float)std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - h0).count();
        } else {
            CR(cudaEventRecord(e0, s)); copy(); CR(cudaEventRecord(e1, s)); CR(cudaEventSynchronize(e1));
            CR(cudaEventElapsedTime(&ms, e0, e1));
        }
        double g = bytes / (ms / 1e3) / 1e9; gbps.push_back(g);
        printf("{\"mode\":\"%s\",\"iter\":%d,\"t_s\":%.4f,\"ms\":%.3f,\"gbps\":%.3f}\n", mode.c_str(), it++, th, ms, g);
    }
    double wall = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
    std::vector<double> sorted = gbps; std::sort(sorted.begin(), sorted.end());
    printf("{\"summary\":true,\"mode\":\"%s\",\"mib\":%zu,\"iters\":%zu,\"wall_s\":%.3f,\"gbps_total\":%.3f,\"gbps_median\":%.3f,"
           "\"epoch_start_ns\":%lld,\"epoch_end_ns\":%lld}\n",
           mode.c_str(), mib, gbps.size(), wall, gbps.size() * (double)bytes / wall / 1e9, sorted[sorted.size() / 2], ep0, epoch_ns());
    return 0;
}
