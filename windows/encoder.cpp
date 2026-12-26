#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#include "encoder.h"
#include <windows.h>
#include <initguid.h>
#include <d3d11.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mftransform.h>
#include <mferror.h>
#include <strmif.h>
#include <wrl/client.h>
#include <algorithm>
#include <cstdio>
#include <span>

namespace dr {
using Microsoft::WRL::ComPtr;
namespace {
// MinGW strmif.h only declares IID_ICodecAPI. The MFT attributes can also
// be extern-only depending on the version of mfuuid in the toolchain.
constexpr GUID codecIID{0x901db4c7,0x31ce,0x41a2,{0x85,0xdc,0x8f,0xa0,0xbf,0x41,0xb8,0xda}};
constexpr GUID asyncKey{0xf81a699a,0x649a,0x497d,{0x8c,0x73,0x29,0xf8,0xfe,0xd6,0xad,0x7a}};
constexpr GUID unlockKey{0xe5666d6b,0x3422,0x4eb6,{0xa4,0x21,0xda,0x7d,0xb1,0xf8,0xe2,0x07}};
constexpr GUID nameKey{0x314ffbae,0x5b41,0x4c95,{0x9c,0x19,0x4e,0x7d,0x58,0x6f,0xac,0xe3}};

// CODECAPI_* values from codecapi.h. Avoid external GUIDs and the
// __uuidof specializations missing from older MinGW codec headers.
namespace property {
constexpr GUID AVLowLatencyMode{0x9c27891a,0xed7a,0x40e1,{0x88,0xe8,0xb2,0x27,0x27,0xa0,0x24,0xee}};
constexpr GUID AVEncCommonRateControlMode{0x1c0608e9,0x370c,0x4710,{0x8a,0x58,0xcb,0x61,0x81,0xc4,0x24,0x23}};
constexpr GUID AVEncCommonMeanBitRate{0xf7222374,0x2144,0x4815,{0xb5,0x50,0xa3,0x7f,0x8e,0x12,0xee,0x52}};
constexpr GUID AVEncMPVGOPSize{0x95f31b26,0x95a4,0x41aa,{0x93,0x03,0x24,0x6a,0x7f,0xc6,0xee,0xf1}};
constexpr GUID AVEncCommonQualityVsSpeed{0x98332df8,0x03cd,0x476b,{0x89,0xfa,0x3f,0x9e,0x44,0x2d,0xec,0x9f}};
constexpr GUID AVEncMPVDefaultBPictureCount{0x8d390aac,0xdc5c,0x4200,{0xb5,0x7f,0x81,0x4d,0x04,0xba,0xba,0xb2}};
constexpr GUID AVEncVideoForceKeyFrame{0x398c1b98,0x8353,0x475a,{0x9e,0xf2,0x8f,0x26,0x5d,0x26,0x03,0x45}};
constexpr ULONG cbr = 0; // eAVEncCommonRateControlMode_CBR
}

using Bytes = std::vector<uint8_t>;
struct Headers {
    Bytes sets[3];

    // Accept both Annex-B prefix lengths. Keep the payload without its prefix.
    void scan(std::span<const uint8_t> bytes, bool& idr, bool& picture, Bytes* body) {
        size_t start = bytes.size();
        auto nal = [&](size_t end) {
            if (start >= end || end-start < 3) return;
            int type = (bytes[start] >> 1) & 63;
            picture |= type < 32;
            idr |= type == 19 || type == 20;
            if (type >= 32 && type <= 34) {
                sets[type-32].assign(bytes.data()+start, bytes.data()+end);
            } else if (body) {
                body->insert(body->end(), {0,0,0,1});
                body->insert(body->end(), bytes.data()+start, bytes.data()+end);
            }
        };
        for (size_t i = 2; i < bytes.size(); ++i) {
            if (bytes[i] != 1 || bytes[i-1] || bytes[i-2]) continue;
            nal(i >= 3 && !bytes[i-3] ? i-3 : i-2);
            start = i+1;
        }
        nal(bytes.size());
    }

