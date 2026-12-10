#include "core.hpp"

#include <windows.h>
#include <psapi.h>
#include <shlobj.h>
#include <shlwapi.h>
#include <tlhelp32.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <fstream>
#include <map>
#include <regex>
#include <set>
#include <sstream>
#include <unordered_map>
#include <unordered_set>

namespace cq {

namespace fs = std::filesystem;

std::wstring utf8_to_wide(const std::string& s) {
    if (s.empty()) return {};
    int needed = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
    if (needed <= 0) return {};
    std::wstring out(static_cast<size_t>(needed), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), out.data(), needed);
    return out;
}

std::string wide_to_utf8(const std::wstring& w) {
    if (w.empty()) return {};
    int needed = WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), nullptr, 0, nullptr, nullptr);
    if (needed <= 0) return {};
    std::string out(static_cast<size_t>(needed), '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), out.data(), needed, nullptr, nullptr);
    return out;
}

fs::path u8path_safe(const std::string& utf8_path) {
    return fs::path(utf8_to_wide(utf8_path));
}

std::string path_to_utf8(const fs::path& p) {
    return wide_to_utf8(p.wstring());
}

static std::string to_lower_ascii(std::string s) {
    for (char& c : s) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    return s;
}

static std::string trim_utf8(const std::string& s) {
    size_t b = 0;
    while (b < s.size() && (s[b] == ' ' || s[b] == '\t' || s[b] == '\r' || s[b] == '\n')) ++b;
    size_t e = s.size();
    while (e > b && (s[e - 1] == ' ' || s[e - 1] == '\t' || s[e - 1] == '\r' || s[e - 1] == '\n')) --e;
    return s.substr(b, e - b);
}

std::string format_bytes(uint64_t bytes) {
    char buf[64];
    const double gb = static_cast<double>(bytes) / (1024.0 * 1024.0 * 1024.0);
    const double mb = static_cast<double>(bytes) / (1024.0 * 1024.0);
    const double kb = static_cast<double>(bytes) / 1024.0;
    if (gb >= 1.0) {
        std::snprintf(buf, sizeof(buf), "%.1f GB", gb);
    } else if (mb >= 1.0) {
        std::snprintf(buf, sizeof(buf), "%.0f MB", mb);
    } else if (kb >= 1.0) {
        std::snprintf(buf, sizeof(buf), "%.0f KB", kb);
    } else {
        std::snprintf(buf, sizeof(buf), "%llu B", static_cast<unsigned long long>(bytes));
    }
    return buf;
}

std::string format_timestamp(double seconds) {
    int total = seconds > 0.0 ? static_cast<int>(seconds) : 0;
    int h = total / 3600;
    int m = (total % 3600) / 60;
    int s = total % 60;
    char buf[32];
    if (h > 0) {
        std::snprintf(buf, sizeof(buf), "%d:%02d:%02d", h, m, s);
    } else {
        std::snprintf(buf, sizeof(buf), "%02d:%02d", m, s);
    }
    return buf;
}

std::string current_timestamp_for_filename() {
    SYSTEMTIME st{};
    GetLocalTime(&st);
    char buf[32];
    std::snprintf(buf, sizeof(buf), "%04d-%02d-%02d_%02d-%02d-%02d",
                  st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond);
    return buf;
}

std::string current_datetime_display() {
    SYSTEMTIME st{};
    GetLocalTime(&st);
    char buf[32];
    std::snprintf(buf, sizeof(buf), "%04d-%02d-%02d %02d:%02d:%02d",
                  st.wYear, st.wMonth, st.wDay, st.wHour, st.wMinute, st.wSecond);
    return buf;
}

std::string current_date_ymd() {
    SYSTEMTIME st{};
    GetLocalTime(&st);
    char buf[16];
    std::snprintf(buf, sizeof(buf), "%04d-%02d-%02d", st.wYear, st.wMonth, st.wDay);
    return buf;
}

static std::string known_folder_utf8(REFKNOWNFOLDERID rfid, const wchar_t* fallback_sub) {
    PWSTR raw = nullptr;
    if (SUCCEEDED(SHGetKnownFolderPath(rfid, KF_FLAG_CREATE, nullptr, &raw)) && raw) {
        std::wstring w(raw);
        CoTaskMemFree(raw);
        return wide_to_utf8(w);
    }
    wchar_t prof[MAX_PATH] = {};
    DWORD n = GetEnvironmentVariableW(L"USERPROFILE", prof, MAX_PATH);
    if (n > 0 && n < MAX_PATH) {
        fs::path p = fs::path(prof) / fallback_sub;
        return path_to_utf8(p);
    }
    return ".";
}

std::string default_output_root_dir() {
    fs::path videos = u8path_safe(known_folder_utf8(FOLDERID_Videos, L"Videos"));
    return path_to_utf8(videos / utf8_to_wide("CleanQuit面试录像"));
}

std::string default_asr_dir() {
    fs::path local = u8path_safe(known_folder_utf8(FOLDERID_LocalAppData, L"AppData\\Local"));
    return path_to_utf8(local / L"CleanQuit" / L"asr");
}

std::string default_config_dir() {
    fs::path roam = u8path_safe(known_folder_utf8(FOLDERID_RoamingAppData, L"AppData\\Roaming"));
    return path_to_utf8(roam / L"CleanQuit");
}

std::string sanitize_folder_name(const std::string& raw) {
    std::wstring w = utf8_to_wide(raw);
    const std::wstring illegal = L"/\\:*?\"<>|\r\n\t";
    for (wchar_t& ch : w) {
        if (illegal.find(ch) != std::wstring::npos || ch == L'\0') {
            ch = L'-';
        }
    }
    while (!w.empty() && (w.front() == L' ' || w.front() == L'.')) w.erase(w.begin());
    while (!w.empty() && (w.back() == L' ' || w.back() == L'.')) w.pop_back();

    std::string cleaned = wide_to_utf8(w);
    if (cleaned == kTestSubfolderName) {
        return cleaned + "_正式";
    }
    return cleaned;
}

std::string derive_brand_stem(const std::string& folder_label) {
    std::wstring w = utf8_to_wide(folder_label);
    if (w.rfind(L"面试_", 0) == 0) {
        return "面试";
    }
    if (w.size() > 2 && w.substr(w.size() - 2) == L"面试") {
        return wide_to_utf8(w.substr(0, w.size() - 2));
    }
    return folder_label;
}

