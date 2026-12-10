#include "media.hpp"

#include <windows.h>
#include <objidl.h>
#include <algorithm>
namespace Gdiplus {
    using std::min;
    using std::max;
}
#include <gdiplus.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mferror.h>

#include <chrono>
#include <cmath>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <fstream>

#ifndef AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM
#define AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM 0x80000000
#endif
#ifndef AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY
#define AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY 0x08000000
#endif

namespace cq {

namespace fs = std::filesystem;

GdiPlusSession::GdiPlusSession() {
    Gdiplus::GdiplusStartupInput input;
    ULONG_PTR tok = 0;
    if (Gdiplus::GdiplusStartup(&tok, &input, nullptr) == Gdiplus::Ok) {
        token_ = static_cast<uintptr_t>(tok);
    }
}

GdiPlusSession::~GdiPlusSession() {
    if (token_ != 0) {
        Gdiplus::GdiplusShutdown(static_cast<ULONG_PTR>(token_));
        token_ = 0;
    }
}

static bool get_png_encoder_clsid(CLSID* out_clsid) {
    UINT num = 0;
    UINT size = 0;
    Gdiplus::GetImageEncodersSize(&num, &size);
    if (size == 0) return false;

    std::vector<uint8_t> buf(size);
    auto* info = reinterpret_cast<Gdiplus::ImageCodecInfo*>(buf.data());
    if (Gdiplus::GetImageEncoders(num, size, info) != Gdiplus::Ok) return false;

    for (UINT i = 0; i < num; ++i) {
        if (info[i].MimeType && std::wcscmp(info[i].MimeType, L"image/png") == 0) {
            *out_clsid = info[i].Clsid;
            return true;
        }
    }
    return false;
}

static bool save_hbitmap_to_png_file(HBITMAP hbmp, const std::string& png_path_utf8) {
    if (!hbmp) return false;
    fs::path p = u8path_safe(png_path_utf8);
    std::error_code ec;
    if (p.has_parent_path()) fs::create_directories(p.parent_path(), ec);

    CLSID png_clsid{};
    if (!get_png_encoder_clsid(&png_clsid)) return false;

    Gdiplus::Bitmap bmp(hbmp, nullptr);
    return bmp.Save(p.wstring().c_str(), &png_clsid, nullptr) == Gdiplus::Ok;
}

static void copy_hbitmap_to_clipboard(HBITMAP hbmp, int w, int h) {
    if (!hbmp || w <= 0 || h <= 0) return;
    HDC hdc_screen = GetDC(nullptr);
    HDC hdc_src = CreateCompatibleDC(hdc_screen);
    HDC hdc_dst = CreateCompatibleDC(hdc_screen);
    HBITMAP hcopy = CreateCompatibleBitmap(hdc_screen, w, h);
    if (hcopy) {
        HGDIOBJ old_s = SelectObject(hdc_src, hbmp);
        HGDIOBJ old_d = SelectObject(hdc_dst, hcopy);
        BitBlt(hdc_dst, 0, 0, w, h, hdc_src, 0, 0, SRCCOPY);
        SelectObject(hdc_src, old_s);
        SelectObject(hdc_dst, old_d);

        if (OpenClipboard(nullptr)) {
            EmptyClipboard();
            if (!SetClipboardData(CF_BITMAP, hcopy)) {
                DeleteObject(hcopy);
            }
            CloseClipboard();
        } else {
            DeleteObject(hcopy);
        }
    }
    DeleteDC(hdc_src);
    DeleteDC(hdc_dst);
    ReleaseDC(nullptr, hdc_screen);
}

bool save_bgra_to_png(const std::string& png_path_utf8, const uint8_t* bgra_top_down, int width, int height, int stride_bytes) {
    if (!bgra_top_down || width <= 0 || height <= 0) return false;
    GdiPlusSession gdip;
    if (!gdip.ok()) return false;

    fs::path p = u8path_safe(png_path_utf8);
    std::error_code ec;
    if (p.has_parent_path()) fs::create_directories(p.parent_path(), ec);

    CLSID png_clsid{};
    if (!get_png_encoder_clsid(&png_clsid)) return false;

    Gdiplus::Bitmap bmp(width, height, stride_bytes, PixelFormat32bppARGB, const_cast<BYTE*>(bgra_top_down));
    return bmp.Save(p.wstring().c_str(), &png_clsid, nullptr) == Gdiplus::Ok;
}

static RECT active_monitor_rect() {
    POINT pt{};
    GetCursorPos(&pt);
    HMONITOR hmon = MonitorFromPoint(pt, MONITOR_DEFAULTTOPRIMARY);
    MONITORINFO mi{};
    mi.cbSize = sizeof(mi);
    if (hmon && GetMonitorInfoW(hmon, &mi)) {
        return mi.rcMonitor;
    }
    RECT r{0, 0, GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN)};
    return r;
}

bool capture_silent_fullscreen_png(const std::string& png_path_utf8, bool copy_to_clipboard) {
    GdiPlusSession gdip;
    if (!gdip.ok()) return false;

    RECT mon = active_monitor_rect();
    int w = mon.right - mon.left;
    int h = mon.bottom - mon.top;
    if (w <= 0 || h <= 0) return false;

    HDC hdc_screen = GetDC(nullptr);
    if (!hdc_screen) return false;
    HDC hdc_mem = CreateCompatibleDC(hdc_screen);
    HBITMAP hbmp = CreateCompatibleBitmap(hdc_screen, w, h);
    if (!hbmp) {
        DeleteDC(hdc_mem);
        ReleaseDC(nullptr, hdc_screen);
        return false;
    }

    HGDIOBJ old = SelectObject(hdc_mem, hbmp);
    BitBlt(hdc_mem, 0, 0, w, h, hdc_screen, mon.left, mon.top, SRCCOPY | CAPTUREBLT);
    SelectObject(hdc_mem, old);

    bool ok = save_hbitmap_to_png_file(hbmp, png_path_utf8);
    if (ok && copy_to_clipboard) {
        copy_hbitmap_to_clipboard(hbmp, w, h);
    }

    DeleteObject(hbmp);
    DeleteDC(hdc_mem);
    ReleaseDC(nullptr, hdc_screen);
    return ok;
}