    bool packet(std::span<const uint8_t> data, bool required, EncodedPacket& out) {
        bool picture = false, idr = false;
        scan(data, idr, picture, nullptr);
        if (!picture || (required && !idr)) return false;
        if (idr) {
            for (auto& set : sets) {
                if (set.empty()) return false;
                out.annexb.insert(out.annexb.end(), {0,0,0,1});
                out.annexb.insert(out.annexb.end(), set.begin(), set.end());
            }
            scan(data, idr, picture, &out.annexb);
        } else out.annexb.assign(data.begin(), data.end());
        out.is_keyframe = idr;
        return true;
    }
};

struct Activations {
    IMFActivate** list = nullptr;
    UINT32 count = 0;
    ~Activations() {
        for (UINT32 i = 0; i < count; ++i) list[i]->Release();
        CoTaskMemFree(list);
    }
};
}

#define CHECK_HR(expr) do { HRESULT result_ = (expr); if (FAILED(result_)) { \
    std::fprintf(stderr, "HEVC line %d failed (0x%08lx)\n", __LINE__, (unsigned long)result_); \
    return false; } } while (0)

struct HevcEncoder::State {
    bool com = false, mf = false;
    UINT w = 0, h = 0, fps = 0;
    uint64_t index = 0;
    unsigned inputs = 0;
    ComPtr<ID3D11Device> dev;
    ComPtr<ID3D11VideoDevice> video;
    ComPtr<ID3D11VideoContext> ctx;
    ComPtr<ID3D11VideoProcessorEnumerator> formats;
    ComPtr<ID3D11VideoProcessor> processor;
    ComPtr<IMFDXGIDeviceManager> manager;
    ComPtr<IMFActivate> activation;
    ComPtr<IMFTransform> mft;
    ComPtr<IMFMediaEventGenerator> events;
    HANDLE pollTimer = nullptr;
    ComPtr<ICodecAPI> codec;
    std::wstring name;
    Headers headers;

    void close_transform() {
        if (mft) {
            mft->ProcessMessage(MFT_MESSAGE_COMMAND_FLUSH, 0);
            mft->ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
        }
        if (activation) activation->ShutdownObject();
        codec.Reset();
        events.Reset();
        mft.Reset();
        activation.Reset();
        if (pollTimer) CloseHandle(pollTimer);
        pollTimer = nullptr;
    }

    bool gpu() {
        UINT token = 0;
        CHECK_HR(MFCreateDXGIDeviceManager(&token, &manager));
        CHECK_HR(manager->ResetDevice(dev.Get(), token));
        ComPtr<ID3D11DeviceContext> immediate;
        dev->GetImmediateContext(&immediate);
        CHECK_HR(immediate.As(&ctx));
        CHECK_HR(dev.As(&video));
        D3D11_VIDEO_PROCESSOR_CONTENT_DESC d{};
        d.InputFrameFormat = D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE;
        d.InputWidth = d.OutputWidth = w;
        d.InputHeight = d.OutputHeight = h;
        d.InputFrameRate = d.OutputFrameRate = DXGI_RATIONAL{fps,1};
        d.Usage = D3D11_VIDEO_USAGE_PLAYBACK_NORMAL;
        CHECK_HR(video->CreateVideoProcessorEnumerator(&d, &formats));
        CHECK_HR(video->CreateVideoProcessor(formats.Get(), 0, &processor));
        ctx->VideoProcessorSetStreamFrameFormat(processor.Get(), 0, d.InputFrameFormat);
        ctx->VideoProcessorSetStreamAutoProcessingMode(processor.Get(), 0, FALSE);
        D3D11_VIDEO_PROCESSOR_COLOR_SPACE color{};
        color.YCbCr_Matrix = 1; // BT.709
        ctx->VideoProcessorSetStreamColorSpace(processor.Get(), 0, &color);
        ctx->VideoProcessorSetOutputColorSpace(processor.Get(), &color);
        return true;
    }