std::string chinese_round_label(int index) {
    static const char* kNumerals[] = {
        "一面", "二面", "三面", "四面", "五面",
        "六面", "七面", "八面", "九面", "十面"
    };
    if (index >= 1 && index <= 10) {
        return kNumerals[index - 1];
    }
    int safe = index < 1 ? 1 : index;
    return "第" + std::to_string(safe) + "面";
}

int parse_round_index(const std::string& filename_stem) {
    std::wstring w = utf8_to_wide(filename_stem);
    // 1. Check 第(\d+)面
    for (size_t i = 0; i < w.size(); ++i) {
        if (w[i] == L'第') {
            size_t j = i + 1;
            int val = 0;
            bool has_digit = false;
            while (j < w.size() && w[j] >= L'0' && w[j] <= L'9') {
                has_digit = true;
                val = val * 10 + static_cast<int>(w[j] - L'0');
                ++j;
            }
            if (has_digit && j < w.size() && w[j] == L'面' && val > 0) {
                return val;
            }
        }
    }
    // 2. Check 十面 .. 一面
    static const std::pair<const wchar_t*, int> kTokens[] = {
        {L"十面", 10}, {L"九面", 9}, {L"八面", 8}, {L"七面", 7}, {L"六面", 6},
        {L"五面", 5},  {L"四面", 4}, {L"三面", 3}, {L"二面", 2}, {L"一面", 1}
    };
    for (const auto& kv : kTokens) {
        if (w.find(kv.first) != std::wstring::npos) {
            return kv.second;
        }
    }
    // 3. Check (\d+)面
    for (size_t i = 0; i < w.size(); ++i) {
        if (w[i] >= L'0' && w[i] <= L'9') {
            size_t j = i;
            int val = 0;
            while (j < w.size() && w[j] >= L'0' && w[j] <= L'9') {
                val = val * 10 + static_cast<int>(w[j] - L'0');
                ++j;
            }
            if (j < w.size() && w[j] == L'面' && val > 0) {
                return val;
            }
            i = j;
        }
    }
    return 0;
}

static bool is_video_ext(const fs::path& p) {
    std::string ext = to_lower_ascii(wide_to_utf8(p.extension().wstring()));
    return ext == ".mp4" || ext == ".mov" || ext == ".mkv";
}

int next_round_number(const std::string& folder_utf8) {
    fs::path dir = u8path_safe(folder_utf8);
    std::error_code ec;
    if (!fs::exists(dir, ec) || !fs::is_directory(dir, ec)) {
        return 1;
    }
    int count = 0;
    int highest = 0;
    for (const auto& entry : fs::directory_iterator(dir, ec)) {
        if (!entry.is_regular_file(ec)) continue;
        std::wstring fname = entry.path().filename().wstring();
        if (fname.empty() || fname[0] == L'.') continue;
        if (!is_video_ext(entry.path())) continue;
        ++count;
        std::string stem = wide_to_utf8(entry.path().stem().wstring());
        int parsed = parse_round_index(stem);
        if (parsed > highest) highest = parsed;
    }
    return std::max(count, highest) + 1;
}

ResolvedSessionTarget resolve_formal_session_directory(
    const std::string& base_dir,
    const std::string& custom_folder_name,
    const std::string& custom_round_name,
    const std::string& date_ymd
) {
    std::string sanitized_folder = sanitize_folder_name(custom_folder_name);
    std::string folder_label = !sanitized_folder.empty()
        ? sanitized_folder
        : ("面试_" + (date_ymd.empty() ? current_date_ymd() : date_ymd));

    fs::path folder_p = u8path_safe(base_dir) / utf8_to_wide(folder_label);
    std::string folder_utf8 = path_to_utf8(folder_p);
    std::string brand_stem = derive_brand_stem(folder_label);
    std::string auto_round = chinese_round_label(next_round_number(folder_utf8));

    std::string sanitized_round = sanitize_folder_name(custom_round_name);
    std::string file_prefix;
    if (!sanitized_round.empty()) {
        if (brand_stem.empty() || sanitized_round.rfind(brand_stem, 0) == 0) {
            file_prefix = sanitized_round;
        } else {
            file_prefix = brand_stem + sanitized_round;
        }
    } else {
        file_prefix = brand_stem + auto_round;
    }
    return {folder_utf8, folder_label, file_prefix, auto_round};
}

ResolvedScreenshotTarget resolve_screenshot_output_path(
    const std::string& base_dir,
    const std::string& custom_folder_name,
    const std::string& custom_round_name,
    const std::string& active_session_dir,
    const std::string& active_prefix,
    int elapsed_seconds,
    QuickScreenshotMode mode,
    const std::string& timestamp_override
) {
    fs::path session_dir;
    std::string prefix;
    std::string folder_label;

    if (!active_session_dir.empty() && !active_prefix.empty()) {
        session_dir = u8path_safe(active_session_dir);
        prefix = active_prefix;
        folder_label = wide_to_utf8(session_dir.filename().wstring());
    } else {
        auto resolved = resolve_formal_session_directory(base_dir, custom_folder_name, custom_round_name);
        session_dir = u8path_safe(resolved.folder_path);
        prefix = resolved.file_prefix;
        folder_label = resolved.folder_label;
    }

    fs::path shots_dir = session_dir / utf8_to_wide("截图");
    std::string stamp = timestamp_override.empty() ? current_timestamp_for_filename() : timestamp_override;

    std::string elapsed_part;
    if (elapsed_seconds >= 0) {
        char buf[24];
        std::snprintf(buf, sizeof(buf), "_%02dm%02ds", elapsed_seconds / 60, elapsed_seconds % 60);
        elapsed_part = buf;
    }
    const char* tag = (mode == QuickScreenshotMode::InteractiveArea) ? "框选" : "快拍";
    std::string fname = prefix + elapsed_part + "_" + tag + "_" + stamp + ".png";
    fs::path full = shots_dir / utf8_to_wide(fname);
    return {path_to_utf8(shots_dir), path_to_utf8(full), folder_label};
}