namespace {

struct RegionOverlayState {
    int vx = 0;
    int vy = 0;
    int vw = 0;
    int vh = 0;
    HBITMAP full_bmp = nullptr;
    HBITMAP dim_bmp = nullptr;
    bool dragging = false;
    bool accepted = false;
    bool finished = false;
    POINT start_pt{};
    POINT cur_pt{};
    RECT selected_rect{};
};

static HBITMAP create_dimmed_copy(HDC hdc_ref, HBITMAP src_bmp, int w, int h) {
    BITMAPINFO bmi{};
    bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bmi.bmiHeader.biWidth = w;
    bmi.bmiHeader.biHeight = -h; // top-down
    bmi.bmiHeader.biPlanes = 1;
    bmi.bmiHeader.biBitCount = 32;
    bmi.bmiHeader.biCompression = BI_RGB;

    void* bits = nullptr;
    HBITMAP hdim = CreateDIBSection(hdc_ref, &bmi, DIB_RGB_COLORS, &bits, nullptr, 0);
    if (!hdim || !bits) return nullptr;

    HDC hdc_s = CreateCompatibleDC(hdc_ref);
    HDC hdc_d = CreateCompatibleDC(hdc_ref);
    HGDIOBJ os = SelectObject(hdc_s, src_bmp);
    HGDIOBJ od = SelectObject(hdc_d, hdim);
    BitBlt(hdc_d, 0, 0, w, h, hdc_s, 0, 0, SRCCOPY);
    GdiFlush();

    uint8_t* px = static_cast<uint8_t*>(bits);
    size_t total = static_cast<size_t>(w) * static_cast<size_t>(h);
    for (size_t i = 0; i < total; ++i) {
        px[i * 4 + 0] = static_cast<uint8_t>((px[i * 4 + 0] * 135) >> 8);
        px[i * 4 + 1] = static_cast<uint8_t>((px[i * 4 + 1] * 135) >> 8);
        px[i * 4 + 2] = static_cast<uint8_t>((px[i * 4 + 2] * 135) >> 8);
    }

    SelectObject(hdc_s, os);
    SelectObject(hdc_d, od);
    DeleteDC(hdc_s);
    DeleteDC(hdc_d);
    return hdim;
}

static RECT normalized_rect(POINT a, POINT b) {
    RECT r;
    r.left = std::min(a.x, b.x);
    r.top = std::min(a.y, b.y);
    r.right = std::max(a.x, b.x);
    r.bottom = std::max(a.y, b.y);
    return r;
}

static LRESULT CALLBACK region_overlay_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    auto* st = reinterpret_cast<RegionOverlayState*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    switch (msg) {
        case WM_NCCREATE: {
            auto* cs = reinterpret_cast<CREATESTRUCTW*>(lp);
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(cs->lpCreateParams));
            return TRUE;
        }
        case WM_SETCURSOR:
            SetCursor(LoadCursorW(nullptr, IDC_CROSS));
            return TRUE;
        case WM_KEYDOWN:
            if (wp == VK_ESCAPE && st) {
                st->accepted = false;
                st->finished = true;
                DestroyWindow(hwnd);
                return 0;
            }
            break;
        case WM_RBUTTONDOWN:
            if (st) {
                st->accepted = false;
                st->finished = true;
                DestroyWindow(hwnd);
                return 0;
            }
            break;
        case WM_LBUTTONDOWN:
            if (st) {
                st->dragging = true;
                st->start_pt.x = static_cast<short>(LOWORD(lp));
                st->start_pt.y = static_cast<short>(HIWORD(lp));
                st->cur_pt = st->start_pt;
                SetCapture(hwnd);
                InvalidateRect(hwnd, nullptr, FALSE);
                return 0;
            }
            break;
        case WM_MOUSEMOVE:
            if (st && st->dragging) {
                st->cur_pt.x = static_cast<short>(LOWORD(lp));
                st->cur_pt.y = static_cast<short>(HIWORD(lp));
                InvalidateRect(hwnd, nullptr, FALSE);
                return 0;
            }
            break;
        case WM_LBUTTONUP:
            if (st && st->dragging) {
                ReleaseCapture();
                st->dragging = false;
                st->cur_pt.x = static_cast<short>(LOWORD(lp));
                st->cur_pt.y = static_cast<short>(HIWORD(lp));
                RECT r = normalized_rect(st->start_pt, st->cur_pt);
                if ((r.right - r.left) >= 6 && (r.bottom - r.top) >= 6) {
                    st->selected_rect = r;
                    st->accepted = true;
                }
                st->finished = true;
                DestroyWindow(hwnd);
                return 0;
            }
            break;
        case WM_ERASEBKGND:
            return 1;
        case WM_PAINT: {
            PAINTSTRUCT ps{};
            HDC hdc = BeginPaint(hwnd, &ps);
            if (st) {
                HDC hdc_buf = CreateCompatibleDC(hdc);
                HBITMAP hback = CreateCompatibleBitmap(hdc, st->vw, st->vh);
                HGDIOBJ ob = SelectObject(hdc_buf, hback);

                HDC hdc_src = CreateCompatibleDC(hdc);
                HGDIOBJ os = SelectObject(hdc_src, st->dim_bmp ? st->dim_bmp : st->full_bmp);
                BitBlt(hdc_buf, 0, 0, st->vw, st->vh, hdc_src, 0, 0, SRCCOPY);

                if (st->dragging) {
                    RECT r = normalized_rect(st->start_pt, st->cur_pt);
                    int rw = r.right - r.left;
                    int rh = r.bottom - r.top;
                    if (rw > 0 && rh > 0) {
                        SelectObject(hdc_src, st->full_bmp);
                        BitBlt(hdc_buf, r.left, r.top, rw, rh, hdc_src, r.left, r.top, SRCCOPY);

                        HPEN pen = CreatePen(PS_SOLID, 2, RGB(56, 132, 255));
                        HGDIOBJ open_obj = SelectObject(hdc_buf, pen);
                        HGDIOBJ obrush = SelectObject(hdc_buf, GetStockObject(NULL_BRUSH));
                        Rectangle(hdc_buf, r.left, r.top, r.right, r.bottom);
                        SelectObject(hdc_buf, obrush);
                        SelectObject(hdc_buf, open_obj);
                        DeleteObject(pen);

                        wchar_t dim_txt[64];
                        std::swprintf(dim_txt, 64, L" %d × %d  (松开完成 · Esc取消) ", rw, rh);
                        SetBkMode(hdc_buf, OPAQUE);
                        SetBkColor(hdc_buf, RGB(28, 32, 42));
                        SetTextColor(hdc_buf, RGB(255, 255, 255));
                        int ty = r.top >= 28 ? (r.top - 24) : (r.bottom + 4);
                        TextOutW(hdc_buf, r.left, ty, dim_txt, static_cast<int>(std::wcslen(dim_txt)));
                    }
                } else {
                    const wchar_t* tip = L" 拖动鼠标框选截图区域 · 右键或按 Esc 取消 ";
                    SetBkMode(hdc_buf, OPAQUE);
                    SetBkColor(hdc_buf, RGB(28, 32, 42));
                    SetTextColor(hdc_buf, RGB(255, 255, 255));
                    TextOutW(hdc_buf, 24, 24, tip, static_cast<int>(std::wcslen(tip)));
                }

                SelectObject(hdc_src, os);
                DeleteDC(hdc_src);

                BitBlt(hdc, 0, 0, st->vw, st->vh, hdc_buf, 0, 0, SRCCOPY);
                SelectObject(hdc_buf, ob);
                DeleteObject(hback);
                DeleteDC(hdc_buf);
            }
            EndPaint(hwnd, &ps);
            return 0;
        }
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

} // namespace