    bool convert(ID3D11Texture2D* src, IMFSample* sample) {
        D3D11_TEXTURE2D_DESC d{};
        src->GetDesc(&d);
        ComPtr<ID3D11Device> owner;
        src->GetDevice(&owner);
        if (owner.Get() != dev.Get() || d.Width != w || d.Height != h ||
            d.Format != DXGI_FORMAT_B8G8R8A8_UNORM) return false;
        D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC in{};
        in.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
        ComPtr<ID3D11VideoProcessorInputView> input;
        CHECK_HR(video->CreateVideoProcessorInputView(src, formats.Get(), &in, &input));

        // The transform may retain its input after ProcessInput returns.
        // Give each sample its own surface, never overwrite an in-flight NV12 frame.
        ComPtr<ID3D11Texture2D> surface;
        d = {};
        d.Width = w;
        d.Height = h;
        d.MipLevels = d.ArraySize = d.SampleDesc.Count = 1;
        d.Format = DXGI_FORMAT_NV12;
        d.BindFlags = D3D11_BIND_RENDER_TARGET;
        CHECK_HR(dev->CreateTexture2D(&d, nullptr, &surface));
        D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC view{};
        view.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
        ComPtr<ID3D11VideoProcessorOutputView> output;
        CHECK_HR(video->CreateVideoProcessorOutputView(surface.Get(), formats.Get(), &view, &output));
        D3D11_VIDEO_PROCESSOR_STREAM stream{};
        stream.Enable = TRUE;
        stream.pInputSurface = input.Get();
        CHECK_HR(ctx->VideoProcessorBlt(processor.Get(), output.Get(), UINT(index), 1, &stream));

        ComPtr<IMFMediaBuffer> buffer;
        CHECK_HR(MFCreateDXGISurfaceBuffer(__uuidof(ID3D11Texture2D), surface.Get(), 0, FALSE, &buffer));
        CHECK_HR(buffer->SetCurrentLength(w*h*3/2));
        CHECK_HR(sample->AddBuffer(buffer.Get()));
        LONGLONG time = index*10000000ULL/fps;
        CHECK_HR(sample->SetSampleTime(time));
        CHECK_HR(sample->SetSampleDuration((index+1)*10000000ULL/fps-time));
        return true;
    }

    bool set(REFGUID key, ULONG value, bool boolean = false) {
        VARIANT v{};
        v.vt = boolean ? VT_BOOL : VT_UI4;
        if (boolean) v.boolVal = value ? VARIANT_TRUE : VARIANT_FALSE;
        else v.ulVal = value;
        return codec && SUCCEEDED(codec->SetValue(&key, &v));
    }

