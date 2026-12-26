#ifndef NOMINMAX
#define NOMINMAX
#endif
#include "capture.h"
#include <d3d11_4.h>
#include <dxgi1_2.h>
#include <wrl/client.h>
#include <algorithm>
#include <cstdio>
#include <cstring>
#include <cwctype>

namespace dr {
using Microsoft::WRL::ComPtr;

uint64_t monotonic_ns() {
    static const uint64_t freq = [] {
        LARGE_INTEGER f;
        QueryPerformanceFrequency(&f);
        return f.QuadPart;
    }();
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    const uint64_t ticks = now.QuadPart;
    return ticks / freq * 1000000000ULL + ticks % freq * 1000000000ULL / freq;
}

struct DxgiCapture::State {
    ComPtr<ID3D11Device> dev;
    ComPtr<ID3D11DeviceContext> ctx;
    ComPtr<IDXGIOutputDuplication> dup;
    ComPtr<ID3D11Texture2D> full, staging;
    std::wstring requested;
    LUID luid{};
    int w = 0, h = 0;
    bool refresh = true;
    std::vector<RECT> rects;
    std::vector<DXGI_OUTDUPL_MOVE_RECT> moves;

    bool open(IDXGIAdapter1* adapter) {
        DXGI_ADAPTER_DESC1 desc{};
        if (adapter && FAILED(adapter->GetDesc1(&desc))) return false;
        if (dev && adapter && desc.AdapterLuid.LowPart == luid.LowPart &&
            desc.AdapterLuid.HighPart == luid.HighPart && SUCCEEDED(dev->GetDeviceRemovedReason()))
            return true;

        ComPtr<ID3D11Device> d;
        ComPtr<ID3D11DeviceContext> c;
        ComPtr<ID3D11Multithread> lock;
        if (FAILED(D3D11CreateDevice(adapter, adapter ? D3D_DRIVER_TYPE_UNKNOWN : D3D_DRIVER_TYPE_HARDWARE,
                nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT,
                nullptr, 0, D3D11_SDK_VERSION, &d, nullptr, &c)) ||
            FAILED(c.As(&lock))) return false;
        lock->SetMultithreadProtected(TRUE);
        dev = d;
        ctx = c;
        luid = desc.AdapterLuid;
        return true;
    }