bool capture_interactive_region_png(const std::string& png_path_utf8, bool copy_to_clipboard) {
    GdiPlusSession gdip;
    if (!gdip.ok()) return false;

    RegionOverlayState st{};
    st.vx = GetSystemMetrics(SM_XVIRTUALSCREEN);
    st.vy = GetSystemMetrics(SM_YVIRTUALSCREEN);
    st.vw = GetSystemMetrics(SM_CXVIRTUALSCREEN);
    st.vh = GetSystemMetrics(SM_CYVIRTUALSCREEN);
    if (st.vw <= 0 || st.vh <= 0) return false;

    HDC hdc_screen = GetDC(nullptr);
    if (!hdc_screen) return false;
    HDC hdc_mem = CreateCompatibleDC(hdc_screen);
    st.full_bmp = CreateCompatibleBitmap(hdc_screen, st.vw, st.vh);
    if (!st.full_bmp) {
        DeleteDC(hdc_mem);
        ReleaseDC(nullptr, hdc_screen);
        return false;
    }
    HGDIOBJ old = SelectObject(hdc_mem, st.full_bmp);
    BitBlt(hdc_mem, 0, 0, st.vw, st.vh, hdc_screen, st.vx, st.vy, SRCCOPY | CAPTUREBLT);
    SelectObject(hdc_mem, old);
    st.dim_bmp = create_dimmed_copy(hdc_screen, st.full_bmp, st.vw, st.vh);

    static bool registered = false;
    const wchar_t* cls_name = L"CleanQuitRegionOverlayWnd";
    if (!registered) {
        WNDCLASSEXW wc{};
        wc.cbSize = sizeof(wc);
        wc.lpfnWndProc = region_overlay_wndproc;
        wc.hInstance = GetModuleHandleW(nullptr);
        wc.hCursor = LoadCursorW(nullptr, IDC_CROSS);
        wc.lpszClassName = cls_name;
        RegisterClassExW(&wc);
        registered = true;
    }

    HWND hwnd = CreateWindowExW(
        WS_EX_TOPMOST | WS_EX_TOOLWINDOW,
        cls_name,
        L"",
        WS_POPUP | WS_VISIBLE,
        st.vx, st.vy, st.vw, st.vh,
        nullptr, nullptr, GetModuleHandleW(nullptr), &st
    );
    if (hwnd) {
        SetForegroundWindow(hwnd);
        SetFocus(hwnd);
        MSG msg{};
        while (!st.finished && GetMessageW(&msg, nullptr, 0, 0) > 0) {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }

    bool saved = false;
    if (st.accepted) {
        int cw = st.selected_rect.right - st.selected_rect.left;
        int ch = st.selected_rect.bottom - st.selected_rect.top;
        if (cw > 0 && ch > 0) {
            HDC hdc_src = CreateCompatibleDC(hdc_screen);
            HDC hdc_crop = CreateCompatibleDC(hdc_screen);
            HBITMAP hcrop = CreateCompatibleBitmap(hdc_screen, cw, ch);
            if (hcrop) {
                HGDIOBJ os = SelectObject(hdc_src, st.full_bmp);
                HGDIOBJ oc = SelectObject(hdc_crop, hcrop);
                BitBlt(hdc_crop, 0, 0, cw, ch, hdc_src, st.selected_rect.left, st.selected_rect.top, SRCCOPY);
                SelectObject(hdc_src, os);
                SelectObject(hdc_crop, oc);

                saved = save_hbitmap_to_png_file(hcrop, png_path_utf8);
                if (saved && copy_to_clipboard) {
                    copy_hbitmap_to_clipboard(hcrop, cw, ch);
                }
                DeleteObject(hcrop);
            }
            DeleteDC(hdc_src);
            DeleteDC(hdc_crop);
        }
    }

    if (st.dim_bmp) DeleteObject(st.dim_bmp);
    if (st.full_bmp) DeleteObject(st.full_bmp);
    DeleteDC(hdc_mem);
    ReleaseDC(nullptr, hdc_screen);
    return saved;
}

// ============================================================================
// Media Foundation H.264 + AAC MP4 Muxer
// ============================================================================

Mp4AudioVideoMuxer::~Mp4AudioVideoMuxer() {
    close();
}

bool Mp4AudioVideoMuxer::open(
    const std::string& mp4_path_utf8,
    int width,
    int height,
    int fps,
    uint32_t video_bitrate,
    bool enable_audio,
    std::string* out_error
) {
    close();
    width_ = (width / 2) * 2;
    height_ = (height / 2) * 2;
    if (width_ < 64 || height_ < 64 || fps < 1) {
        if (out_error) *out_error = "Invalid video dimensions or FPS";
        return false;
    }

    fs::path p = u8path_safe(mp4_path_utf8);
    std::error_code ec;
    if (p.has_parent_path()) fs::create_directories(p.parent_path(), ec);
    fs::remove(p, ec);

    HRESULT hr = MFStartup(MF_VERSION);
    if (FAILED(hr)) {
        if (out_error) *out_error = "MFStartup failed";
        return false;
    }
    mf_started_ = true;

    IMFAttributes* attrs = nullptr;
    MFCreateAttributes(&attrs, 3);
    if (attrs) {
        attrs->SetUINT32(MF_READWRITE_ENABLE_HARDWARE_TRANSFORMS, TRUE);
        attrs->SetUINT32(MF_LOW_LATENCY, TRUE);
    }

    IMFSinkWriter* writer = nullptr;
    hr = MFCreateSinkWriterFromURL(p.wstring().c_str(), nullptr, attrs, &writer);
    if (attrs) attrs->Release();
    if (FAILED(hr) || !writer) {
        if (out_error) *out_error = "MFCreateSinkWriterFromURL failed";
        close();
        return false;
    }
    sink_writer_ = writer;

    // 1. H.264 Video Output Type
    IMFMediaType* v_out = nullptr;
    MFCreateMediaType(&v_out);
    v_out->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    v_out->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
    v_out->SetUINT32(MF_MT_AVG_BITRATE, video_bitrate);
    v_out->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    MFSetAttributeSize(v_out, MF_MT_FRAME_SIZE, static_cast<UINT32>(width_), static_cast<UINT32>(height_));
    MFSetAttributeRatio(v_out, MF_MT_FRAME_RATE, static_cast<UINT32>(fps), 1);
    MFSetAttributeRatio(v_out, MF_MT_PIXEL_ASPECT_RATIO, 1, 1);

    DWORD v_idx = 0;
    hr = writer->AddStream(v_out, &v_idx);
    v_out->Release();
    if (FAILED(hr)) {
        if (out_error) *out_error = "AddStream(H264) failed";
        close();
        return false;
    }
    video_stream_index_ = v_idx;

    // 2. RGB32 Video Input Type
    IMFMediaType* v_in = nullptr;
    MFCreateMediaType(&v_in);
    v_in->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    v_in->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_RGB32);
    v_in->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    MFSetAttributeSize(v_in, MF_MT_FRAME_SIZE, static_cast<UINT32>(width_), static_cast<UINT32>(height_));
    MFSetAttributeRatio(v_in, MF_MT_FRAME_RATE, static_cast<UINT32>(fps), 1);
    MFSetAttributeRatio(v_in, MF_MT_PIXEL_ASPECT_RATIO, 1, 1);

    hr = writer->SetInputMediaType(video_stream_index_, v_in, nullptr);
    v_in->Release();
    if (FAILED(hr)) {
        if (out_error) *out_error = "SetInputMediaType(RGB32) failed";
        close();
        return false;
    }

    // 3. Optional Stereo 48kHz AAC Audio Stream
    has_audio_ = false;
    if (enable_audio) {
        IMFMediaType* a_out = nullptr;
        MFCreateMediaType(&a_out);
        a_out->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio);
        a_out->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_AAC);
        a_out->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16);
        a_out->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, 48000);
        a_out->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, 2);
        a_out->SetUINT32(MF_MT_AUDIO_AVG_BYTES_PER_SECOND, 16000); // 128 kbps

        DWORD a_idx = 0;
        if (SUCCEEDED(writer->AddStream(a_out, &a_idx))) {
            IMFMediaType* a_in = nullptr;
            MFCreateMediaType(&a_in);
            a_in->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Audio);
            a_in->SetGUID(MF_MT_SUBTYPE, MFAudioFormat_PCM);
            a_in->SetUINT32(MF_MT_AUDIO_NUM_CHANNELS, 2);
            a_in->SetUINT32(MF_MT_AUDIO_SAMPLES_PER_SECOND, 48000);
            a_in->SetUINT32(MF_MT_AUDIO_BITS_PER_SAMPLE, 16);
            a_in->SetUINT32(MF_MT_AUDIO_BLOCK_ALIGNMENT, 4);
            a_in->SetUINT32(MF_MT_AUDIO_AVG_BYTES_PER_SECOND, 48000 * 4);

            if (SUCCEEDED(writer->SetInputMediaType(a_idx, a_in, nullptr))) {
                audio_stream_index_ = a_idx;
                has_audio_ = true;
            }
            a_in->Release();
        }
        a_out->Release();
    }

    hr = writer->BeginWriting();
    if (FAILED(hr)) {
        if (out_error) *out_error = "IMFSinkWriter::BeginWriting failed";
        close();
        return false;
    }

    opened_ = true;
    return true;
}