    bool media_type(IMFMediaType* type, REFGUID subtype) {
        CHECK_HR(type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video));
        CHECK_HR(type->SetGUID(MF_MT_SUBTYPE, subtype));
        CHECK_HR(MFSetAttributeSize(type, MF_MT_FRAME_SIZE, w, h));
        CHECK_HR(MFSetAttributeRatio(type, MF_MT_FRAME_RATE, fps, 1));
        CHECK_HR(MFSetAttributeRatio(type, MF_MT_PIXEL_ASPECT_RATIO, 1, 1));
        CHECK_HR(type->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive));
        return true;
    }

    void sequence_header() {
        ComPtr<IMFMediaType> type;
        UINT32 size = 0;
        if (FAILED(mft->GetOutputCurrentType(0, &type)) ||
            FAILED(type->GetBlobSize(MF_MT_MPEG_SEQUENCE_HEADER, &size)) || !size) return;
        Bytes bytes(size);
        bool idr = false, picture = false;
        if (SUCCEEDED(type->GetBlob(MF_MT_MPEG_SEQUENCE_HEADER, bytes.data(), size, nullptr)))
            headers.scan(bytes, idr, picture, nullptr);
    }

    bool configure(IMFActivate* a, UINT rate) {
        activation = a;
        CHECK_HR(a->ActivateObject(IID_PPV_ARGS(mft.GetAddressOf())));
        ComPtr<IMFAttributes> attrs;
        if (SUCCEEDED(mft->GetAttributes(&attrs))) {
            UINT32 async = 0;
            if (SUCCEEDED(attrs->GetUINT32(asyncKey, &async)) && async) {
                CHECK_HR(attrs->SetUINT32(unlockKey, TRUE));
                CHECK_HR(mft.As(&events));
                // A normal Sleep(1) can cost most of a 60 Hz frame on Windows.
                constexpr DWORD highResolution = 0x00000002;
                pollTimer = CreateWaitableTimerExW(nullptr, nullptr, highResolution,
                                                  TIMER_MODIFY_STATE | SYNCHRONIZE);
            }
            attrs->SetUINT32(MF_LOW_LATENCY, TRUE);
        }
        CHECK_HR(mft->ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, reinterpret_cast<ULONG_PTR>(manager.Get())));
        CHECK_HR(mft->QueryInterface(codecIID, reinterpret_cast<void**>(codec.GetAddressOf())));
        // Driver support varies. Request optional controls before type negotiation.
        set(property::AVLowLatencyMode, TRUE, true);
        set(property::AVEncCommonRateControlMode, property::cbr);
        set(property::AVEncCommonMeanBitRate, rate);
        set(property::AVEncMPVGOPSize, 600);
        set(property::AVEncCommonQualityVsSpeed, 10);
        set(property::AVEncMPVDefaultBPictureCount, 0);

        ComPtr<IMFMediaType> output, input;
        CHECK_HR(MFCreateMediaType(&output));
        CHECK_HR(MFCreateMediaType(&input));
        if (!media_type(output.Get(), MFVideoFormat_HEVC) || !media_type(input.Get(), MFVideoFormat_NV12))
            return false;
        CHECK_HR(output->SetUINT32(MF_MT_AVG_BITRATE, rate));
        CHECK_HR(output->SetUINT32(MF_MT_MPEG2_PROFILE, 1)); // HEVC Main
        CHECK_HR(mft->SetOutputType(0, output.Get(), 0));
        CHECK_HR(mft->SetInputType(0, input.Get(), 0));
        CHECK_HR(mft->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0));
        CHECK_HR(mft->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0));
        WCHAR* label = nullptr;
        UINT32 len = 0;
        if (SUCCEEDED(a->GetAllocatedString(nameKey, &label, &len))) {
            name.assign(label, len);
            CoTaskMemFree(label);
        }
        sequence_header();
        return true;
    }

    bool find_encoder(UINT rate) {
        MFT_REGISTER_TYPE_INFO out{MFMediaType_Video, MFVideoFormat_HEVC};
        for (UINT32 flags : {UINT32(MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER),
                             UINT32(MFT_ENUM_FLAG_ALL)}) {
            Activations a;
            if (FAILED(MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER, flags, nullptr, &out, &a.list, &a.count)))
                continue;
            for (UINT32 i = 0; i < a.count; ++i) {
                if (configure(a.list[i], rate)) return true;
                close_transform();
            }
        }
        return false;
    }

    // One submitted picture at a time. NeedInput can be signalled several
    // times before HaveOutput, so preserve every outstanding input request.
    bool wait_for(MediaEventType wanted) {
        if (!events) return true;
        const auto deadline = monotonic_ns()+2000000000ULL;
        while (monotonic_ns() < deadline) {
            if (wanted == METransformNeedInput && inputs) {
                --inputs;
                return true;
            }
            ComPtr<IMFMediaEvent> e;
            HRESULT hr = events->GetEvent(MF_EVENT_FLAG_NO_WAIT, &e);
            if (hr == MF_E_NO_EVENTS_AVAILABLE) {
                LARGE_INTEGER due{};
                due.QuadPart = -5000; // relative 0.5 ms
                if (pollTimer && SetWaitableTimer(pollTimer, &due, 0, nullptr, nullptr, FALSE))
                    WaitForSingleObject(pollTimer, 10);
                else Sleep(1);
                continue;
            }
            CHECK_HR(hr);
            HRESULT status;
            MediaEventType type;
            CHECK_HR(e->GetStatus(&status));
            CHECK_HR(status);
            CHECK_HR(e->GetType(&type));
            if (type == METransformNeedInput) ++inputs;
            else if (type == METransformHaveOutput) return wanted == type;
            else if (type == MEError) return false;
        }
        std::fprintf(stderr, "Timed out waiting for MFT event %u\n", unsigned(wanted));
        return false;
    }

    bool receive(bool required, EncodedPacket& out) {
        for (int attempt = 0; attempt < 3; ++attempt) {
            if (!wait_for(METransformHaveOutput)) return false;
            MFT_OUTPUT_STREAM_INFO info{};
            CHECK_HR(mft->GetOutputStreamInfo(0, &info));
            MFT_OUTPUT_DATA_BUFFER b{};
            ComPtr<IMFSample> sample;
            if (!(info.dwFlags & (MFT_OUTPUT_STREAM_PROVIDES_SAMPLES | MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES))) {
                ComPtr<IMFMediaBuffer> storage;
                CHECK_HR(MFCreateSample(&sample));
                CHECK_HR(MFCreateAlignedMemoryBuffer(info.cbSize ? info.cbSize : w*h*2,
                            info.cbAlignment ? info.cbAlignment-1 : 0, &storage));
                CHECK_HR(sample->AddBuffer(storage.Get()));
                b.pSample = sample.Get();
            }
            DWORD status = 0;
            HRESULT hr = mft->ProcessOutput(0, 1, &b, &status);
            if (b.pEvents) b.pEvents->Release();
            if (b.pSample != sample.Get()) sample.Attach(b.pSample);
            if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
                ComPtr<IMFMediaType> type;
                CHECK_HR(mft->GetOutputAvailableType(0, 0, &type));
                CHECK_HR(mft->SetOutputType(0, type.Get(), 0));
                sequence_header();
                continue;
            }
            CHECK_HR(hr);
            if (!sample) return false;
            if (required || headers.sets[0].empty()) sequence_header();
            ComPtr<IMFMediaBuffer> encoded;
            CHECK_HR(sample->ConvertToContiguousBuffer(&encoded));
            BYTE* data = nullptr;
            DWORD len = 0;
            CHECK_HR(encoded->Lock(&data, nullptr, &len));
            bool ok = headers.packet({data, len}, required, out);
            encoded->Unlock();
            if (!ok) std::fprintf(stderr, "Invalid HEVC access unit or missing required IDR/headers\n");
            return ok;
        }
        return false;
    }

    bool submit(ID3D11Texture2D* src, bool force, EncodedPacket& out) {
        ComPtr<IMFSample> sample;
        CHECK_HR(MFCreateSample(&sample));
        if (!convert(src, sample.Get()) || !wait_for(METransformNeedInput)) return false;
        if (force && !set(property::AVEncVideoForceKeyFrame, 1))
            set(property::AVEncVideoForceKeyFrame, TRUE, true);
        CHECK_HR(mft->ProcessInput(0, sample.Get(), 0));
        ++index;
        return receive(force || index == 1, out);
    }
};
#undef CHECK_HR

