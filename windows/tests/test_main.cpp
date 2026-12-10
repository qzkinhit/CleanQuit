#include "core.hpp"
#include "media.hpp"

#include <windows.h>
#include <objbase.h>

#include <cmath>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <string>
#include <vector>

namespace fs = std::filesystem;

#define CQ_ASSERT(cond, msg)                                                                  \
    do {                                                                                      \
        if (!(cond)) {                                                                        \
            std::cerr << "[FAIL] " << __FILE__ << ":" << __LINE__ << " - " << (msg) << "\n";  \
            return 1;                                                                         \
        }                                                                                     \
    } while (0)

static int test_utf8_and_auto_round_archiving() {
    std::string cn = "蚂蚁面试_小米一面_测试";
    CQ_ASSERT(cq::wide_to_utf8(cq::utf8_to_wide(cn)) == cn, "UTF-8 <-> UTF-16 roundtrip");

    wchar_t tmp_buf[MAX_PATH] = {};
    GetTempPathW(MAX_PATH, tmp_buf);
    fs::path temp_root = fs::path(tmp_buf) / (L"CQWinTest_" + std::to_wstring(GetCurrentProcessId()) + L"_" + std::to_wstring(GetTickCount()));
    std::error_code ec;
    fs::create_directories(temp_root, ec);
    std::string root_u8 = cq::path_to_utf8(temp_root);

    // 1. Fresh company folder "小米面试" -> "小米一面"
    auto r1 = cq::resolve_formal_session_directory(root_u8, "小米面试", "", "2026-12-10");
    CQ_ASSERT(r1.folder_label == "小米面试", "folder_label == 小米面试");
    CQ_ASSERT(r1.file_prefix == "小米一面", "first round == 小米一面");
    CQ_ASSERT(r1.auto_round_label == "一面", "auto_round_label == 一面");

    fs::path company_dir = cq::u8path_safe(r1.folder_path);
    fs::create_directories(company_dir, ec);
    fs::path v1 = company_dir / cq::utf8_to_wide("小米一面_2026-12-09_15-00-00.mp4");
    {
        std::ofstream ofs(v1, std::ios::binary);
        ofs << "video1";
    }

    // 2. Second interview -> "小米二面"
    auto r2 = cq::resolve_formal_session_directory(root_u8, "小米面试", "", "2026-12-10");
    CQ_ASSERT(r2.file_prefix == "小米二面", "second round == 小米二面");

    fs::path v2 = company_dir / cq::utf8_to_wide("小米二面_2026-12-10_15-00-00.mp4");
    {
        std::ofstream ofs(v2, std::ios::binary);
        ofs << "video2";
    }

    // 3. Delete round 1 -> highest detected ("二面") prevents collision -> "小米三面"
    fs::remove(v1, ec);
    auto r3 = cq::resolve_formal_session_directory(root_u8, "小米面试", "", "2026-12-10");
    CQ_ASSERT(r3.file_prefix == "小米三面", "collision-safe third round == 小米三面");

    // 4. Custom round override ("HR面" -> "小米HR面")
    auto r_hr = cq::resolve_formal_session_directory(root_u8, "小米面试", "HR面", "2026-12-10");
    CQ_ASSERT(r_hr.file_prefix == "小米HR面", "custom round HR面 -> 小米HR面");

    // 5. Legacy test migration & formal list isolation from 测试/
    fs::path legacy_test = temp_root / cq::utf8_to_wide("权限试录_2026-12-08_13-46-23.mp4");
    {
        std::ofstream ofs(legacy_test, std::ios::binary);
        ofs << "testclip";
    }
    cq::migrate_legacy_test_recordings(root_u8);
    CQ_ASSERT(!fs::exists(legacy_test, ec), "legacy test moved out of root");
    CQ_ASSERT(fs::exists(temp_root / cq::utf8_to_wide("测试") / cq::utf8_to_wide("权限试录_2026-12-08_13-46-23.mp4"), ec),
              "legacy test moved into 测试/");

    auto formal = cq::collect_formal_recordings(root_u8, 10);
    CQ_ASSERT(formal.size() == 1, "formal recordings excludes 测试/");
    CQ_ASSERT(formal[0].folder_name == "小米面试", "formal item folder_name");
    CQ_ASSERT(formal[0].display_name == "小米二面_2026-12-10_15-00-00", "formal item display_name");

    fs::remove_all(temp_root, ec);
    std::cout << "[PASS] test_utf8_and_auto_round_archiving\n";
    return 0;
}