bool Mp4AudioVideoMuxer::write_video_frame_bgra_bottom_up(
    const uint8_t* bgra_data,
    size_t byte_len,
    int64_t pts_100ns,
    int64_t duration_100ns
) {
    if (!opened_ || !sink_writer_ || !bgra_data) return false;
    const size_t expected = static_cast<size_t>(width_) * static_cast<size_t>(height_) * 4;
    if (byte_len < expected) return false;

    IMFMediaBuffer* buf = nullptr;
    if (FAILED(MFCreateMemoryBuffer(static_cast<DWORD>(expected), &buf)) || !buf) return false;

    BYTE* dst = nullptr;
    if (FAILED(buf->Lock(&dst, nullptr, nullptr))) {
        buf->Release();
        return false;
    }
    std::memcpy(dst, bgra_data, expected);
    buf->Unlock();
    buf->SetCurrentLength(static_cast<DWORD>(expected));

    IMFSample* sample = nullptr;
    HRESULT hr = MFCreateSample(&sample);
    if (SUCCEEDED(hr) && sample) {
        sample->AddBuffer(buf);
        sample->SetSampleTime(pts_100ns);
        sample->SetSampleDuration(duration_100ns);
        hr = static_cast<IMFSinkWriter*>(sink_writer_)->WriteSample(video_stream_index_, sample);
        sample->Release();
    }
    buf->Release();
    return SUCCEEDED(hr);
}

bool Mp4AudioVideoMuxer::write_audio_pcm48k_stereo(
    const int16_t* stereo_samples,
    size_t frame_count,
    int64_t pts_100ns
) {
    if (!opened_ || !has_audio_ || !sink_writer_ || !stereo_samples || frame_count == 0) return false;
    DWORD byte_len = static_cast<DWORD>(frame_count * 2 * sizeof(int16_t));

    IMFMediaBuffer* buf = nullptr;
    if (FAILED(MFCreateMemoryBuffer(byte_len, &buf)) || !buf) return false;

    BYTE* dst = nullptr;
    if (FAILED(buf->Lock(&dst, nullptr, nullptr))) {
        buf->Release();
        return false;
    }
    std::memcpy(dst, stereo_samples, byte_len);
    buf->Unlock();
    buf->SetCurrentLength(byte_len);

    IMFSample* sample = nullptr;
    HRESULT hr = MFCreateSample(&sample);
    if (SUCCEEDED(hr) && sample) {
        int64_t dur_100ns = static_cast<int64_t>((static_cast<double>(frame_count) / 48000.0) * 10000000.0);
        sample->AddBuffer(buf);
        sample->SetSampleTime(pts_100ns);
        sample->SetSampleDuration(dur_100ns);
        hr = static_cast<IMFSinkWriter*>(sink_writer_)->WriteSample(audio_stream_index_, sample);
        sample->Release();
    }
    buf->Release();
    return SUCCEEDED(hr);
}

void Mp4AudioVideoMuxer::close() {
    if (sink_writer_) {
        auto* w = static_cast<IMFSinkWriter*>(sink_writer_);
        if (opened_) {
            w->Finalize();
        }
        w->Release();
        sink_writer_ = nullptr;
    }
    opened_ = false;
    has_audio_ = false;
    if (mf_started_) {
        MFShutdown();
        mf_started_ = false;
    }
}

// ============================================================================
// Offline SenseVoiceSmall + Silero VAD Installer & Dual-Role Runner
// ============================================================================

struct SenseVoiceExePaths {
    fs::path binary;
    fs::path vad_model;
    fs::path sv_model;
    fs::path tokens;
};

static bool resolve_sensevoice_paths(const std::string& asr_dir_override, SenseVoiceExePaths* out) {
    fs::path base = u8path_safe(asr_dir_override.empty() ? default_asr_dir() : asr_dir_override);
    std::error_code ec;
    if (!fs::exists(base, ec) || !fs::is_directory(base, ec)) return false;

    fs::path vad = base / L"silero_vad.onnx";
    if (!fs::exists(vad, ec)) return false;

    fs::path bin_dir;
    fs::path model_dir;
    for (const auto& entry : fs::directory_iterator(base, ec)) {
        if (!entry.is_directory(ec)) continue;
        std::string name = wide_to_utf8(entry.path().filename().wstring());
        if (name.rfind("sherpa-onnx-v", 0) == 0) bin_dir = entry.path();
        if (name.find("sense-voice") != std::string::npos) model_dir = entry.path();
    }
    if (bin_dir.empty() || model_dir.empty()) return false;

    fs::path exe = bin_dir / L"bin" / L"sherpa-onnx-vad-with-offline-asr.exe";
    fs::path model = model_dir / L"model.int8.onnx";
    fs::path tokens = model_dir / L"tokens.txt";
    if (!fs::exists(exe, ec) || !fs::exists(model, ec) || !fs::exists(tokens, ec)) return false;

    if (out) {
        out->binary = exe;
        out->vad_model = vad;
        out->sv_model = model;
        out->tokens = tokens;
    }
    return true;
}

bool has_local_sensevoice_engine(const std::string& asr_dir_utf8) {
    return resolve_sensevoice_paths(asr_dir_utf8, nullptr);
}