HevcEncoder::HevcEncoder() = default;
HevcEncoder::~HevcEncoder() { shutdown(); }

bool HevcEncoder::init(ID3D11Device* dev, int width, int height, uint32_t rate, int fps) {
    shutdown();
    if (!dev || width <= 0 || height <= 0 || ((width|height)&1) || !rate || fps <= 0) return false;
    HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (FAILED(hr) && hr != RPC_E_CHANGED_MODE) return false;
    s = std::make_unique<State>();
    s->com = SUCCEEDED(hr);
    s->mf = SUCCEEDED(MFStartup(MF_VERSION));
    s->dev = dev;
    s->w = width;
    s->h = height;
    s->fps = fps;
    if (s->mf && s->gpu() && s->find_encoder(rate)) return true;
    shutdown();
    return false;
}

bool HevcEncoder::encode(ID3D11Texture2D* src, bool force, EncodedPacket& out) {
    out.annexb.clear();
    out.is_keyframe = false;
    out.encode_ms = 0;
    if (!s || !src) return false;
    auto start = monotonic_ns();
    if (!s->submit(src, force, out)) {
        out.annexb.clear();
        shutdown(); // Never associate a delayed result with a later capture.
        return false;
    }
    out.encode_ms = (monotonic_ns()-start)/1e6;
    return true;
}

bool HevcEncoder::set_bitrate(uint32_t rate) {
    return s && rate && s->set(property::AVEncCommonMeanBitRate, rate);
}

uint32_t HevcEncoder::bitrate() const {
    VARIANT v{};
    if (!s || FAILED(s->codec->GetValue(&property::AVEncCommonMeanBitRate, &v))) return 0;
    uint32_t result = v.vt == VT_UI4 ? v.ulVal : 0;
    VariantClear(&v);
    return result;
}

std::wstring HevcEncoder::friendly_name() const { return s ? s->name : L""; }

void HevcEncoder::shutdown() {
    if (!s) return;
    s->close_transform();
    bool mf = s->mf, com = s->com;
    s.reset();
    if (mf) MFShutdown();
    if (com) CoUninitialize();
}
}