void migrate_legacy_test_recordings(const std::string& base_dir) {
    fs::path root = u8path_safe(base_dir);
    std::error_code ec;
    if (!fs::exists(root, ec)) return;

    std::vector<fs::path> to_move;
    for (const auto& entry : fs::directory_iterator(root, ec)) {
        if (!entry.is_regular_file(ec)) continue;
        std::wstring fn = entry.path().filename().wstring();
        if (fn.rfind(L"权限试录_", 0) == 0) {
            to_move.push_back(entry.path());
        }
    }
    if (to_move.empty()) return;

    fs::path test_dir = root / utf8_to_wide(kTestSubfolderName);
    fs::path test_tracks = test_dir / L".tracks";
    fs::create_directories(test_tracks, ec);

    for (const auto& src : to_move) {
        fs::path dst = test_dir / src.filename();
        if (!fs::exists(dst, ec)) {
            fs::rename(src, dst, ec);
        }
        if (is_video_ext(src)) {
            std::wstring stem = src.stem().wstring();
            for (const wchar_t* ext : {L".roles.wav", L".roles.m4a"}) {
                fs::path old_role = root / L".tracks" / (stem + ext);
                fs::path new_role = test_tracks / (stem + ext);
                if (fs::exists(old_role, ec) && !fs::exists(new_role, ec)) {
                    fs::rename(old_role, new_role, ec);
                }
            }
        }
    }
}

static void collect_folder_videos(
    const fs::path& folder,
    const std::string& folder_label,
    const fs::path& root_dir,
    std::vector<RecordedInterviewItem>& out
) {
    std::error_code ec;
    if (!fs::exists(folder, ec) || !fs::is_directory(folder, ec)) return;

    for (const auto& entry : fs::directory_iterator(folder, ec)) {
        if (!entry.is_regular_file(ec)) continue;
        std::wstring fname = entry.path().filename().wstring();
        if (fname.empty() || fname[0] == L'.') continue;
        if (!is_video_ext(entry.path())) continue;
        if (folder == root_dir && fname.rfind(L"权限试录_", 0) == 0) continue;

        RecordedInterviewItem item;
        item.video_path = path_to_utf8(entry.path());
        item.folder_name = folder_label;
        item.display_name = wide_to_utf8(entry.path().stem().wstring());
        item.file_size_bytes = static_cast<uint64_t>(fs::file_size(entry.path(), ec));

        auto ftime = fs::last_write_time(entry.path(), ec);
        item.modified_epoch_ms = static_cast<int64_t>(
            std::chrono::duration_cast<std::chrono::milliseconds>(ftime.time_since_epoch()).count()
        );

        std::wstring stem = entry.path().stem().wstring();
        fs::path md = folder / (stem + L".md");
        if (fs::exists(md, ec)) item.transcript_path = path_to_utf8(md);

        for (const wchar_t* ext : {L".roles.wav", L".roles.m4a"}) {
            fs::path local_r = folder / L".tracks" / (stem + ext);
            if (fs::exists(local_r, ec)) {
                item.roles_audio_path = path_to_utf8(local_r);
                break;
            }
            fs::path root_r = root_dir / L".tracks" / (stem + ext);
            if (fs::exists(root_r, ec)) {
                item.roles_audio_path = path_to_utf8(root_r);
                break;
            }
        }
        out.push_back(std::move(item));
    }
}

std::vector<RecordedInterviewItem> collect_formal_recordings(const std::string& root_dir, size_t limit) {
    fs::path root = u8path_safe(root_dir);
    std::error_code ec;
    if (!fs::exists(root, ec)) return {};

    std::vector<RecordedInterviewItem> items;
    collect_folder_videos(root, "", root, items);

    std::wstring test_w = utf8_to_wide(kTestSubfolderName);
    for (const auto& entry : fs::directory_iterator(root, ec)) {
        if (!entry.is_directory(ec)) continue;
        std::wstring name = entry.path().filename().wstring();
        if (name.empty() || name[0] == L'.' || name == test_w) continue;
        collect_folder_videos(entry.path(), wide_to_utf8(name), root, items);
    }

    std::sort(items.begin(), items.end(), [](const RecordedInterviewItem& a, const RecordedInterviewItem& b) {
        return a.modified_epoch_ms > b.modified_epoch_ms;
    });
    if (items.size() > limit) items.resize(limit);
    return items;
}