    FrameRect damage(UINT bytes) {
        if (!bytes) return {};
        LONG left = w, top = h, right = 0, bottom = 0;
        auto include = [&](RECT r) {
            r.left = std::max(0L, r.left);
            r.top = std::max(0L, r.top);
            r.right = std::min<LONG>(w, r.right);
            r.bottom = std::min<LONG>(h, r.bottom);
            if (r.left >= r.right || r.top >= r.bottom) return;
            left = std::min(left, r.left);
            top = std::min(top, r.top);
            right = std::max(right, r.right);
            bottom = std::max(bottom, r.bottom);
        };
        UINT n = 0;
        moves.resize(bytes / sizeof(moves[0]) + 1);
        rects.resize(bytes / sizeof(RECT) + 1);
        // Only move destinations are writes. Exposed source pixels are reported as dirty.
        if (FAILED(dup->GetFrameMoveRects(bytes, moves.data(), &n))) return {};
        for (size_t i = 0; i < n / sizeof(moves[0]); ++i) include(moves[i].DestinationRect);
        if (FAILED(dup->GetFrameDirtyRects(bytes, rects.data(), &n))) return {};
        for (size_t i = 0; i < n / sizeof(RECT); ++i) include(rects[i]);
        if (right <= left || bottom <= top) return {};
        return {int(left), int(top), int(right-left), int(bottom-top)};
    }
};

DxgiCapture::DxgiCapture() : s(std::make_unique<State>()) {}
DxgiCapture::~DxgiCapture() = default;
ID3D11Device* DxgiCapture::device() const { return s->dev.Get(); }
ID3D11DeviceContext* DxgiCapture::context() const { return s->ctx.Get(); }
int DxgiCapture::width() const { return s->w; }
int DxgiCapture::height() const { return s->h; }

bool DxgiCapture::init_headless(int w, int h) {
    s = std::make_unique<State>();
    s->w = w;
    s->h = h;
    return w > 0 && h > 0 && s->open(nullptr);
}

static void attach_input_desktop() {
    HDESK desk = OpenInputDesktop(0, FALSE, GENERIC_ALL);
    if (!desk) desk = OpenInputDesktop(0, FALSE, DESKTOP_READOBJECTS | DESKTOP_SWITCHDESKTOP);
    if (desk) {
        if (!SetThreadDesktop(desk)) {
            std::fprintf(stderr, "DxgiCapture: SetThreadDesktop failed err=%lu\n", GetLastError());
        }
        CloseDesktop(desk);
    } else {
        std::fprintf(stderr, "DxgiCapture: OpenInputDesktop failed err=%lu\n", GetLastError());
    }
}

bool DxgiCapture::reinit(const std::wstring& name) {
    attach_input_desktop();
    s->requested = name;
    s->dup.Reset();
    s->full.Reset();
    s->staging.Reset();
    s->refresh = true;
    ComPtr<IDXGIFactory1> factory;
    if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(factory.GetAddressOf())))) return false;
    struct Choice {
        int rank;
        ComPtr<IDXGIAdapter1> adapter;
        ComPtr<IDXGIOutput1> output;
    };
    std::vector<Choice> choices;
    for (UINT i = 0;; ++i) {
        ComPtr<IDXGIAdapter1> adapter;
        if (FAILED(factory->EnumAdapters1(i, &adapter))) break;
        DXGI_ADAPTER_DESC1 ad{};
        adapter->GetDesc1(&ad);
        for (UINT j = 0;; ++j) {
            ComPtr<IDXGIOutput> output;
            ComPtr<IDXGIOutput1> output1;
            if (FAILED(adapter->EnumOutputs(j, &output))) break;
            DXGI_OUTPUT_DESC od{};
            if (FAILED(output->GetDesc(&od)) || !od.AttachedToDesktop || FAILED(output.As(&output1)) ||
                (!name.empty() && _wcsicmp(name.c_str(), od.DeviceName))) continue;
            std::wstring label = ad.Description;
            for (DWORD k = 0;; ++k) {
                DISPLAY_DEVICEW dd{};
                dd.cb = sizeof(dd);
                if (!EnumDisplayDevicesW(nullptr, k, &dd, 0)) break;
                if (!_wcsicmp(dd.DeviceName, od.DeviceName)) {
                    label += dd.DeviceString;
                    label += dd.DeviceID;
                    break;
                }
            }
            DISPLAY_DEVICEW monitor{};
            monitor.cb = sizeof(monitor);
            if (EnumDisplayDevicesW(od.DeviceName, 0, &monitor, 0)) {
                label += monitor.DeviceString;
                label += monitor.DeviceID;
            }
            for (auto& ch : label) ch = std::towlower(ch);
            bool vdd = label.find(L"virtual") != label.npos || label.find(L"mttvdd") != label.npos;
            bool primary = !od.DesktopCoordinates.left && !od.DesktopCoordinates.top;
            choices.push_back({2 * primary + vdd, adapter, output1});
        }
    }
    std::stable_sort(choices.begin(), choices.end(), [](auto& a, auto& b) { return a.rank > b.rank; });
    for (auto& c : choices) {
        if (!s->open(c.adapter.Get())) {
            std::fprintf(stderr, "DxgiCapture: D3D11CreateDevice failed\n");
            continue;
        }
        HRESULT hr = c.output->DuplicateOutput(device(), &s->dup);
        if (FAILED(hr)) {
            DXGI_OUTPUT_DESC od{};
            c.output->GetDesc(&od);
            std::fprintf(stderr, "DxgiCapture: DuplicateOutput failed hr=0x%08lx on %ls (rank=%d)\n",
                         static_cast<unsigned long>(hr), od.DeviceName, c.rank);
            continue;
        }
        DXGI_OUTDUPL_DESC desc{};
        s->dup->GetDesc(&desc);
        s->w = desc.ModeDesc.Width;
        s->h = desc.ModeDesc.Height;
        DXGI_OUTPUT_DESC od{};
        c.output->GetDesc(&od);
        std::fprintf(stderr, "DxgiCapture: active %ls %dx%d (rank=%d)\n", od.DeviceName, s->w, s->h, c.rank);
        std::fflush(stderr);
        return true;
    }
    std::fprintf(stderr, "DxgiCapture: no usable DXGI output (candidates=%zu)\n", choices.size());
    std::fflush(stderr);
    return false;
}

static D3D11_TEXTURE2D_DESC texture_desc(UINT w, UINT h, bool staging) {
    D3D11_TEXTURE2D_DESC d{};
    d.Width = w;
    d.Height = h;
    d.MipLevels = d.ArraySize = d.SampleDesc.Count = 1;
    d.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
    d.Usage = staging ? D3D11_USAGE_STAGING : D3D11_USAGE_DEFAULT;
    d.BindFlags = staging ? 0 : D3D11_BIND_RENDER_TARGET | D3D11_BIND_SHADER_RESOURCE;
    d.CPUAccessFlags = staging ? D3D11_CPU_ACCESS_READ : 0;
    return d;
}