static bool run_hidden_process_Capture(
    const std::wstring& cmdline,
    const std::wstring& working_dir,
    DWORD priority_flags,
    std::string* out_stdout,
    std::string* out_stderr,
    DWORD* out_exit_code
) {
    SECURITY_ATTRIBUTES sa{};
    sa.nLength = sizeof(sa);
    sa.bInheritHandle = TRUE;

    HANDLE out_r = nullptr, out_w = nullptr;
    HANDLE err_r = nullptr, err_w = nullptr;
    if (!CreatePipe(&out_r, &out_w, &sa, 0)) return false;
    SetHandleInformation(out_r, HANDLE_FLAG_INHERIT, 0);
    if (!CreatePipe(&err_r, &err_w, &sa, 0)) {
        CloseHandle(out_r);
        CloseHandle(out_w);
        return false;
    }
    SetHandleInformation(err_r, HANDLE_FLAG_INHERIT, 0);

    STARTUPINFOW si{};
    si.cb = sizeof(si);
    si.dwFlags = STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW;
    si.wShowWindow = SW_HIDE;
    si.hStdOutput = out_w;
    si.hStdError = err_w;
    si.hStdInput = GetStdHandle(STD_INPUT_HANDLE);

    PROCESS_INFORMATION pi{};
    std::vector<wchar_t> mutable_cmd(cmdline.begin(), cmdline.end());
    mutable_cmd.push_back(L'\0');

    BOOL ok = CreateProcessW(
        nullptr,
        mutable_cmd.data(),
        nullptr,
        nullptr,
        TRUE,
        CREATE_NO_WINDOW | priority_flags,
        nullptr,
        working_dir.empty() ? nullptr : working_dir.c_str(),
        &si,
        &pi
    );

    CloseHandle(out_w);
    CloseHandle(err_w);

    if (!ok) {
        CloseHandle(out_r);
        CloseHandle(err_r);
        return false;
    }

    std::string s_out, s_err;
    std::thread t_out([&]() {
        char buf[4096];
        DWORD n = 0;
        while (ReadFile(out_r, buf, sizeof(buf), &n, nullptr) && n > 0) {
            s_out.append(buf, n);
        }
    });
    std::thread t_err([&]() {
        char buf[4096];
        DWORD n = 0;
        while (ReadFile(err_r, buf, sizeof(buf), &n, nullptr) && n > 0) {
            s_err.append(buf, n);
        }
    });

    WaitForSingleObject(pi.hProcess, INFINITE);
    t_out.join();
    t_err.join();

    DWORD code = 0;
    GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    CloseHandle(out_r);
    CloseHandle(err_r);

    if (out_stdout) *out_stdout = std::move(s_out);
    if (out_stderr) *out_stderr = std::move(s_err);
    if (out_exit_code) *out_exit_code = code;
    return true;
}

bool install_local_sensevoice_engine(
    const std::function<void(const std::string&)>& on_progress,
    std::string* out_error,
    const std::string& asr_dir_utf8
) {
    fs::path base = u8path_safe(asr_dir_utf8.empty() ? default_asr_dir() : asr_dir_utf8);
    std::error_code ec;
    fs::create_directories(base, ec);

    const std::string sherpa_name = "sherpa-onnx-v2.0.3-win-x64-static-MT-Release-no-tts";
    const std::string sherpa_url  = "https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/" + sherpa_name + ".tar.bz2";
    const std::string model_name  = "sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09";
    const std::string model_url   = "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/" + model_name + ".tar.bz2";
    const std::string vad_url     = "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx";

    auto run_step = [&](const std::wstring& cmd, const char* step_err) -> bool {
        std::string err_txt;
        DWORD code = 1;
        if (!run_hidden_process_Capture(cmd, base.wstring(), NORMAL_PRIORITY_CLASS, nullptr, &err_txt, &code) || code != 0) {
            if (out_error) *out_error = std::string(step_err) + (err_txt.empty() ? "" : (": " + err_txt.substr(0, 160)));
            return false;
        }
        return true;
    };

    fs::path vad_file = base / L"silero_vad.onnx";
    if (!fs::exists(vad_file, ec)) {
        if (on_progress) on_progress("正在配置离线语音大模型 (1/3)：下载 Silero VAD (~0.6 MB)…");
        fs::path part = base / L"silero_vad.onnx.part";
        fs::remove(part, ec);
        std::wstring cmd = L"curl.exe -fL --retry 5 --retry-all-errors --connect-timeout 15 -o \"silero_vad.onnx.part\" \"" + utf8_to_wide(vad_url) + L"\"";
        if (!run_step(cmd, "下载 Silero VAD 失败")) return false;
        fs::rename(part, vad_file, ec);
    }

    fs::path sherpa_exe = base / utf8_to_wide(sherpa_name) / L"bin" / L"sherpa-onnx-vad-with-offline-asr.exe";
    if (!fs::exists(sherpa_exe, ec)) {
        if (on_progress) on_progress("正在配置离线语音大模型 (2/3)：下载 sherpa-onnx 离线推理引擎 (~15 MB)…");
        std::wstring arc = utf8_to_wide(sherpa_name + ".tar.bz2");
        std::wstring part = arc + L".part";
        fs::remove(base / part, ec);
        fs::remove(base / arc, ec);
        if (!run_step(L"curl.exe -fL --retry 5 --retry-all-errors --connect-timeout 15 -o \"" + part + L"\" \"" + utf8_to_wide(sherpa_url) + L"\"", "下载 sherpa-onnx 失败")) return false;
        fs::rename(base / part, base / arc, ec);
        if (!run_step(L"tar.exe -xjf \"" + arc + L"\"", "解压 sherpa-onnx 失败")) return false;
        fs::remove(base / arc, ec);
    }

    fs::path model_file = base / utf8_to_wide(model_name) / L"model.int8.onnx";
    if (!fs::exists(model_file, ec)) {
        if (on_progress) on_progress("正在配置离线语音大模型 (3/3)：下载 SenseVoiceSmall int8 模型 (~156 MB)…");
        std::wstring arc = utf8_to_wide(model_name + ".tar.bz2");
        std::wstring part = arc + L".part";
        fs::remove(base / part, ec);
        fs::remove(base / arc, ec);
        if (!run_step(L"curl.exe -fL --retry 5 --retry-all-errors --connect-timeout 15 -o \"" + part + L"\" \"" + utf8_to_wide(model_url) + L"\"", "下载 SenseVoiceSmall 模型失败")) return false;
        fs::rename(base / part, base / arc, ec);
        if (on_progress) on_progress("正在解压校验 SenseVoiceSmall 离线模型…");
        if (!run_step(L"tar.exe -xjf \"" + arc + L"\"", "解压 SenseVoiceSmall 模型失败")) return false;
        fs::remove(base / arc, ec);
    }

    if (!has_local_sensevoice_engine(path_to_utf8(base))) {
        if (out_error) *out_error = "离线模型解压后校验未通过，请检查磁盘空间或网络";
        return false;
    }
    return true;
}