std::vector<TranscriptUtterance> parse_sherpa_vad_output(const std::string& raw_output, const std::string& speaker) {
    std::vector<TranscriptUtterance> items;
    std::istringstream iss(raw_output);
    std::string line;
    static const std::regex kLineRe(R"(^\s*([0-9]+(?:\.[0-9]+)?)\s*--\s*([0-9]+(?:\.[0-9]+)?)\s*:\s*(.+)$)");
    while (std::getline(iss, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        std::smatch m;
        if (std::regex_match(line, m, kLineRe) && m.size() >= 4) {
            double start_sec = 0.0;
            try {
                start_sec = std::stod(m[1].str());
            } catch (...) {
                continue;
            }
            std::string txt = trim_utf8(m[3].str());
            if (!txt.empty()) {
                items.push_back({start_sec, speaker, std::move(txt)});
            }
        }
    }
    return items;
}

std::vector<TranscriptUtterance> merge_and_sort_utterances(const std::vector<TranscriptUtterance>& raw) {
    std::vector<TranscriptUtterance> sorted;
    sorted.reserve(raw.size());
    for (const auto& u : raw) {
        std::string t = trim_utf8(u.text);
        if (!t.empty()) {
            sorted.push_back({u.start_seconds, u.speaker, std::move(t)});
        }
    }
    std::stable_sort(sorted.begin(), sorted.end(), [](const TranscriptUtterance& a, const TranscriptUtterance& b) {
        return a.start_seconds < b.start_seconds;
    });

    const std::wstring kPunct = L"，。？！；、,.?!;";
    std::vector<TranscriptUtterance> merged;
    for (const auto& item : sorted) {
        if (!merged.empty() &&
            merged.back().speaker == item.speaker &&
            (item.start_seconds - merged.back().start_seconds) < 6.0) {
            std::wstring wprev = utf8_to_wide(merged.back().text);
            bool has_punct = !wprev.empty() && (kPunct.find(wprev.back()) != std::wstring::npos);
            merged.back().text += (has_punct ? "" : "，") + item.text;
        } else {
            merged.push_back(item);
        }
    }
    return merged;
}

std::string format_transcript_markdown(
    const std::vector<TranscriptUtterance>& utterances,
    const std::string& video_path,
    double duration_seconds,
    const std::vector<CapturedInterviewSnapshot>& snapshots,
    const std::string& generated_at_override,
    const std::string& engine_label
) {
    int mins = static_cast<int>(duration_seconds) / 60;
    int secs = static_cast<int>(duration_seconds) % 60;
    char dur_buf[32];
    std::snprintf(dur_buf, sizeof(dur_buf), "%d 分 %02d 秒", mins, secs);
    std::string gen_str = generated_at_override.empty() ? current_datetime_display() : generated_at_override;

    std::ostringstream oss;
    oss << "# 面试复盘逐字稿\n\n"
        << "- **生成时间**：" << gen_str << "\n"
        << "- **录像时长**：" << dur_buf << "\n"
        << "- **对应录像**：`" << video_path << "`\n"
        << "- **识别引擎**：" << engine_label << "\n\n"
        << "> 复盘建议：可将下方对话直接发给 Claude / Antigravity，让其逐题分析面试官考察意图、指出回答薄弱点并给出STAR法则优化版。\n\n";

    if (!snapshots.empty()) {
        oss << "---\n\n"
            << "## 面试快捷截图 (" << snapshots.size() << ")\n\n";
        fs::path parent_dir = u8path_safe(video_path).parent_path();
        std::wstring parent_w = parent_dir.wstring();
        for (const auto& snap : snapshots) {
            std::string ts_prefix = snap.elapsed_seconds >= 0
                ? ("[" + format_timestamp(static_cast<double>(snap.elapsed_seconds)) + "] ")
                : "";
            fs::path sp = u8path_safe(snap.file_path);
            std::string fname = wide_to_utf8(sp.filename().wstring());
            std::string rel = snap.file_path;
            std::error_code ec;
            fs::path rel_p = fs::relative(sp, parent_dir, ec);
            if (!ec && !rel_p.empty()) {
                rel = path_to_utf8(rel_p);
                std::replace(rel.begin(), rel.end(), '\\', '/');
            }
            oss << "- **" << ts_prefix << snap.mode_label << "**：[" << fname << "](" << rel << ")\n";
        }
        oss << "\n";
    }

    oss << "---\n\n## 对话时间轴\n\n";
    if (utterances.empty()) {
        oss << "_（本次录制未检测到有效人声对白）_\n\n";
    } else {
        for (const auto& u : utterances) {
            oss << "- **[" << format_timestamp(u.start_seconds) << "] " << u.speaker << "**：" << u.text << "\n";
        }
        oss << "\n";
    }
    return oss.str();
}

#pragma pack(push, 1)
struct WavHeader44 {
    char riff[4];
    uint32_t riff_size;
    char wave[4];
    char fmt[4];
    uint32_t fmt_size;
    uint16_t audio_format;
    uint16_t num_channels;
    uint32_t sample_rate;
    uint32_t byte_rate;
    uint16_t block_align;
    uint16_t bits_per_sample;
    char data[4];
    uint32_t data_size;
};
#pragma pack(pop)

bool write_mono_wav_16bit(const std::string& wav_path, const std::vector<int16_t>& samples, uint32_t sample_rate) {
    fs::path p = u8path_safe(wav_path);
    std::error_code ec;
    if (p.has_parent_path()) fs::create_directories(p.parent_path(), ec);

    std::ofstream ofs(p, std::ios::binary | std::ios::trunc);
    if (!ofs) return false;

    uint32_t data_bytes = static_cast<uint32_t>(samples.size() * sizeof(int16_t));
    WavHeader44 hdr{};
    std::memcpy(hdr.riff, "RIFF", 4);
    hdr.riff_size = 36 + data_bytes;
    std::memcpy(hdr.wave, "WAVE", 4);
    std::memcpy(hdr.fmt, "fmt ", 4);
    hdr.fmt_size = 16;
    hdr.audio_format = 1;
    hdr.num_channels = 1;
    hdr.sample_rate = sample_rate;
    hdr.byte_rate = sample_rate * 2;
    hdr.block_align = 2;
    hdr.bits_per_sample = 16;
    std::memcpy(hdr.data, "data", 4);
    hdr.data_size = data_bytes;

    ofs.write(reinterpret_cast<const char*>(&hdr), sizeof(hdr));
    if (!samples.empty()) {
        ofs.write(reinterpret_cast<const char*>(samples.data()), data_bytes);
    }
    return ofs.good();
}

bool split_stereo_wav_16bit(
    const std::string& stereo_wav_path,
    std::vector<int16_t>& out_left,
    std::vector<int16_t>& out_right,
    uint32_t& out_sample_rate,
    double& out_duration_sec
) {
    out_left.clear();
    out_right.clear();
    out_sample_rate = 16000;
    out_duration_sec = 0.0;

    std::ifstream ifs(u8path_safe(stereo_wav_path), std::ios::binary);
    if (!ifs) return false;

    char riff_hdr[12];
    if (!ifs.read(riff_hdr, 12)) return false;
    if (std::memcmp(riff_hdr, "RIFF", 4) != 0 || std::memcmp(riff_hdr + 8, "WAVE", 4) != 0) {
        return false;
    }

    uint16_t audio_fmt = 0;
    uint16_t channels = 0;
    uint32_t sample_rate = 0;
    uint16_t bits = 0;
    std::vector<int16_t> raw_pcm;

    while (ifs) {
        char chunk_id[4];
        uint32_t chunk_sz = 0;
        if (!ifs.read(chunk_id, 4)) break;
        if (!ifs.read(reinterpret_cast<char*>(&chunk_sz), 4)) break;

        if (std::memcmp(chunk_id, "fmt ", 4) == 0 && chunk_sz >= 16) {
            std::vector<char> fmt_buf(chunk_sz);
            if (!ifs.read(fmt_buf.data(), chunk_sz)) return false;
            std::memcpy(&audio_fmt, fmt_buf.data() + 0, 2);
            std::memcpy(&channels, fmt_buf.data() + 2, 2);
            std::memcpy(&sample_rate, fmt_buf.data() + 4, 4);
            std::memcpy(&bits, fmt_buf.data() + 14, 2);
        } else if (std::memcmp(chunk_id, "data", 4) == 0) {
            // Even if header wasn't finalized cleanly on crash, read up to EOF
            auto cur_pos = ifs.tellg();
            ifs.seekg(0, std::ios::end);
            auto end_pos = ifs.tellg();
            ifs.seekg(cur_pos, std::ios::beg);
            uint64_t avail = (end_pos > cur_pos) ? static_cast<uint64_t>(end_pos - cur_pos) : 0;
            uint64_t to_read = (chunk_sz > 0 && chunk_sz <= avail) ? chunk_sz : avail;
            size_t num_i16 = static_cast<size_t>(to_read / sizeof(int16_t));
            raw_pcm.resize(num_i16);
            if (num_i16 > 0) {
                ifs.read(reinterpret_cast<char*>(raw_pcm.data()), static_cast<std::streamsize>(num_i16 * 2));
            }
            break;
        } else {
            ifs.seekg(chunk_sz + (chunk_sz & 1), std::ios::cur);
        }
    }

    if (audio_fmt != 1 || bits != 16 || sample_rate == 0 || (channels != 1 && channels != 2)) {
        return false;
    }
    out_sample_rate = sample_rate;
    if (channels == 2) {
        size_t frames = raw_pcm.size() / 2;
        out_left.resize(frames);
        out_right.resize(frames);
        for (size_t i = 0; i < frames; ++i) {
            out_left[i] = raw_pcm[i * 2];
            out_right[i] = raw_pcm[i * 2 + 1];
        }
        out_duration_sec = static_cast<double>(frames) / static_cast<double>(sample_rate);
    } else {
        out_left = raw_pcm;
        out_duration_sec = static_cast<double>(raw_pcm.size()) / static_cast<double>(sample_rate);
    }
    return true;
}

double compute_rms_int16(const std::vector<int16_t>& samples) {
    if (samples.empty()) return 0.0;
    size_t step = std::max<size_t>(1, samples.size() / 4096);
    double sum_sq = 0.0;
    size_t count = 0;
    for (size_t i = 0; i < samples.size(); i += step) {
        double v = static_cast<double>(samples[i]) / 32768.0;
        sum_sq += v * v;
        ++count;
    }
    return count > 0 ? std::sqrt(sum_sq / static_cast<double>(count)) : 0.0;
}

std::string SystemMemorySnapshot::pressure_label() const {
    switch (pressure) {
        case MemoryPressureLevel::Normal: return "内存充裕";
        case MemoryPressureLevel::Elevated: return "负载偏高";
        case MemoryPressureLevel::Critical: return "内存高压";
    }
    return "内存充裕";
}

bool is_meeting_exe(const std::string& exe_name_lower) {
    static const char* kMeetings[] = {
        "dingtalk.exe", "dingtalk", "wemeetapp.exe", "wemeet",
        "tencentmeeting.exe", "feishu.exe", "lark.exe", "zoom.exe",
        "ms-teams.exe", "teams.exe", "voovmeeting.exe"
    };
    for (const char* m : kMeetings) {
        if (exe_name_lower == m || exe_name_lower.find(m) != std::string::npos) return true;
    }
    return false;
}

bool is_coding_agent_or_shell_exe(const std::string& exe_name_lower) {
    static const char* kProtectedTools[] = {
        "claude.exe", "codex.exe", "windowsterminal.exe", "openconsole.exe",
        "powershell.exe", "pwsh.exe", "cmd.exe", "ssh.exe", "rsync.exe",
        "git.exe", "robocopy.exe"
    };
    for (const char* t : kProtectedTools) {
        if (exe_name_lower == t) return true;
    }
    return false;
}

bool is_builtin_essential_exe(const std::string& exe_name_lower) {
    if (is_meeting_exe(exe_name_lower)) return true;
    static const char* kExactEssentials[] = {
        "cleanquit.exe", "explorer.exe", "dwm.exe", "taskmgr.exe",
        "searchhost.exe", "shellexperiencehost.exe", "startmenuexperiencehost.exe",
        "textinputhost.exe", "ctfmon.exe", "chsime.exe", "sihost.exe",
        "applicationframehost.exe", "systemsettings.exe", "securityhealthsystray.exe",
        "wechat.exe", "weixin.exe", "qq.exe", "tim.exe",
        "uuremote.exe", "todesk.exe", "sunloginclient.exe", "mstsc.exe"
    };
    for (const char* e : kExactEssentials) {
        if (exe_name_lower == e) return true;
    }
    static const char* kKeywordEssentials[] = {
        "clash", "mihomo", "v2ray", "sing-box", "tailscale", "zerotier",
        "wireguard", "openvpn", "surge", "wetype", "sogou", "ime", "uuremote"
    };
    for (const char* kw : kKeywordEssentials) {
        if (exe_name_lower.find(kw) != std::string::npos) return true;
    }
    return false;
}

SystemMemorySnapshot capture_system_memory() {
    SystemMemorySnapshot snap{};
    MEMORYSTATUSEX ms{};
    ms.dwLength = sizeof(ms);
    if (GlobalMemoryStatusEx(&ms)) {
        snap.total_phys_bytes = ms.ullTotalPhys;
        snap.avail_phys_bytes = ms.ullAvailPhys;
        snap.used_phys_bytes = ms.ullTotalPhys > ms.ullAvailPhys ? (ms.ullTotalPhys - ms.ullAvailPhys) : 0;
        snap.memory_load_percent = ms.dwMemoryLoad;
        snap.commit_limit_bytes = ms.ullTotalPageFile;
        snap.commit_used_bytes = ms.ullTotalPageFile > ms.ullAvailPageFile
            ? (ms.ullTotalPageFile - ms.ullAvailPageFile)
            : 0;
    }
    if (snap.memory_load_percent >= 85) {
        snap.pressure = MemoryPressureLevel::Critical;
    } else if (snap.memory_load_percent >= 70) {
        snap.pressure = MemoryPressureLevel::Elevated;
    } else {
        snap.pressure = MemoryPressureLevel::Normal;
    }
    return snap;
}

struct RawProcNode {
    uint32_t pid = 0;
    uint32_t ppid = 0;
    std::string exe_name;
    std::string exe_lower;
    std::string exe_path;
    uint64_t working_set = 0;
    uint64_t cpu_100ns = 0;
    uint64_t disk_io_bytes = 0;
    std::string window_title;
    bool has_visible_window = false;
};

static std::unordered_map<uint32_t, RawProcNode> collect_raw_processes() {
    std::unordered_map<uint32_t, RawProcNode> nodes;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == INVALID_HANDLE_VALUE) return nodes;

    DWORD current_session = 0;
    ProcessIdToSessionId(GetCurrentProcessId(), &current_session);

    PROCESSENTRY32W pe{};
    pe.dwSize = sizeof(pe);
    if (Process32FirstW(snap, &pe)) {
        do {
            if (pe.th32ProcessID == 0 || pe.th32ProcessID == 4) continue;
            DWORD sess = 0;
            if (!ProcessIdToSessionId(pe.th32ProcessID, &sess) || sess != current_session) {
                continue;
            }
            RawProcNode n;
            n.pid = pe.th32ProcessID;
            n.ppid = pe.th32ParentProcessID;
            n.exe_name = wide_to_utf8(pe.szExeFile);
            n.exe_lower = to_lower_ascii(n.exe_name);

            HANDLE hp = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_VM_READ, FALSE, n.pid);
            if (!hp) {
                hp = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, n.pid);
            }
            if (hp) {
                wchar_t path_buf[MAX_PATH * 2] = {};
                DWORD sz = static_cast<DWORD>(std::size(path_buf));
                if (QueryFullProcessImageNameW(hp, 0, path_buf, &sz)) {
                    n.exe_path = wide_to_utf8(path_buf);
                }
                PROCESS_MEMORY_COUNTERS pmc{};
                pmc.cb = sizeof(pmc);
                if (K32GetProcessMemoryInfo(hp, &pmc, sizeof(pmc))) {
                    n.working_set = static_cast<uint64_t>(pmc.WorkingSetSize);
                }
                FILETIME ft_create{}, ft_exit{}, ft_kernel{}, ft_user{};
                if (GetProcessTimes(hp, &ft_create, &ft_exit, &ft_kernel, &ft_user)) {
                    ULARGE_INTEGER k{}, u{};
                    k.LowPart = ft_kernel.dwLowDateTime;
                    k.HighPart = ft_kernel.dwHighDateTime;
                    u.LowPart = ft_user.dwLowDateTime;
                    u.HighPart = ft_user.dwHighDateTime;
                    n.cpu_100ns = k.QuadPart + u.QuadPart;
                }
                IO_COUNTERS ioc{};
                if (GetProcessIoCounters(hp, &ioc)) {
                    n.disk_io_bytes = ioc.ReadTransferCount + ioc.WriteTransferCount;
                }
                CloseHandle(hp);
            }
            nodes[n.pid] = std::move(n);
        } while (Process32NextW(snap, &pe));
    }
    CloseHandle(snap);

    struct EnumCtx {
        std::unordered_map<uint32_t, RawProcNode>* map_ptr;
    } ctx{&nodes};

    EnumWindows([](HWND hwnd, LPARAM lp) -> BOOL {
        if (!IsWindowVisible(hwnd)) return TRUE;
        if (GetWindow(hwnd, GW_OWNER) != nullptr) return TRUE;
        LONG ex = GetWindowLongW(hwnd, GWL_EXSTYLE);
        if (ex & WS_EX_TOOLWINDOW) return TRUE;

        wchar_t title[256] = {};
        int len = GetWindowTextW(hwnd, title, 255);
        if (len <= 0) return TRUE;

        DWORD pid = 0;
        GetWindowThreadProcessId(hwnd, &pid);
        auto* c = reinterpret_cast<EnumCtx*>(lp);
        auto it = c->map_ptr->find(pid);
        if (it != c->map_ptr->end()) {
            it->second.has_visible_window = true;
            if (it->second.window_title.empty()) {
                it->second.window_title = wide_to_utf8(title);
            }
        }
        return TRUE;
    }, reinterpret_cast<LPARAM>(&ctx));

    return nodes;
}

