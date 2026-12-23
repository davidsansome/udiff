#include "include/CWinImage.h"

#ifdef _WIN32
#include <initializer_list>
#include <windows.h>
#include <wincodec.h>
#include <wrl/client.h>

#pragma comment(lib, "windowscodecs.lib")
#pragma comment(lib, "ole32.lib")

using Microsoft::WRL::ComPtr;

namespace {

// Decoding runs on dispatch worker threads, which have no COM apartment of their own.
struct ComScope {
    HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    ~ComScope() { if (SUCCEEDED(hr)) CoUninitialize(); }
};

struct Opened {
    ComPtr<IWICImagingFactory> factory;
    ComPtr<IWICStream> stream;
    ComPtr<IWICBitmapDecoder> decoder;
    ComPtr<IWICBitmapFrameDecode> frame;
    UINT width = 0, height = 0;
    USHORT orientation = 1;
};

USHORT readOrientation(IWICBitmapFrameDecode *frame) {
    ComPtr<IWICMetadataQueryReader> reader;
    if (FAILED(frame->GetMetadataQueryReader(&reader))) return 1;
    // JPEG keeps EXIF inside APP1; TIFF (and HEIF/WebP) expose the IFD directly.
    for (const wchar_t *query : {L"/app1/ifd/{ushort=274}", L"/ifd/{ushort=274}"}) {
        PROPVARIANT value;
        PropVariantInit(&value);
        USHORT found = 0;
        if (SUCCEEDED(reader->GetMetadataByName(query, &value)) && value.vt == VT_UI2) found = value.uiVal;
        PropVariantClear(&value);
        if (found >= 1 && found <= 8) return found;
    }
    return 1;
}

bool open(const uint8_t *data, size_t length, Opened &o) {
    if (!data || length == 0 || length > MAXDWORD) return false;
    if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&o.factory)))) return false;
    if (FAILED(o.factory->CreateStream(&o.stream))) return false;
    if (FAILED(o.stream->InitializeFromMemory(const_cast<BYTE *>(data), static_cast<DWORD>(length)))) return false;
    if (FAILED(o.factory->CreateDecoderFromStream(o.stream.Get(), nullptr, WICDecodeMetadataCacheOnDemand, &o.decoder))) return false;
    // Icons hold several sizes; show the largest. Other containers use their first frame.
    UINT count = 0, best = 0;
    GUID format{};
    o.decoder->GetFrameCount(&count);
    o.decoder->GetContainerFormat(&format);
    if (count == 0) return false;
    if (format == GUID_ContainerFormatIco) {
        UINT64 bestArea = 0;
        for (UINT i = 0; i < count; i++) {
            ComPtr<IWICBitmapFrameDecode> f;
            UINT w = 0, h = 0;
            if (FAILED(o.decoder->GetFrame(i, &f)) || FAILED(f->GetSize(&w, &h))) continue;
            if (UINT64(w) * h > bestArea) { bestArea = UINT64(w) * h; best = i; }
        }
    }
    if (FAILED(o.decoder->GetFrame(best, &o.frame))) return false;
    if (FAILED(o.frame->GetSize(&o.width, &o.height)) || !o.width || !o.height) return false;
    o.orientation = readOrientation(o.frame.Get());
    return true;
}

WICBitmapTransformOptions transformFor(USHORT orientation) {
    // WIC applies the flip first and the rotation second.
    switch (orientation) {
    case 2: return WICBitmapTransformFlipHorizontal;
    case 3: return WICBitmapTransformRotate180;
    case 4: return WICBitmapTransformFlipVertical;
    case 5: return WICBitmapTransformOptions(WICBitmapTransformRotate270 | WICBitmapTransformFlipHorizontal);
    case 6: return WICBitmapTransformRotate90;
    case 7: return WICBitmapTransformOptions(WICBitmapTransformRotate90 | WICBitmapTransformFlipHorizontal);
    case 8: return WICBitmapTransformRotate270;
    default: return WICBitmapTransformRotate0;
    }
}

} // namespace

extern "C" int32_t udiff_wic_size(const uint8_t *data, size_t length, uint32_t *width, uint32_t *height) {
    ComScope com;
    Opened o;
    if (!open(data, length, o)) return 0;
    const bool swap = o.orientation >= 5;
    *width = swap ? o.height : o.width;
    *height = swap ? o.width : o.height;
    return 1;
}

extern "C" int32_t udiff_wic_decode(const uint8_t *data, size_t length, uint8_t *out, size_t out_length) {
    ComScope com;
    Opened o;
    if (!open(data, length, o)) return 0;
    if (out_length != size_t(o.width) * o.height * 4) return 0;

    ComPtr<IWICFormatConverter> converter;
    if (FAILED(o.factory->CreateFormatConverter(&converter))) return 0;
    if (FAILED(converter->Initialize(o.frame.Get(), GUID_WICPixelFormat32bppPRGBA, WICBitmapDitherTypeNone,
                                     nullptr, 0, WICBitmapPaletteTypeCustom))) return 0;
    ComPtr<IWICBitmapSource> source = converter;
    UINT width = o.width;
    if (o.orientation != 1) {
        // Rotating a lazily decoded source re-decodes per scanline, so cache it first.
        ComPtr<IWICBitmap> cached;
        ComPtr<IWICBitmapFlipRotator> rotator;
        if (FAILED(o.factory->CreateBitmapFromSource(converter.Get(), WICBitmapCacheOnLoad, &cached))) return 0;
        if (FAILED(o.factory->CreateBitmapFlipRotator(&rotator))) return 0;
        if (FAILED(rotator->Initialize(cached.Get(), transformFor(o.orientation)))) return 0;
        source = rotator;
        if (o.orientation >= 5) width = o.height;
    }
    return SUCCEEDED(source->CopyPixels(nullptr, width * 4, static_cast<UINT>(out_length), out)) ? 1 : 0;
}
#endif
