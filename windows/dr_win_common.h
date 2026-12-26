#pragma once
#include <cstdint>
#include <string>
#include <vector>

namespace dr {

struct FrameRect {
    int x = 0;
    int y = 0;
    int w = 0;
    int h = 0;
};

struct CapturedFrame {
    int width = 0;
    int height = 0;
    bool is_sparse = false;          // true => bgra_tile populated, false => encode D3D11 texture
    FrameRect dirty{};               // valid when is_sparse == true
    std::vector<uint8_t> bgra_tile;  // tightly packed dirty.w * dirty.h * 4 BGRA bytes
    void* d3d11_texture = nullptr;   // ID3D11Texture2D* (owned by capture until next acquire)
    uint64_t capture_ns = 0;
    double acquire_ms = 0.0;
    double readback_ms = 0.0;
};

struct EncodedPacket {
    std::vector<uint8_t> annexb;     // HEVC Annex-B access unit (includes VPS/SPS/PPS on IDR)
    bool is_keyframe = false;
    double encode_ms = 0.0;
};

struct MonitorBounds {
    int left = 0;
    int top = 0;
    int width = 1920;
    int height = 1080;
    std::wstring device_name;
    bool is_virtual = false;
};

// Monotonic nanoseconds (matches Linux CLOCK_MONOTONIC / Python time.monotonic_ns semantics)
uint64_t monotonic_ns();

} // namespace dr