std::vector<RunningAppGroup> scan_running_apps(
    const std::vector<std::string>& custom_essential_exes,
    bool protect_meetings_strict
) {
    auto nodes = collect_raw_processes();
    DWORD self_pid = GetCurrentProcessId();
    DWORD fg_pid = 0;
    if (HWND fg = GetForegroundWindow()) {
        GetWindowThreadProcessId(fg, &fg_pid);
    }

    std::unordered_set<std::string> custom_set;
    for (const auto& e : custom_essential_exes) custom_set.insert(to_lower_ascii(e));

    // Group by executable name for visible desktop applications
    std::unordered_map<std::string, RunningAppGroup> grouped;
    for (const auto& kv : nodes) {
        const RawProcNode& n = kv.second;
        if (n.pid == self_pid) continue;
        // Never aggregate WeChatAppEx into non-essential visible list
        if (n.exe_lower == "wechatappex.exe") continue;

        // Walk up parent links (up to 6 hops) to find same-app visible root if any
        uint32_t cur = n.pid;
        std::string key = n.exe_lower;
        for (int hop = 0; hop < 6; ++hop) {
            auto pit = nodes.find(cur);
            if (pit == nodes.end()) break;
            if (pit->second.has_visible_window) {
                key = pit->second.exe_lower;
                break;
            }
            if (pit->second.ppid == 0 || pit->second.ppid == cur) break;
            auto parent_it = nodes.find(pit->second.ppid);
            if (parent_it == nodes.end() || parent_it->second.exe_lower == "explorer.exe") break;
            cur = pit->second.ppid;
        }

        auto& g = grouped[key];
        if (g.exe_name.empty()) {
            g.exe_name = n.exe_name;
            g.exe_path = n.exe_path;
            g.root_pid = n.pid;
            std::string stem = wide_to_utf8(u8path_safe(n.exe_name).stem().wstring());
            g.name = stem.empty() ? n.exe_name : stem;
        }
        if (n.has_visible_window) {
            g.has_visible_window = true;
            g.root_pid = n.pid;
            if (!n.window_title.empty() && g.name == wide_to_utf8(u8path_safe(g.exe_name).stem().wstring())) {
                // Keep concise app name, fallback to window title if generic
            }
        }
        if (n.pid == fg_pid) g.is_foreground = true;
        g.working_set_bytes += n.working_set;
        g.process_count += 1;
        g.pids.push_back(n.pid);
    }

    std::vector<RunningAppGroup> result;
    for (auto& kv : grouped) {
        RunningAppGroup& g = kv.second;
        std::string low = to_lower_ascii(g.exe_name);
        if (low == "explorer.exe" || low == "dwm.exe" || low == "sihost.exe") continue;
        bool builtin_ess = is_builtin_essential_exe(low) || (custom_set.count(low) > 0);
        g.is_meeting_app = is_meeting_exe(low);
        g.is_essential = builtin_ess || (protect_meetings_strict && g.is_meeting_app);

        // Include visible desktop apps OR large essential apps (> 25 MB)
        if (g.has_visible_window || (g.is_essential && g.working_set_bytes >= 25ULL * 1024 * 1024)) {
            result.push_back(std::move(g));
        }
    }

    std::sort(result.begin(), result.end(), [](const RunningAppGroup& a, const RunningAppGroup& b) {
        return a.working_set_bytes > b.working_set_bytes;
    });
    return result;
}