static int test_screenshot_png_and_transcript_pipeline() {
    wchar_t tmp_buf[MAX_PATH] = {};
    GetTempPathW(MAX_PATH, tmp_buf);
    fs::path temp_root = fs::path(tmp_buf) / (L"CQWinMedia_" + std::to_wstring(GetCurrentProcessId()));
    std::error_code ec;
    fs::create_directories(temp_root, ec);
    std::string root_u8 = cq::path_to_utf8(temp_root);

    // 1. Screenshot path resolution (active session elapsed timestamp)
    std::string ant_dir = cq::path_to_utf8(temp_root / cq::utf8_to_wide("蚂蚁面试"));
    auto shot = cq::resolve_screenshot_output_path(
        root_u8, "蚂蚁面试", "", ant_dir, "蚂蚁三面", 258,
        cq::QuickScreenshotMode::SilentFullScreen, "2026-12-10_15-04-18"
    );
    std::string shot_fn = cq::wide_to_utf8(cq::u8path_safe(shot.file_path).filename().wstring());
    CQ_ASSERT(shot_fn == "蚂蚁三面_04m18s_快拍_2026-12-10_15-04-18.png", "active recording screenshot filename");

    // 2. GDI+ lossless PNG write verification
    const int w = 120, h = 80;
    std::vector<uint8_t> pixels(w * h * 4, 0);
    for (int y = 0; y < h; ++y) {
        for (int x = 0; x < w; ++x) {
            size_t idx = static_cast<size_t>(y * w + x) * 4;
            pixels[idx + 0] = static_cast<uint8_t>(x * 2); // B
            pixels[idx + 1] = static_cast<uint8_t>(y * 3); // G
            pixels[idx + 2] = 180;                         // R
            pixels[idx + 3] = 255;                         // A
        }
    }
    CQ_ASSERT(cq::save_bgra_to_png(shot.file_path, pixels.data(), w, h, w * 4), "save_bgra_to_png succeeded");
    std::ifstream png_in(cq::u8path_safe(shot.file_path), std::ios::binary);
    uint8_t sig[8] = {};
    png_in.read(reinterpret_cast<char*>(sig), 8);
    const uint8_t kPngMagic[8] = {0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A};
    CQ_ASSERT(std::memcmp(sig, kPngMagic, 8) == 0, "valid PNG magic header");
    png_in.close();

    // 3. Stereo WAV creation & dual-channel de-interleaving
    fs::path stereo_p = temp_root / L"roles_test.wav";
    {
        const uint32_t sr = 16000;
        const size_t frames = 1600; // 0.1s
        uint32_t data_bytes = static_cast<uint32_t>(frames * 4);
        uint32_t riff_sz = 36 + data_bytes;
        uint32_t fmt_sz = 16, br = sr * 4;
        uint16_t pcm = 1, ch = 2, align = 4, bits = 16;

        std::ofstream ofs(stereo_p, std::ios::binary);
        ofs.write("RIFF", 4);
        ofs.write(reinterpret_cast<const char*>(&riff_sz), 4);
        ofs.write("WAVEfmt ", 8);
        ofs.write(reinterpret_cast<const char*>(&fmt_sz), 4);
        ofs.write(reinterpret_cast<const char*>(&pcm), 2);
        ofs.write(reinterpret_cast<const char*>(&ch), 2);
        ofs.write(reinterpret_cast<const char*>(&sr), 4);
        ofs.write(reinterpret_cast<const char*>(&br), 4);
        ofs.write(reinterpret_cast<const char*>(&align), 2);
        ofs.write(reinterpret_cast<const char*>(&bits), 2);
        ofs.write("data", 4);
        ofs.write(reinterpret_cast<const char*>(&data_bytes), 4);
        for (size_t i = 0; i < frames; ++i) {
            int16_t left = 8000;  // 面试官
            int16_t right = -4000; // 我
            ofs.write(reinterpret_cast<const char*>(&left), 2);
            ofs.write(reinterpret_cast<const char*>(&right), 2);
        }
    }

    std::vector<int16_t> ch0, ch1;
    uint32_t out_sr = 0;
    double out_dur = 0.0;
    CQ_ASSERT(cq::split_stereo_wav_16bit(cq::path_to_utf8(stereo_p), ch0, ch1, out_sr, out_dur), "split_stereo_wav_16bit");
    CQ_ASSERT(out_sr == 16000 && ch0.size() == 1600 && ch1.size() == 1600, "stereo frame count");
    CQ_ASSERT(ch0[10] == 8000 && ch1[10] == -4000, "exact channel separation");
    CQ_ASSERT(cq::compute_rms_int16(ch0) > 0.2, "non-silent RMS");

    // 4. SenseVoice VAD parsing, <6s merging, and Markdown formatting with screenshot timeline
    std::string raw_i = "0.740 -- 5.100: 请介绍一下高并发场景下的缓存架构设计。\n62.000 -- 66.500: 这里如何避免缓存雪崩？\n";
    std::string raw_m = "6.200 -- 10.100: 好的，我们采用了本地缓存加分布式缓存两级架构。\n11.400 -- 16.800: 并通过单飞合并控制回源流量。\n";
    auto ui_items = cq::parse_sherpa_vad_output(raw_i, "面试官");
    auto um_items = cq::parse_sherpa_vad_output(raw_m, "我");
    CQ_ASSERT(ui_items.size() == 2 && um_items.size() == 2, "parsed VAD counts");

    std::vector<cq::TranscriptUtterance> combined = ui_items;
    combined.insert(combined.end(), um_items.begin(), um_items.end());
    auto merged = cq::merge_and_sort_utterances(combined);
    CQ_ASSERT(merged.size() == 3, "consecutive <6s candidate lines merged");
    CQ_ASSERT(merged[0].speaker == "面试官" && merged[1].speaker == "我" && merged[2].speaker == "面试官", "chronological speakers");

    std::string vid_u8 = ant_dir + "\\蚂蚁三面_2026-12-10_15-00-00.mp4";
    std::string md = cq::format_transcript_markdown(
        merged, vid_u8, 1800.0,
        {{258, "静默快拍", shot.file_path}},
        "2026-12-10 15:30:00"
    );
    CQ_ASSERT(md.find("## 面试快捷截图 (1)") != std::string::npos, "markdown contains screenshot section");
    CQ_ASSERT(md.find("**[04:18] 静默快拍**") != std::string::npos, "markdown contains screenshot timestamp");
    CQ_ASSERT(md.find("(截图/蚂蚁三面_04m18s_快拍_2026-12-10_15-04-18.png)") != std::string::npos, "markdown relative screenshot link");
    CQ_ASSERT(md.find("**[00:00] 面试官**") != std::string::npos, "markdown dialogue line");

    fs::remove_all(temp_root, ec);
    std::cout << "[PASS] test_screenshot_png_and_transcript_pipeline\n";
    return 0;
}

