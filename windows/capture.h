#pragma once
#include "dr_win_common.h"
#include <memory>

struct ID3D11Device;
struct ID3D11DeviceContext;
struct ID3D11Texture2D;

namespace dr {
class DxgiCapture {
public:
    DxgiCapture();
    ~DxgiCapture();
    bool reinit(const std::wstring& device_name = L"");
    // A successful recovery can change device or dimensions. Recheck before encoding.
    bool acquire(CapturedFrame& out, uint32_t timeout_ms, bool force_full);
    ID3D11Device* device() const;
    ID3D11DeviceContext* context() const;
    int width() const;
    int height() const;

    // Probe support, including machines without an attached output.
    bool init_headless(int width, int height);
    bool read_tile(ID3D11Texture2D* source, FrameRect rect, CapturedFrame& out);
private:
    struct State;
    std::unique_ptr<State> s;
};
}