SpeedUpPlanResult sample_and_plan_speed_up(
    double sample_seconds,
    const std::vector<std::string>& kept_exes,
    const std::vector<std::string>& custom_essential_exes
) {
    auto before = collect_raw_processes();
    DWORD sleep_ms = sample_seconds > 0.05 ? static_cast<DWORD>(sample_seconds * 1000.0) : 50;
    Sleep(sleep_ms);
    auto after = collect_raw_processes();

    DWORD self_pid = GetCurrentProcessId();
    DWORD fg_pid = 0;
    if (HWND fg = GetForegroundWindow()) {
        GetWindowThreadProcessId(fg, &fg_pid);
    }

    std::unordered_set<std::string> kept_set;
    for (const auto& k : kept_exes) kept_set.insert(to_lower_ascii(k));
    std::unordered_set<std::string> custom_ess;
    for (const auto& e : custom_essential_exes) custom_ess.insert(to_lower_ascii(e));

    SpeedUpPlanResult plan;

    // 1. Safe non-disruptive essential slimming: idle WeChatAppEx.exe mini-program containers
    uint64_t appex_mem = 0;
    std::vector<uint32_t> appex_pids;
    bool appex_busy = false;
    for (const auto& kv : after) {
        const auto& n = kv.second;
        if (n.exe_lower == "wechatappex.exe") {
            appex_mem += n.working_set;
            appex_pids.push_back(n.pid);
            auto bit = before.find(n.pid);
            if (bit != before.end()) {
                uint64_t cpu_delta = n.cpu_100ns > bit->second.cpu_100ns ? (n.cpu_100ns - bit->second.cpu_100ns) : 0;
                uint64_t io_delta = n.disk_io_bytes > bit->second.disk_io_bytes ? (n.disk_io_bytes - bit->second.disk_io_bytes) : 0;
                if (cpu_delta > 250000 || io_delta > 65536 || n.pid == fg_pid) appex_busy = true;
            }
        }
    }
    if (!appex_pids.empty() && !appex_busy && appex_mem >= 50ULL * 1024 * 1024) {
        plan.candidates.push_back({
            "bloat:wechatappex",
            "闲置小程序容器 (WeChatAppEx)",
            "常驻无感瘦身 · 不影响微信主程序与消息收发",
            appex_mem,
            appex_pids,
            true
        });
        plan.preselected_bytes += appex_mem;
    }

    // 2. Orphaned background node / headless browser / tool processes whose parent no longer exists
    for (const auto& kv : after) {
        const auto& n = kv.second;
        if (n.pid == self_pid || n.pid == fg_pid) continue;
        if (n.has_visible_window) continue;
        if (is_builtin_essential_exe(n.exe_lower) || custom_ess.count(n.exe_lower) || kept_set.count(n.exe_lower)) continue;
        if (is_coding_agent_or_shell_exe(n.exe_lower)) {
            plan.protected_summaries.push_back(n.exe_name + " (终端/AI智能体保护)");
            continue;
        }
        bool is_orphan_tool_exe = (n.exe_lower == "node.exe" || n.exe_lower == "msedgewebview2.exe");
        if (!is_orphan_tool_exe || n.working_set < 120ULL * 1024 * 1024) continue;
        // Must have dead parent (true orphan) and zero CPU + zero Disk I/O during sample window
        if (n.ppid != 0 && after.find(n.ppid) != after.end()) continue;

        auto bit = before.find(n.pid);
        if (bit == before.end()) continue;
        uint64_t cpu_delta = n.cpu_100ns > bit->second.cpu_100ns ? (n.cpu_100ns - bit->second.cpu_100ns) : 0;
        uint64_t io_delta = n.disk_io_bytes > bit->second.disk_io_bytes ? (n.disk_io_bytes - bit->second.disk_io_bytes) : 0;
        if (cpu_delta > 100000 || io_delta > 32768) {
            plan.protected_summaries.push_back(n.exe_name + " (正在占用 CPU 或读写磁盘)");
            continue;
        }
        plan.candidates.push_back({
            "orphan:" + std::to_string(n.pid),
            "无主后台服务 " + n.exe_name + " (PID " + std::to_string(n.pid) + ")",
            "父进程已退出且采样期 0 CPU / 0 磁盘读写",
            n.working_set,
            {n.pid},
            true
        });
        plan.preselected_bytes += n.working_set;
    }

    return plan;
}