static int test_memory_policy_and_mp4_muxer() {
    CQ_ASSERT(cq::is_builtin_essential_exe("wechat.exe"), "WeChat protected");
    CQ_ASSERT(cq::is_builtin_essential_exe("dingtalk.exe"), "DingTalk protected");
    CQ_ASSERT(cq::is_meeting_exe("wemeetapp.exe"), "Tencent Meeting recognized");
    CQ_ASSERT(cq::is_builtin_essential_exe("clash-verge.exe"), "Clash Verge protected");
    CQ_ASSERT(cq::is_builtin_essential_exe("uuremote.exe"), "UURemote protected");
    CQ_ASSERT(cq::is_coding_agent_or_shell_exe("claude.exe"), "Claude CLI protected");
    CQ_ASSERT(!cq::is_builtin_essential_exe("notepad.exe"), "Notepad is manageable");

    auto mem = cq::capture_system_memory();
    CQ_ASSERT(mem.total_phys_bytes > 512ULL * 1024 * 1024, "total physical RAM > 512 MB");
    CQ_ASSERT(mem.memory_load_percent <= 100, "valid memory load percent");

    auto plan = cq::sample_and_plan_speed_up(0.08, {}, {});
    // Must complete cleanly without flagging current test executable
    DWORD self_pid = GetCurrentProcessId();
    for (const auto& c : plan.candidates) {
        for (uint32_t pid : c.pids) {
            CQ_ASSERT(pid != self_pid, "SpeedUp never targets self");
        }
    }

    // Test Media Foundation H.264 + AAC MP4 Muxer end-to-end
    CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    wchar_t tmp_buf[MAX_PATH] = {};
    GetTempPathW(MAX_PATH, tmp_buf);
    fs::path mp4_p = fs::path(tmp_buf) / (L"CQWinMux_" + std::to_wstring(GetCurrentProcessId()) + L".mp4");
    std::string mp4_u8 = cq::path_to_utf8(mp4_p);

    {
        cq::Mp4AudioVideoMuxer mux;
        std::string err;
        const int w = 640, h = 360, fps = 12;
        bool opened = mux.open(mp4_u8, w, h, fps, 600000, true, &err);
        CQ_ASSERT(opened, ("Mp4AudioVideoMuxer::open failed: " + err).c_str());

        std::vector<uint8_t> frame(w * h * 4, 0);
        std::vector<int16_t> audio_chunk(960 * 2, 0);
        const int64_t frame_dur = 10000000LL / fps;

        for (int i = 0; i < 18; ++i) {
            // Animated gradient frame
            for (int y = 0; y < h; ++y) {
                for (int x = 0; x < w; ++x) {
                    size_t idx = static_cast<size_t>(y * w + x) * 4;
                    frame[idx + 0] = static_cast<uint8_t>((x + i * 12) & 0xFF);
                    frame[idx + 1] = static_cast<uint8_t>((y + i * 8) & 0xFF);
                    frame[idx + 2] = 90;
                    frame[idx + 3] = 255;
                }
            }
            CQ_ASSERT(mux.write_video_frame_bgra_bottom_up(frame.data(), frame.size(), i * frame_dur, frame_dur),
                      "write_video_frame_bgra_bottom_up");
        }
        // Write 1.5s of 48kHz stereo tone
        for (int a = 0; a < 75; ++a) {
            for (int s = 0; s < 960; ++s) {
                int16_t val = static_cast<int16_t>(std::sin((a * 960 + s) * 0.05) * 4000.0);
                audio_chunk[s * 2] = val;
                audio_chunk[s * 2 + 1] = val;
            }
            int64_t a_pts = (static_cast<int64_t>(a) * 960 * 10000000LL) / 48000LL;
            mux.write_audio_pcm48k_stereo(audio_chunk.data(), 960, a_pts);
        }
        mux.close();
    }

    std::error_code ec;
    uint64_t mp4_sz = static_cast<uint64_t>(fs::file_size(mp4_p, ec));
    CQ_ASSERT(!ec && mp4_sz > 4096, "encoded MP4 size > 4 KB");

    std::ifstream mp4_in(mp4_p, std::ios::binary);
    char box_hdr[12] = {};
    mp4_in.read(box_hdr, 12);
    mp4_in.close();
    CQ_ASSERT(std::memcmp(box_hdr + 4, "ftyp", 4) == 0, "valid ISO BMFF ftyp MP4 header");

    fs::remove(mp4_p, ec);
    CoUninitialize();
    std::cout << "[PASS] test_memory_policy_and_mp4_muxer\n";
    return 0;
}

int main() {
    if (test_utf8_and_auto_round_archiving() != 0) return 1;
    if (test_screenshot_png_and_transcript_pipeline() != 0) return 1;
    if (test_memory_policy_and_mp4_muxer() != 0) return 1;
    std::cout << "ALL WINDOWS TESTS PASSED!\n";
    return 0;
}