bool transcribe_roles_wav_to_markdown(
    const std::string& roles_wav_utf8,
    const std::string& video_path_utf8,
    const std::string& output_md_utf8,
    const std::vector<CapturedInterviewSnapshot>& snapshots,
    const std::function<void(const std::string&)>& on_progress,
    std::string* out_error,
    const std::string& asr_dir_utf8
) {
    SenseVoiceExePaths sv{};
    if (!resolve_sensevoice_paths(asr_dir_utf8, &sv)) {
        if (out_error) *out_error = "尚未配置 SenseVoiceSmall 离线语音模型，请先点击「一键配置高精模型」";
        return false;
    }

    std::vector<int16_t> left_ch, right_ch;
    uint32_t sr = 16000;
    double dur_sec = 0.0;
    if (!split_stereo_wav_16bit(roles_wav_utf8, left_ch, right_ch, sr, dur_sec)) {
        if (out_error) *out_error = "无法读取双声道音轨文件";
        return false;
    }

    wchar_t tmp_dir_buf[MAX_PATH] = {};
    GetTempPathW(MAX_PATH, tmp_dir_buf);
    fs::path tmp_dir(tmp_dir_buf);
    DWORD tick = GetTickCount();

    auto run_channel = [&](const std::vector<int16_t>& pcm, const char* tag, const std::string& speaker) -> std::vector<TranscriptUtterance> {
        if (pcm.empty() || compute_rms_int16(pcm) < 0.0035) return {};
        fs::path wav_p = tmp_dir / utf8_to_wide("cleanquit_asr_" + std::string(tag) + "_" + std::to_string(tick) + ".wav");
        if (!write_mono_wav_16bit(path_to_utf8(wav_p), pcm, sr)) return {};

        std::wstring cmd = L"\"" + sv.binary.wstring() + L"\""
            + L" \"--silero-vad-model=" + sv.vad_model.wstring() + L"\""
            + L" \"--sense-voice-model=" + sv.sv_model.wstring() + L"\""
            + L" \"--tokens=" + sv.tokens.wstring() + L"\""
            + L" --sense-voice-use-itn=1 --num-threads=2"
            + L" \"" + wav_p.wstring() + L"\"";

        std::string s_out, s_err;
        DWORD code = 0;
        run_hidden_process_Capture(cmd, sv.binary.parent_path().wstring(), BELOW_NORMAL_PRIORITY_CLASS, &s_out, &s_err, &code);
        std::error_code ec;
        fs::remove(wav_p, ec);

        return parse_sherpa_vad_output(s_out + "\n" + s_err, speaker);
    };

    std::vector<TranscriptUtterance> all;
    if (on_progress) on_progress("正在用 SenseVoice 大模型转写「面试官」声道…");
    auto u_left = run_channel(left_ch, "ch0", "面试官");
    all.insert(all.end(), u_left.begin(), u_left.end());

    if (on_progress) on_progress("正在用 SenseVoice 大模型转写「我」的麦克风声道…");
    auto u_right = run_channel(right_ch, "ch1", "我");
    all.insert(all.end(), u_right.begin(), u_right.end());

    auto merged = merge_and_sort_utterances(all);
    std::string md = format_transcript_markdown(merged, video_path_utf8, dur_sec, snapshots);

    fs::path md_p = u8path_safe(output_md_utf8);
    std::error_code ec;
    if (md_p.has_parent_path()) fs::create_directories(md_p.parent_path(), ec);
    std::ofstream ofs(md_p, std::ios::binary | std::ios::trunc);
    if (!ofs) {
        if (out_error) *out_error = "写入 Markdown 逐字稿失败";
        return false;
    }
    ofs.write(md.data(), static_cast<std::streamsize>(md.size()));
    return ofs.good();
}

// ============================================================================
// Live Interview Screen + WASAPI System Loopback + Microphone Recorder
// ============================================================================

namespace {

class FloatRingBuffer {
public:
    explicit FloatRingBuffer(size_t cap) : buf_(cap, 0.0f) {}

    void push(const float* data, size_t n) {
        std::lock_guard<std::mutex> lk(mu_);
        size_t cap = buf_.size();
        for (size_t i = 0; i < n; ++i) {
            buf_[w_] = data[i];
            w_ = (w_ + 1) % cap;
            if (count_ == cap) {
                r_ = (r_ + 1) % cap;
            } else {
                ++count_;
            }
        }
    }

    void pop(float* out, size_t n) {
        std::lock_guard<std::mutex> lk(mu_);
        size_t avail = std::min(count_, n);
        size_t cap = buf_.size();
        for (size_t i = 0; i < avail; ++i) {
            out[i] = buf_[r_];
            r_ = (r_ + 1) % cap;
        }
        for (size_t i = avail; i < n; ++i) out[i] = 0.0f;
        count_ -= avail;
    }

private:
    std::mutex mu_;
    std::vector<float> buf_;
    size_t r_ = 0;
    size_t w_ = 0;
    size_t count_ = 0;
};

struct WasapiCaptureHandle {
    IMMDevice* device = nullptr;
    IAudioClient* client = nullptr;
    IAudioCaptureClient* capture = nullptr;
    uint16_t channels = 0;
    bool active = false;

    void start_endpoint(IMMDeviceEnumerator* enumerator, bool is_loopback) {
        if (!enumerator) return;
        EDataFlow flow = is_loopback ? eRender : eCapture;
        ERole role = is_loopback ? eConsole : eCommunications;
        if (FAILED(enumerator->GetDefaultAudioEndpoint(flow, role, &device)) || !device) {
            if (!is_loopback) {
                enumerator->GetDefaultAudioEndpoint(flow, eConsole, &device);
            }
        }
        if (!device) return;
        if (FAILED(device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, reinterpret_cast<void**>(&client))) || !client) {
            cleanup();
            return;
        }
        WAVEFORMATEX* mix_fmt = nullptr;
        if (FAILED(client->GetMixFormat(&mix_fmt)) || !mix_fmt) {
            cleanup();
            return;
        }
        channels = mix_fmt->nChannels > 0 ? mix_fmt->nChannels : 2;
        CoTaskMemFree(mix_fmt);

        WAVEFORMATEX req{};
        req.wFormatTag = WAVE_FORMAT_IEEE_FLOAT;
        req.nChannels = channels;
        req.nSamplesPerSec = 48000;
        req.wBitsPerSample = 32;
        req.nBlockAlign = static_cast<WORD>(channels * sizeof(float));
        req.nAvgBytesPerSec = 48000 * req.nBlockAlign;
        req.cbSize = 0;

        DWORD flags = AUDCLNT_STREAMFLAGS_AUTOCONVERTPCM | AUDCLNT_STREAMFLAGS_SRC_DEFAULT_QUALITY;
        if (is_loopback) flags |= AUDCLNT_STREAMFLAGS_LOOPBACK;

        // 200ms buffer
        if (FAILED(client->Initialize(AUDCLNT_SHAREMODE_SHARED, flags, 2000000, 0, &req, nullptr))) {
            cleanup();
            return;
        }
        if (FAILED(client->GetService(__uuidof(IAudioCaptureClient), reinterpret_cast<void**>(&capture))) || !capture) {
            cleanup();
            return;
        }
        if (FAILED(client->Start())) {
            cleanup();
            return;
        }
        active = true;
    }

    void drain_to_mono_ring(FloatRingBuffer& ring, std::vector<float>& scratch) {
        if (!active || !capture) return;
        UINT32 pkt_frames = 0;
        while (SUCCEEDED(capture->GetNextPacketSize(&pkt_frames)) && pkt_frames > 0) {
            BYTE* data = nullptr;
            UINT32 num_frames = 0;
            DWORD flags = 0;
            if (FAILED(capture->GetBuffer(&data, &num_frames, &flags, nullptr, nullptr))) break;

            scratch.resize(num_frames);
            if ((flags & AUDCLNT_BUFFERFLAGS_SILENT) || !data) {
                std::fill(scratch.begin(), scratch.end(), 0.0f);
            } else {
                const float* fptr = reinterpret_cast<const float*>(data);
                float inv_ch = 1.0f / static_cast<float>(channels);
                for (UINT32 i = 0; i < num_frames; ++i) {
                    float sum = 0.0f;
                    for (uint16_t c = 0; c < channels; ++c) {
                        float v = fptr[i * channels + c];
                        if (std::isfinite(v)) sum += v;
                    }
                    scratch[i] = sum * inv_ch;
                }
            }
            capture->ReleaseBuffer(num_frames);
            ring.push(scratch.data(), num_frames);
        }
    }

