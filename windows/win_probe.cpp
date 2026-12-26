// Build with make win_probe.exe in windows/. Use --synthetic --tile-test
// to run without desktop motion. Move a small window for live tile samples.
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include "capture.h"
#include "encoder.h"
#include <d3d11_1.h>
#include <wrl/client.h>
#include <zlib.h>
#include <algorithm>
#include <charconv>
#include <cstdio>
#include <string_view>

namespace {
using namespace dr;
using Microsoft::WRL::ComPtr;

struct Options {
    uint32_t frames = 120, bitrate = 20000000;
    bool synthetic = false, tiles = false;
    bool parse(int argc, char** argv) {
        for (int i = 1; i < argc; ++i) {
            std::string_view arg = argv[i];
            if (arg == "--synthetic") synthetic = true;
            else if (arg == "--tile-test") tiles = true;
            else if ((arg == "--frames" || arg == "--bitrate") && ++i < argc) {
                auto& value = arg == "--frames" ? frames : bitrate;
                std::string_view str = argv[i];
                auto end = str.data()+str.size();
                auto result = std::from_chars(str.data(), end, value);
                if (result.ec != std::errc{} || result.ptr != end || !value) return false;
            } else return false;
        }
        return true;
    }
};

struct Animation {
    ComPtr<ID3D11DeviceContext1> ctx;
    ComPtr<ID3D11Texture2D> texture;
    ComPtr<ID3D11RenderTargetView> view;
    UINT w = 0, h = 0;
    bool init(DxgiCapture& cap) {
        D3D11_TEXTURE2D_DESC d{};
        d.Width = w = cap.width();
        d.Height = h = cap.height();
        d.MipLevels = d.ArraySize = d.SampleDesc.Count = 1;
        d.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        d.BindFlags = D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
        return SUCCEEDED(cap.context()->QueryInterface(IID_PPV_ARGS(ctx.GetAddressOf()))) &&
            SUCCEEDED(cap.device()->CreateTexture2D(&d, nullptr, &texture)) &&
            SUCCEEDED(cap.device()->CreateRenderTargetView(texture.Get(), nullptr, &view));
    }
    ID3D11Texture2D* draw(UINT frame) {
        const float bg[]{0.05f,0.08f,0.14f,1};
        ctx->ClearRenderTargetView(view.Get(), bg);
        for (UINT i = 0; i < 96; ++i) {
            LONG x = (frame*(i%7+1)+i*137)%w;
            LONG y = (frame*(i%3+1)+i*53)%h;
            D3D11_RECT rect{x,y,std::min<LONG>(w,x+LONG(w/9)),std::min<LONG>(h,y+LONG(h/12))};
            float color[]{(i%9)/9.f, ((frame+i)%90)/90.f, (i%13)/13.f, 1};
            ctx->ClearView(view.Get(), color, &rect, 1);
        }
        return texture.Get();
    }
};

struct Timings {
    std::vector<double> ms;
    void print(const char* label) {
        if (ms.empty()) {
            std::printf("%s unavailable (no samples)\n", label);
            return;
        }
        std::sort(ms.begin(), ms.end());
        auto percentile = [&](size_t p) { return ms[(ms.size()*p-1)/100]; };
        std::printf("%s n=%zu p50=%.3f p95=%.3f max=%.3f ms\n",
            label, ms.size(), percentile(50), percentile(95), ms.back());
    }
};

struct Tiles {
    Timings timings;
    std::vector<Bytef> compressed;
    uint64_t raw = 0, packed = 0;
    bool add(const CapturedFrame& f) {
        const auto& bytes = f.bgra_tile;
        if (!f.is_sparse || bytes.size() != size_t(f.dirty.w)*f.dirty.h*4) return false;
        auto start = monotonic_ns();
        uLongf len = compressBound(uLong(bytes.size()));
        compressed.resize(len);
        if (compress2(compressed.data(), &len, bytes.data(), uLong(bytes.size()), 1) != Z_OK) return false;
        timings.ms.push_back(f.readback_ms + (monotonic_ns()-start)/1e6);
        raw += bytes.size();
        packed += len;
        return true;
    }
    void print(const char* label) {
        timings.print(label);
        if (packed) std::printf("  raw/compressed %.2fx\n", double(raw)/packed);
    }
};

bool tile_test(DxgiCapture& cap, Animation& anim, UINT count, bool desktop) {
    CapturedFrame frame;
    Tiles synthetic, live;
    int w = cap.width()/4, h = cap.height()/4;
    for (UINT i = 0; i < count; ++i) {
        dr::FrameRect r{int(i*17%(cap.width()-w+1)), int(i*7%(cap.height()-h+1)), w, h};
        if (!cap.read_tile(anim.draw(i), r, frame) || !synthetic.add(frame)) return false;
    }
    synthetic.print("Synthetic BGRA readback + zlib level 1");
    if (desktop) {
        std::puts("Sampling live dirty rectangles for up to 3 seconds...");
        auto deadline = monotonic_ns()+3000000000ULL;
        while (live.timings.ms.size() < count && monotonic_ns() < deadline) {
            if (cap.acquire(frame, 33, false) && frame.is_sparse && !live.add(frame)) return false;
        }
    }
    live.print("Live BGRA readback + zlib level 1");
    return true;
}

// Independently verify ordered four-byte prefixes before each IDR picture.
bool verify(const EncodedPacket& packet, bool required, UINT& idrs) {
    auto& b = packet.annexb;
    int next = 32;
    for (size_t i = 2; i+2 < b.size(); ++i) {
        if (b[i] != 1 || b[i-1] || b[i-2]) continue;
        int type = (b[i+1] >> 1) & 63;
        if (type == next && i >= 3 && !b[i-3]) ++next;
        if (type == 19 || type == 20) {
            ++idrs;
            return next == 35 && packet.is_keyframe;
        }
        if (type < 32) return !packet.is_keyframe && !required;
    }
    return false;
}

bool bench(DxgiCapture& cap, Animation& anim, const Options& opt) {
    ComPtr<IDXGIDevice> dxgi;
    ComPtr<IDXGIAdapter> adapter;
    DXGI_ADAPTER_DESC desc{};
    if (FAILED(cap.device()->QueryInterface(IID_PPV_ARGS(dxgi.GetAddressOf()))) ||
        FAILED(dxgi->GetAdapter(&adapter)) || FAILED(adapter->GetDesc(&desc))) return false;
    std::printf("GPU %ls\n", desc.Description);
    HevcEncoder enc;
    if (!enc.init(cap.device(), cap.width(), cap.height(), opt.bitrate)) {
        std::fprintf(stderr, "No usable D3D11 HEVC encoder\n");
        return false;
    }
    std::printf("HEVC MFT %ls\n", enc.friendly_name().c_str());
    CapturedFrame frame;
    EncodedPacket packet;
    Timings times;
    UINT idrs = 0;
    uint64_t bytes = 0;
    bool switched = false;
    auto start = monotonic_ns();
    for (UINT i = 0; i < opt.frames; ++i) {
        ID3D11Texture2D* src;
        if (opt.synthetic) src = anim.draw(i);
        else {
            if (!cap.acquire(frame, 1500, true)) {
                std::fprintf(stderr, "Desktop unavailable or idle. Try --synthetic.\n");
                return false;
            }
            src = static_cast<ID3D11Texture2D*>(frame.d3d11_texture);
        }
        if (i == opt.frames/2) {
            UINT rate = opt.bitrate > 8000000 ? opt.bitrate/2 : opt.bitrate*2;
            bool accepted = enc.set_bitrate(rate);
            UINT actual = enc.bitrate();
            switched = accepted && actual == rate;
            std::printf("Live bitrate switch requested=%u readback=%u bps %s\n",
                        rate, actual, switched ? "PASS" : "FAIL");
        }
        bool force = i == 0 || i == opt.frames/2;
        if (!enc.encode(src, force, packet) || !verify(packet, force, idrs)) {
            std::fprintf(stderr, "HEVC encode or parameter-set verification failed at frame %u\n", i);
            return false;
        }
        times.ms.push_back(packet.encode_ms);
        bytes += packet.annexb.size();
    }
    double seconds = (monotonic_ns()-start)/1e9;
    times.print("HEVC encode");
    std::printf("Average %.1f kbps at 60 fps, measured throughput %.1f fps\n",
                bytes*0.008*60/opt.frames, opt.frames/seconds);
    std::printf("VPS/SPS/PPS before IDR PASS (%u IDRs)\n", idrs);
    return switched;
}
}

int main(int argc, char** argv) {
    Options opt;
    if (!opt.parse(argc, argv)) {
        std::fprintf(stderr, "Usage: win_probe [--frames N] [--bitrate BPS] [--synthetic] [--tile-test]\n");
        return 2;
    }
    dr::DxgiCapture cap;
    bool desktop = cap.reinit();
    if (!desktop && (!opt.synthetic || !cap.init_headless(1920, 1080))) {
        std::fprintf(stderr, "Desktop duplication unavailable. Try --synthetic on a D3D11 GPU.\n");
        return 1;
    }
    std::printf("%s %dx%d\n", desktop ? "Active display" : "Headless synthetic", cap.width(), cap.height());
    Animation anim;
    if ((opt.synthetic || opt.tiles) && !anim.init(cap)) return 1;
    bool ok = bench(cap, anim, opt);
    if (opt.tiles && !tile_test(cap, anim, opt.frames, desktop)) return 1;
    return ok ? 0 : 1;
}