bool DxgiCapture::read_tile(ID3D11Texture2D* src, FrameRect r, CapturedFrame& out) {
    if (!src || !device() || r.x < 0 || r.y < 0 || r.w <= 0 || r.h <= 0 ||
        r.x > width()-r.w || r.y > height()-r.h) return false;
    auto start = monotonic_ns();
    D3D11_TEXTURE2D_DESC d{};
    if (s->staging) s->staging->GetDesc(&d);
    if (d.Width < UINT(r.w) || d.Height < UINT(r.h)) {
        d = texture_desc(std::max(d.Width, UINT(r.w)), std::max(d.Height, UINT(r.h)), true);
        if (FAILED(device()->CreateTexture2D(&d, nullptr, &s->staging))) return false;
    }
    D3D11_BOX box{UINT(r.x), UINT(r.y), 0, UINT(r.x+r.w), UINT(r.y+r.h), 1};
    context()->CopySubresourceRegion(s->staging.Get(), 0, 0, 0, 0, src, 0, &box);
    size_t stride = size_t(r.w)*4;
    out.bgra_tile.resize(stride*r.h);
    D3D11_MAPPED_SUBRESOURCE mapped{};
    if (FAILED(context()->Map(s->staging.Get(), 0, D3D11_MAP_READ, 0, &mapped))) return false;
    for (int y = 0; y < r.h; ++y)
        std::memcpy(out.bgra_tile.data()+y*stride,
                    static_cast<const uint8_t*>(mapped.pData)+y*mapped.RowPitch, stride);
    context()->Unmap(s->staging.Get(), 0);
    out.readback_ms = (monotonic_ns()-start)/1e6;
    out.width = width();
    out.height = height();
    out.dirty = r;
    out.is_sparse = true;
    out.d3d11_texture = nullptr;
    return true;
}

bool DxgiCapture::acquire(CapturedFrame& out, uint32_t timeout_ms, bool force_full) {
    if (!s->dup && !reinit(s->requested)) return false;
    auto start = monotonic_ns();
    DXGI_OUTDUPL_FRAME_INFO info{};
    ComPtr<IDXGIResource> resource;
    HRESULT hr = s->dup->AcquireNextFrame(timeout_ms, &info, &resource);
    if (hr == DXGI_ERROR_WAIT_TIMEOUT) {
        if (force_full && s->full) {
            out.capture_ns = monotonic_ns();
            out.acquire_ms = (out.capture_ns - start) / 1e6;
            out.width = width();
            out.height = height();
            out.is_sparse = false;
            out.bgra_tile.clear();
            out.dirty = {};
            out.readback_ms = 0;
            out.d3d11_texture = s->full.Get();
            return true;
        }
        return false;
    }
    if (FAILED(hr)) {
        if (hr == DXGI_ERROR_ACCESS_LOST) reinit(s->requested);
        else s->dup.Reset();
        return false;
    }
    struct Frame {
        State& state;
        bool resized = false;
        ~Frame() {
            if (FAILED(state.dup->ReleaseFrame()) || resized) state.dup.Reset();
        }
    } release{*s};
    out.capture_ns = monotonic_ns();
    out.acquire_ms = (out.capture_ns-start)/1e6;
    out.bgra_tile.clear();
    out.dirty = {};
    out.readback_ms = 0;
    out.d3d11_texture = nullptr;
    out.is_sparse = false;
    ComPtr<ID3D11Texture2D> src;
    if (FAILED(resource.As(&src))) { s->refresh = true; return false; }
    D3D11_TEXTURE2D_DESC d;
    src->GetDesc(&d);
    if (int(d.Width) != width() || int(d.Height) != height()) {
        // Deliver the new size now and reopen duplication after ReleaseFrame.
        release.resized = true;
        s->refresh = true;
        s->w = d.Width;
        s->h = d.Height;
        s->full.Reset();
        s->staging.Reset();
    }
    out.width = width();
    out.height = height();
    if (!force_full && !s->refresh) {
        auto r = s->damage(info.TotalMetadataBufferSize);
        if (r.w && int64_t(r.w)*r.h <= int64_t(width())*height()/16 &&
            read_tile(src.Get(), r, out)) return true;
    }
    out.bgra_tile.clear();
    s->refresh = true;
    if (!s->full) {
        d = texture_desc(width(), height(), false);
        if (FAILED(device()->CreateTexture2D(&d, nullptr, &s->full))) return false;
    }
    context()->CopyResource(s->full.Get(), src.Get());
    out.d3d11_texture = s->full.Get();
    s->refresh = false;
    return true;
}
}