    void cleanup() {
        if (client && active) client->Stop();
        active = false;
        if (capture) { capture->Release(); capture = nullptr; }
        if (client)  { client->Release();  client = nullptr; }
        if (device)  { device->Release();  device = nullptr; }
    }

    ~WasapiCaptureHandle() { cleanup(); }
};

static int16_t float_to_i16(float v) {
    if (!std::isfinite(v)) return 0;
    if (v > 1.0f) v = 1.0f;
    if (v < -1.0f) v = -1.0f;
    return static_cast<int16_t>(v * 32767.0f);
}

static void update_wav_sizes(std::fstream& fs_wav, uint32_t pcm_data_bytes) {
    uint32_t riff_sz = 36 + pcm_data_bytes;
    fs_wav.seekp(4, std::ios::beg);
    fs_wav.write(reinterpret_cast<const char*>(&riff_sz), 4);
    fs_wav.seekp(40, std::ios::beg);
    fs_wav.write(reinterpret_cast<const char*>(&pcm_data_bytes), 4);
    fs_wav.seekp(0, std::ios::end);
    fs_wav.flush();
}

} // namespace

WindowsInterviewRecorder::~WindowsInterviewRecorder() {
    stop();
}

std::string WindowsInterviewRecorder::video_path() const {
    std::lock_guard<std::mutex> lk(path_mu_);
    return active_video_path_;
}

std::string WindowsInterviewRecorder::roles_wav_path() const {
    std::lock_guard<std::mutex> lk(path_mu_);
    return active_roles_path_;
}