int close_explorer_folder_windows() {
    int closed = 0;
    EnumWindows([](HWND hwnd, LPARAM lp) -> BOOL {
        if (!IsWindowVisible(hwnd)) return TRUE;
        wchar_t cls[64] = {};
        GetClassNameW(hwnd, cls, 63);
        if (std::wcscmp(cls, L"CabinetWClass") == 0 || std::wcscmp(cls, L"ExploreWClass") == 0) {
            PostMessageW(hwnd, WM_CLOSE, 0, 0);
            ++(*reinterpret_cast<int*>(lp));
        }
        return TRUE;
    }, reinterpret_cast<LPARAM>(&closed));
    return closed;
}

int terminate_pid_list(const std::vector<uint32_t>& pids) {
    DWORD self_pid = GetCurrentProcessId();
    int count = 0;
    for (uint32_t pid : pids) {
        if (pid == 0 || pid == 4 || pid == self_pid) continue;
        HANDLE hp = OpenProcess(PROCESS_TERMINATE, FALSE, pid);
        if (hp) {
            if (TerminateProcess(hp, 0)) ++count;
            CloseHandle(hp);
        }
    }
    return count;
}

CleanupExecutionSummary quit_app_groups(
    const std::vector<RunningAppGroup>& targets,
    bool force_terminate,
    bool also_close_explorer_windows
) {
    CleanupExecutionSummary sum{};
    auto before_mem = capture_system_memory();

    std::unordered_set<uint32_t> target_pids;
    for (const auto& g : targets) {
        if (g.is_essential) continue;
        ++sum.closed_apps;
        for (uint32_t pid : g.pids) target_pids.insert(pid);
    }

    if (!target_pids.empty() && !force_terminate) {
        EnumWindows([](HWND hwnd, LPARAM lp) -> BOOL {
            if (!IsWindowVisible(hwnd)) return TRUE;
            DWORD pid = 0;
            GetWindowThreadProcessId(hwnd, &pid);
            auto* set_ptr = reinterpret_cast<std::unordered_set<uint32_t>*>(lp);
            if (set_ptr->count(pid) > 0) {
                PostMessageW(hwnd, WM_CLOSE, 0, 0);
            }
            return TRUE;
        }, reinterpret_cast<LPARAM>(&target_pids));
        Sleep(750);
    }

    if (force_terminate) {
        std::vector<uint32_t> vec(target_pids.begin(), target_pids.end());
        sum.terminated_processes += terminate_pid_list(vec);
    } else {
        // Sweep remaining background helper processes whose main window already closed
        std::vector<uint32_t> remaining;
        for (uint32_t pid : target_pids) {
            HANDLE hp = OpenProcess(SYNCHRONIZE, FALSE, pid);
            if (hp) {
                if (WaitForSingleObject(hp, 0) == WAIT_TIMEOUT) {
                    remaining.push_back(pid);
                }
                CloseHandle(hp);
            }
        }
        // Only terminate if top-level window for that PID is already gone
        std::unordered_set<uint32_t> still_visible;
        EnumWindows([](HWND hwnd, LPARAM lp) -> BOOL {
            if (!IsWindowVisible(hwnd)) return TRUE;
            DWORD pid = 0;
            GetWindowThreadProcessId(hwnd, &pid);
            reinterpret_cast<std::unordered_set<uint32_t>*>(lp)->insert(pid);
            return TRUE;
        }, reinterpret_cast<LPARAM>(&still_visible));

        std::vector<uint32_t> sweep_list;
        for (uint32_t pid : remaining) {
            if (still_visible.count(pid) == 0) sweep_list.push_back(pid);
        }
        sum.terminated_processes += terminate_pid_list(sweep_list);
    }

    if (also_close_explorer_windows) {
        sum.closed_explorer_windows = close_explorer_folder_windows();
    }

    Sleep(150);
    auto after_mem = capture_system_memory();
    if (before_mem.used_phys_bytes > after_mem.used_phys_bytes) {
        sum.freed_bytes = before_mem.used_phys_bytes - after_mem.used_phys_bytes;
    }
    return sum;
}

