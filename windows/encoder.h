#pragma once
#include "dr_win_common.h"
#include <memory>

struct ID3D11Device;
struct ID3D11Texture2D;

namespace dr {
// Use init, encode, bitrate changes and shutdown on the same thread.
class HevcEncoder {
public:
    HevcEncoder();
    ~HevcEncoder();
    bool init(ID3D11Device* dev, int width, int height,
              uint32_t bitrate_bps = 20000000, int fps = 60);
    bool encode(ID3D11Texture2D* bgra_tex, bool force_idr, EncodedPacket& out);
    bool set_bitrate(uint32_t bitrate_bps);
    uint32_t bitrate() const;
    std::wstring friendly_name() const;
    void shutdown();
private:
    struct State;
    std::unique_ptr<State> s;
};
}