bool WindowsInterviewRecorder::start(const RecorderStartOptions& opts, std::string* out_error) {
    if (recording_.load()) {
        if (out_error) *out_error = "当前已有正在进行的录屏任务";
        return false;
    }
    if (worker_.joinable()) worker_.join();

    {
        std::lock_guard<std::mutex> lk(path_mu_);
        active_video_path_ = opts.video_mp4_path;
        active_roles_path_ = opts.roles_wav_path;
    }
    stop_requested_.store(false);
    elapsed_sec_.store(0);
    file_size_.store(0);
    sys_level_.store(0.0f);
    mic_level_.store(0.0f);

    std::mutex init_mu;
    std::condition_variable init_cv;
    bool init_done = false;
    bool init_ok = false;
    std::string init_err;

    worker_ = std::thread([this, opts, &init_mu, &init_cv, &init_done, &init_ok, &init_err]() {
        HRESULT hr_co = CoInitializeEx(nullptr, COINIT_MULTITHREADED);

        RECT mon = active_monitor_rect();
        int raw_w = std::max<int>(640, mon.right - mon.left);
        int raw_h = std::max<int>(360, mon.bottom - mon.top);
        double scale = std::min(1.0, static_cast<double>(opts.max_width) / static_cast<double>(raw_w));
        int target_w = std::max(640, (static_cast<int>(raw_w * scale) / 2) * 2);
        int target_h = std::max(360, (static_cast<int>(raw_h * scale) / 2) * 2);
        int fps = std::max(1, opts.fps);

        Mp4AudioVideoMuxer muxer;
        std::string err;
        bool want_audio = opts.capture_system_audio || opts.capture_microphone;
        bool opened = muxer.open(opts.video_mp4_path, target_w, target_h, fps, opts.video_bitrate, want_audio, &err);

        std::fstream roles_fs;
        uint32_t roles_data_bytes = 0;
        if (opened && want_audio && !opts.roles_wav_path.empty()) {
            fs::path rp = u8path_safe(opts.roles_wav_path);
            std::error_code ec;
            if (rp.has_parent_path()) fs::create_directories(rp.parent_path(), ec);
            roles_fs.open(rp, std::ios::in | std::ios::out | std::ios::binary | std::ios::trunc);
            if (roles_fs.is_open()) {
                // 16kHz 2-channel 16-bit PCM header placeholder
                uint8_t hdr[44] = {};
                std::memcpy(hdr + 0, "RIFF", 4);
                std::memcpy(hdr + 8, "WAVEfmt ", 8);
                uint32_t fmt_sz = 16, sr16 = 16000, br = 16000 * 4;
                uint16_t pcm_tag = 1, ch2 = 2, align4 = 4, bits16 = 16;
                std::memcpy(hdr + 16, &fmt_sz, 4);
                std::memcpy(hdr + 20, &pcm_tag, 2);
                std::memcpy(hdr + 22, &ch2, 2);
                std::memcpy(hdr + 24, &sr16, 4);
                std::memcpy(hdr + 28, &br, 4);
                std::memcpy(hdr + 32, &align4, 2);
                std::memcpy(hdr + 34, &bits16, 2);
                std::memcpy(hdr + 36, "data", 4);
                roles_fs.write(reinterpret_cast<const char*>(hdr), 44);
            }
        }

        {
            std::lock_guard<std::mutex> lk(init_mu);
            init_ok = opened;
            init_err = err;
            if (opened) recording_.store(true);
            init_done = true;
        }
        init_cv.notify_one();

        if (!opened) {
            if (SUCCEEDED(hr_co)) CoUninitialize();
            return;
        }

        // Setup WASAPI endpoints
        IMMDeviceEnumerator* enumerator = nullptr;
        CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                         __uuidof(IMMDeviceEnumerator), reinterpret_cast<void**>(&enumerator));

        WasapiCaptureHandle sys_cap, mic_cap;
        if (opts.capture_system_audio) sys_cap.start_endpoint(enumerator, true);
        if (opts.capture_microphone)   mic_cap.start_endpoint(enumerator, false);

        FloatRingBuffer sys_ring(48000 * 3);
        FloatRingBuffer mic_ring(48000 * 3);
        std::vector<float> drain_scratch;

        // Setup GDI screen capture buffers (bottom-up DIB matching MFVideoFormat_RGB32)
        HDC hdc_screen = GetDC(nullptr);
        HDC hdc_full = CreateCompatibleDC(hdc_screen);
        HBITMAP hbmp_full = CreateCompatibleBitmap(hdc_screen, raw_w, raw_h);
        HGDIOBJ old_full = SelectObject(hdc_full, hbmp_full);

        BITMAPINFO bmi{};
        bmi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
        bmi.bmiHeader.biWidth = target_w;
        bmi.bmiHeader.biHeight = target_h; // positive = bottom-up for MFVideoFormat_RGB32
        bmi.bmiHeader.biPlanes = 1;
        bmi.bmiHeader.biBitCount = 32;
        bmi.bmiHeader.biCompression = BI_RGB;

        void* scaled_bits = nullptr;
        HDC hdc_scaled = CreateCompatibleDC(hdc_screen);
        HBITMAP hbmp_scaled = CreateDIBSection(hdc_screen, &bmi, DIB_RGB_COLORS, &scaled_bits, nullptr, 0);
        HGDIOBJ old_scaled = SelectObject(hdc_scaled, hbmp_scaled);
        SetStretchBltMode(hdc_scaled, HALFTONE);
        SetBrushOrgEx(hdc_scaled, 0, 0, nullptr);

        const size_t frame_bytes = static_cast<size_t>(target_w) * static_cast<size_t>(target_h) * 4;
        const int64_t frame_dur_100ns = 10000000LL / fps;

        auto t0 = std::chrono::steady_clock::now();
        int64_t emitted_video_frames = 0;
        int64_t emitted_audio_frames_48k = 0;
        int last_header_flush_sec = 0;

        std::vector<float> pop_sys(960), pop_mic(960);
        std::vector<int16_t> mixed_48k_stereo(960 * 2);
        std::vector<int16_t> roles_16k_stereo(320 * 2);

        while (!stop_requested_.load()) {
            auto now = std::chrono::steady_clock::now();
            int64_t elapsed_ms = std::chrono::duration_cast<std::chrono::milliseconds>(now - t0).count();
            int cur_sec = static_cast<int>(elapsed_ms / 1000);
            elapsed_sec_.store(cur_sec);

            // 1. Drain WASAPI audio & emit 20ms (960 @ 48kHz) chunks aligned to wall clock
            if (want_audio) {
                sys_cap.drain_to_mono_ring(sys_ring, drain_scratch);
                mic_cap.drain_to_mono_ring(mic_ring, drain_scratch);

                int64_t target_audio_48k = (elapsed_ms * 48);
                while (emitted_audio_frames_48k + 960 <= target_audio_48k) {
                    sys_ring.pop(pop_sys.data(), 960);
                    mic_ring.pop(pop_mic.data(), 960);

                    float sum_sq_s = 0.0f, sum_sq_m = 0.0f;
                    for (size_t i = 0; i < 960; ++i) {
                        float s = pop_sys[i];
                        float m = pop_mic[i];
                        sum_sq_s += s * s;
                        sum_sq_m += m * m;
                        int16_t mix = float_to_i16((s + m) * 0.85f);
                        mixed_48k_stereo[i * 2] = mix;
                        mixed_48k_stereo[i * 2 + 1] = mix;
                    }
                    sys_level_.store(std::min(1.0f, std::sqrt(sum_sq_s / 960.0f) * 4.0f));
                    mic_level_.store(std::min(1.0f, std::sqrt(sum_sq_m / 960.0f) * 4.0f));

                    int64_t a_pts_100ns = (emitted_audio_frames_48k * 10000000LL) / 48000LL;
                    muxer.write_audio_pcm48k_stereo(mixed_48k_stereo.data(), 960, a_pts_100ns);

                    if (roles_fs.is_open()) {
                        for (size_t k = 0; k < 320; ++k) {
                            float s16 = (pop_sys[k * 3] + pop_sys[k * 3 + 1] + pop_sys[k * 3 + 2]) * (1.0f / 3.0f);
                            float m16 = (pop_mic[k * 3] + pop_mic[k * 3 + 1] + pop_mic[k * 3 + 2]) * (1.0f / 3.0f);
                            roles_16k_stereo[k * 2] = float_to_i16(s16);
                            roles_16k_stereo[k * 2 + 1] = float_to_i16(m16);
                        }
                        roles_fs.write(reinterpret_cast<const char*>(roles_16k_stereo.data()), 320 * 4);
                        roles_data_bytes += 320 * 4;
                    }
                    emitted_audio_frames_48k += 960;
                }
            }

            // 2. Capture & encode due video frame(s)
            int64_t target_v_frames = (elapsed_ms * fps) / 1000;
            if (emitted_video_frames <= target_v_frames && scaled_bits) {
                BitBlt(hdc_full, 0, 0, raw_w, raw_h, hdc_screen, mon.left, mon.top, SRCCOPY | CAPTUREBLT);

                // Draw mouse cursor onto full frame
                CURSORINFO ci{};
                ci.cbSize = sizeof(ci);
                if (GetCursorInfo(&ci) && (ci.flags & CURSOR_SHOWING) && ci.hCursor) {
                    ICONINFO ii{};
                    int cx = ci.ptScreenPos.x - mon.left;
                    int cy = ci.ptScreenPos.y - mon.top;
                    if (GetIconInfo(ci.hCursor, &ii)) {
                        cx -= static_cast<int>(ii.xHotspot);
                        cy -= static_cast<int>(ii.yHotspot);
                        if (ii.hbmMask) DeleteObject(ii.hbmMask);
                        if (ii.hbmColor) DeleteObject(ii.hbmColor);
                    }
                    DrawIconEx(hdc_full, cx, cy, ci.hCursor, 0, 0, 0, nullptr, DI_NORMAL);
                }

                if (target_w == raw_w && target_h == raw_h) {
                    BitBlt(hdc_scaled, 0, 0, target_w, target_h, hdc_full, 0, 0, SRCCOPY);
                } else {
                    StretchBlt(hdc_scaled, 0, 0, target_w, target_h, hdc_full, 0, 0, raw_w, raw_h, SRCCOPY);
                }
                GdiFlush();

                int64_t v_pts = emitted_video_frames * frame_dur_100ns;
                muxer.write_video_frame_bgra_bottom_up(static_cast<const uint8_t*>(scaled_bits), frame_bytes, v_pts, frame_dur_100ns);
                ++emitted_video_frames;
            }

            // Periodic 5-second crash-safe WAV header flush & MP4 size telemetry
            if (cur_sec >= last_header_flush_sec + 3) {
                last_header_flush_sec = cur_sec;
                if (roles_fs.is_open()) update_wav_sizes(roles_fs, roles_data_bytes);
                std::error_code ec;
                auto sz = fs::file_size(u8path_safe(opts.video_mp4_path), ec);
                if (!ec) file_size_.store(static_cast<uint64_t>(sz));
            }

            Sleep(8);
        }

        sys_cap.cleanup();
        mic_cap.cleanup();
        if (enumerator) enumerator->Release();

        if (roles_fs.is_open()) {
            update_wav_sizes(roles_fs, roles_data_bytes);
            roles_fs.close();
        }
        muxer.close();

        SelectObject(hdc_scaled, old_scaled);
        DeleteObject(hbmp_scaled);
        DeleteDC(hdc_scaled);

        SelectObject(hdc_full, old_full);
        DeleteObject(hbmp_full);
        DeleteDC(hdc_full);
        ReleaseDC(nullptr, hdc_screen);

        sys_level_.store(0.0f);
        mic_level_.store(0.0f);
        recording_.store(false);

        if (SUCCEEDED(hr_co)) CoUninitialize();
    });

    std::unique_lock<std::mutex> lk(init_mu);
    init_cv.wait(lk, [&]() { return init_done; });
    if (!init_ok) {
        if (worker_.joinable()) worker_.join();
        if (out_error) *out_error = init_err;
        return false;
    }
    return true;
}

void WindowsInterviewRecorder::stop() {
    stop_requested_.store(true);
    if (worker_.joinable()) {
        worker_.join();
    }
    recording_.store(false);
}

} // namespace cq