static std::string join_csv(const std::vector<std::string>& items) {
    std::ostringstream oss;
    for (size_t i = 0; i < items.size(); ++i) {
        if (i > 0) oss << ";";
        oss << items[i];
    }
    return oss.str();
}

static std::vector<std::string> split_csv(const std::string& s) {
    std::vector<std::string> out;
    std::istringstream iss(s);
    std::string tok;
    while (std::getline(iss, tok, ';')) {
        std::string t = trim_utf8(tok);
        if (!t.empty()) out.push_back(t);
    }
    return out;
}

AppConfig load_app_config() {
    AppConfig cfg{};
    fs::path p = u8path_safe(default_config_dir()) / L"config.ini";
    std::ifstream ifs(p, std::ios::binary);
    if (!ifs) return cfg;

    std::string line;
    while (std::getline(ifs, line)) {
        if (!line.empty() && line.back() == '\r') line.pop_back();
        auto eq = line.find('=');
        if (eq == std::string::npos) continue;
        std::string k = trim_utf8(line.substr(0, eq));
        std::string v = trim_utf8(line.substr(eq + 1));
        if (k == "keep_selected_mode") cfg.keep_selected_mode = (v == "1");
        else if (k == "close_explorer_windows") cfg.close_explorer_windows = (v == "1");
        else if (k == "force_quit") cfg.force_quit = (v == "1");
        else if (k == "clean_hotkey_enabled") cfg.clean_hotkey_enabled = (v == "1");
        else if (k == "screenshot_hotkeys_enabled") cfg.screenshot_hotkeys_enabled = (v == "1");
        else if (k == "quality_preset") cfg.quality_preset = (v == "1") ? 1 : 0;
        else if (k == "capture_system_audio") cfg.capture_system_audio = (v == "1");
        else if (k == "capture_microphone") cfg.capture_microphone = (v == "1");
        else if (k == "auto_transcribe") cfg.auto_transcribe = (v == "1");
        else if (k == "session_folder_name") cfg.session_folder_name = v;
        else if (k == "custom_round_name") cfg.custom_round_name = v;
        else if (k == "kept_exes") cfg.kept_exes = split_csv(v);
        else if (k == "custom_essential_exes") cfg.custom_essential_exes = split_csv(v);
    }
    return cfg;
}

bool save_app_config(const AppConfig& cfg) {
    fs::path dir = u8path_safe(default_config_dir());
    std::error_code ec;
    fs::create_directories(dir, ec);
    fs::path p = dir / L"config.ini";
    std::ofstream ofs(p, std::ios::binary | std::ios::trunc);
    if (!ofs) return false;

    ofs << "keep_selected_mode=" << (cfg.keep_selected_mode ? 1 : 0) << "\n"
        << "close_explorer_windows=" << (cfg.close_explorer_windows ? 1 : 0) << "\n"
        << "force_quit=" << (cfg.force_quit ? 1 : 0) << "\n"
        << "clean_hotkey_enabled=" << (cfg.clean_hotkey_enabled ? 1 : 0) << "\n"
        << "screenshot_hotkeys_enabled=" << (cfg.screenshot_hotkeys_enabled ? 1 : 0) << "\n"
        << "quality_preset=" << cfg.quality_preset << "\n"
        << "capture_system_audio=" << (cfg.capture_system_audio ? 1 : 0) << "\n"
        << "capture_microphone=" << (cfg.capture_microphone ? 1 : 0) << "\n"
        << "auto_transcribe=" << (cfg.auto_transcribe ? 1 : 0) << "\n"
        << "session_folder_name=" << cfg.session_folder_name << "\n"
        << "custom_round_name=" << cfg.custom_round_name << "\n"
        << "kept_exes=" << join_csv(cfg.kept_exes) << "\n"
        << "custom_essential_exes=" << join_csv(cfg.custom_essential_exes) << "\n";
    return ofs.good();
}

} // namespace cq
