#include "core.hpp"
#include "media.hpp"

#include <windows.h>
#include <commctrl.h>
#include <shellapi.h>
#include <objidl.h>
#include <algorithm>
namespace Gdiplus {
    using std::min;
    using std::max;
}
#include <gdiplus.h>

#include <atomic>
#include <cstdio>
#include <fstream>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <unordered_set>
#include <vector>

#pragma comment(lib, "comctl32.lib")

namespace {

constexpr UINT WM_TRAYICON       = WM_APP + 10;
constexpr UINT WM_ASYNC_BANNER   = WM_APP + 11;
constexpr UINT WM_ASYNC_DONE_ASR = WM_APP + 12;
constexpr UINT WM_ASYNC_SPEEDUP  = WM_APP + 13;
constexpr UINT WM_SHOW_EXISTING  = WM_APP + 14;

constexpr int IDI_APP_ICON = 101;

enum CtrlId : int {
    IDC_BTN_HEADER_SHOT = 1001,
    IDC_BTN_HEADER_REFRESH,
    IDC_BTN_HEADER_TRAY,
    IDC_BTN_SPEEDUP,
    IDC_TAB_CLEANER,
    IDC_TAB_RECORDER,

    // Cleaner controls
    IDC_RAD_MODE_KEEP,
    IDC_RAD_MODE_QUIT,
    IDC_BTN_KEEP_ALL,
    IDC_BTN_CLEAR_ALL,
    IDC_LIST_APPS,
    IDC_CHK_EXPLORER,
    IDC_CHK_FORCE,
    IDC_BTN_RUN_CLEAN,

    // Recorder controls
    IDC_BTN_INSTALL_ASR,
    IDC_BTN_TEST_5S,
    IDC_BTN_OPEN_TEST_DIR,
    IDC_BTN_SHOT_AREA,
    IDC_BTN_SHOT_FULL,
    IDC_BTN_OPEN_SHOT_DIR,
    IDC_EDIT_FOLDER,
    IDC_EDIT_ROUND,
    IDC_BTN_OPEN_CUR_DIR,
    IDC_COMBO_QUALITY,
    IDC_CHK_SYS_AUDIO,
    IDC_CHK_MIC_AUDIO,
    IDC_CHK_AUTO_ASR,
    IDC_BTN_TOGGLE_REC,
    IDC_LIST_RECS,
    IDC_BTN_OPEN_MD,
    IDC_BTN_RUN_MD,
    IDC_BTN_PLAY_VID,
    IDC_BTN_OPEN_ROOT_DIR,

    // Tray menu commands
    IDM_TRAY_SHOW = 2001,
    IDM_TRAY_SPEEDUP,
    IDM_TRAY_SHOT_AREA,
    IDM_TRAY_SHOT_FULL,
    IDM_TRAY_TOGGLE_REC,
    IDM_TRAY_EXIT
};

enum HotkeyId : int {
    HK_CLEANUP = 1,
    HK_SHOT_AREA = 2,
    HK_SHOT_FULL = 3
};

struct AppUiState {
    HWND hwnd = nullptr;
    HFONT font_regular = nullptr;
    HFONT font_bold = nullptr;
    HFONT font_small = nullptr;
    HICON app_icon = nullptr;
    UINT dpi = 96;

    int active_tab = 0; // 0 = Cleaner, 1 = Recorder
    bool syncing_list = false;
    bool is_installing_asr = false;
    bool is_transcribing = false;
    bool is_planning_speedup = false;
    bool active_rec_is_test = false;
    int self_test_countdown_ticks = 0;

    cq::AppConfig cfg;
    cq::SystemMemorySnapshot mem_snap;
    std::vector<cq::RunningAppGroup> manageable_apps;
    std::vector<cq::RunningAppGroup> essential_apps;
    std::unordered_set<std::string> checked_exes;

    cq::WindowsInterviewRecorder recorder;
    std::string active_session_dir;
    std::string active_session_prefix;
    std::vector<cq::CapturedInterviewSnapshot> active_snapshots;
    std::vector<cq::RecordedInterviewItem> recent_recs;

    std::mutex banner_mu;
    std::string banner_text = "就绪 · 快捷键：清理 Ctrl+Alt+K | 框选截图 Ctrl+Alt+A | 静默快拍 Ctrl+Alt+S";

    // Control handles
    HWND btn_hdr_shot = nullptr;
    HWND btn_hdr_refresh = nullptr;
    HWND btn_hdr_tray = nullptr;
    HWND btn_speedup = nullptr;
    HWND btn_tab_cleaner = nullptr;
    HWND btn_tab_recorder = nullptr;

    std::vector<HWND> cleaner_ctrls;
    HWND rad_keep = nullptr, rad_quit = nullptr;
    HWND btn_keep_all = nullptr, btn_clear_all = nullptr;
    HWND list_apps = nullptr;
    HWND lbl_essentials = nullptr;
    HWND chk_explorer = nullptr, chk_force = nullptr;
    HWND btn_run_clean = nullptr;

    std::vector<HWND> recorder_ctrls;
    HWND lbl_asr_status = nullptr;
    HWND btn_install_asr = nullptr;
    HWND btn_test_5s = nullptr, btn_open_test = nullptr;
    HWND lbl_shot_tip = nullptr;
    HWND btn_shot_area = nullptr, btn_shot_full = nullptr, btn_open_shot = nullptr;
    HWND lbl_folder = nullptr, edit_folder = nullptr, edit_round = nullptr, btn_open_cur = nullptr;
    HWND lbl_preview = nullptr;
    HWND combo_quality = nullptr;
    HWND chk_sys_audio = nullptr, chk_mic_audio = nullptr, chk_auto_asr = nullptr;
    HWND btn_toggle_rec = nullptr;
    HWND list_recs = nullptr;
    HWND btn_open_md = nullptr, btn_run_md = nullptr, btn_play_vid = nullptr, btn_open_root = nullptr;

    HWND lbl_banner = nullptr;

    int sc(int px) const {
        return MulDiv(px, static_cast<int>(dpi), 96);
    }
};

static AppUiState* g_ui = nullptr;

static std::string to_lower_str(std::string s) {
    for (char& c : s) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    return s;
}

static void set_banner(AppUiState* ui, const std::string& msg) {
    if (!ui) return;
    {
        std::lock_guard<std::mutex> lk(ui->banner_mu);
        ui->banner_text = msg;
    }
    if (ui->lbl_banner) {
        SetWindowTextW(ui->lbl_banner, cq::utf8_to_wide(msg).c_str());
    }
}

static void post_banner_async(AppUiState* ui, const std::string& msg) {
    if (!ui || !ui->hwnd) return;
    {
        std::lock_guard<std::mutex> lk(ui->banner_mu);
        ui->banner_text = msg;
    }
    PostMessageW(ui->hwnd, WM_ASYNC_BANNER, 0, 0);
}

static std::string get_window_utf8(HWND h) {
    if (!h) return "";
    int len = GetWindowTextLengthW(h);
    if (len <= 0) return "";
    std::wstring w(static_cast<size_t>(len), L'\0');
    GetWindowTextW(h, w.data(), len + 1);
    return cq::wide_to_utf8(w);
}

static void update_clean_button_caption(AppUiState* ui) {
    if (!ui || !ui->btn_run_clean) return;
    size_t quit_cnt = 0;
    uint64_t quit_bytes = 0;
    size_t kept_cnt = 0;
    for (const auto& app : ui->manageable_apps) {
        std::string low = to_lower_str(app.exe_name);
        bool ticked = ui->checked_exes.count(low) > 0;
        bool will_quit = ui->cfg.keep_selected_mode ? !ticked : ticked;
        if (will_quit) {
            ++quit_cnt;
            quit_bytes += app.working_set_bytes;
        } else {
            ++kept_cnt;
        }
    }
    std::ostringstream oss;
    if (ui->cfg.keep_selected_mode) {
        oss << "保留 " << kept_cnt << " 个 · 关闭其余 " << quit_cnt
            << " 个应用 · 预计释放 " << cq::format_bytes(quit_bytes) << "  (Ctrl+Alt+K)";
    } else {
        oss << "退出已勾选的 " << quit_cnt << " 个应用 · 预计释放 "
            << cq::format_bytes(quit_bytes) << "  (Ctrl+Alt+K)";
    }
    SetWindowTextW(ui->btn_run_clean, cq::utf8_to_wide(oss.str()).c_str());
    InvalidateRect(ui->btn_run_clean, nullptr, FALSE);
}

static void refresh_apps_list(AppUiState* ui) {
    if (!ui) return;
    ui->mem_snap = cq::capture_system_memory();
    auto all = cq::scan_running_apps(ui->cfg.custom_essential_exes, ui->recorder.is_recording());

    ui->manageable_apps.clear();
    ui->essential_apps.clear();
    uint64_t ess_bytes = 0;
    for (auto& g : all) {
        if (g.is_essential) {
            ess_bytes += g.working_set_bytes;
            ui->essential_apps.push_back(std::move(g));
        } else {
            ui->manageable_apps.push_back(std::move(g));
        }
    }

    if (ui->cfg.keep_selected_mode && ui->checked_exes.empty() && !ui->cfg.kept_exes.empty()) {
        for (const auto& k : ui->cfg.kept_exes) ui->checked_exes.insert(to_lower_str(k));
    }

    ui->syncing_list = true;
    ListView_DeleteAllItems(ui->list_apps);
    for (size_t i = 0; i < ui->manageable_apps.size(); ++i) {
        const auto& app = ui->manageable_apps[i];
        std::wstring wname = cq::utf8_to_wide(app.name + " (" + app.exe_name + ")");
        LVITEMW lvi{};
        lvi.mask = LVIF_TEXT;
        lvi.iItem = static_cast<int>(i);
        lvi.pszText = wname.data();
        ListView_InsertItem(ui->list_apps, &lvi);

        std::wstring wmem = cq::utf8_to_wide(cq::format_bytes(app.working_set_bytes));
        ListView_SetItemText(ui->list_apps, static_cast<int>(i), 1, wmem.data());

        std::wstring wcnt = cq::utf8_to_wide(std::to_string(app.process_count) + " 进程");
        ListView_SetItemText(ui->list_apps, static_cast<int>(i), 2, wcnt.data());

        std::string low = to_lower_str(app.exe_name);
        bool ticked = ui->checked_exes.count(low) > 0;
        ListView_SetCheckState(ui->list_apps, static_cast<int>(i), ticked ? TRUE : FALSE);

        bool will_quit = ui->cfg.keep_selected_mode ? !ticked : ticked;
        std::wstring wst = cq::utf8_to_wide(will_quit ? "待关闭" : "保留");
        ListView_SetItemText(ui->list_apps, static_cast<int>(i), 3, wst.data());
    }
    ui->syncing_list = false;

    if (ui->lbl_essentials) {
        std::ostringstream ess;
        ess << "🛡 基础常驻与会议软件保护中 (" << ui->essential_apps.size() << " 组 · "
            << cq::format_bytes(ess_bytes) << ")：";
        for (size_t i = 0; i < std::min<size_t>(5, ui->essential_apps.size()); ++i) {
            if (i > 0) ess << "、";
            ess << ui->essential_apps[i].name;
        }
        if (ui->essential_apps.size() > 5) ess << " 等";
        SetWindowTextW(ui->lbl_essentials, cq::utf8_to_wide(ess.str()).c_str());
    }

    update_clean_button_caption(ui);
    InvalidateRect(ui->hwnd, nullptr, FALSE);
}

static void update_archive_preview(AppUiState* ui) {
    if (!ui || !ui->lbl_preview) return;
    ui->cfg.session_folder_name = get_window_utf8(ui->edit_folder);
    ui->cfg.custom_round_name = get_window_utf8(ui->edit_round);
    cq::save_app_config(ui->cfg);

    auto target = cq::resolve_formal_session_directory(
        cq::default_output_root_dir(),
        ui->cfg.session_folder_name,
        ui->cfg.custom_round_name
    );
    std::string txt = "下次保存：" + target.folder_label + "\\" + target.file_prefix +
                      "_时间.mp4 + .md（5秒试录单独存入「测试\\」）";
    SetWindowTextW(ui->lbl_preview, cq::utf8_to_wide(txt).c_str());

    std::wstring cue = cq::utf8_to_wide("自动" + target.auto_round_label);
    SendMessageW(ui->edit_round, EM_SETCUEBANNER, TRUE, reinterpret_cast<LPARAM>(cue.c_str()));
}

static void refresh_asr_engine_status(AppUiState* ui) {
    if (!ui || !ui->lbl_asr_status) return;
    bool ready = cq::has_local_sensevoice_engine();
    if (ready) {
        SetWindowTextW(ui->lbl_asr_status,
            L"转写引擎：SenseVoiceSmall 离线大模型 (中英高精 · 录制期 0 驻留 · 已就绪)");
        if (ui->btn_install_asr) ShowWindow(ui->btn_install_asr, SW_HIDE);
    } else {
        SetWindowTextW(ui->lbl_asr_status,
            ui->is_installing_asr
                ? L"转写引擎：正在自动下载配置 SenseVoiceSmall 离线大模型…"
                : L"转写引擎：未配置离线模型（点右侧一键自动部署至本地 · 0 驻留内存）");
        if (ui->btn_install_asr && ui->active_tab == 1) {
            ShowWindow(ui->btn_install_asr, SW_SHOW);
            EnableWindow(ui->btn_install_asr, ui->is_installing_asr ? FALSE : TRUE);
        }
    }
}

static void refresh_recent_recordings(AppUiState* ui) {
    if (!ui || !ui->list_recs) return;
    ui->recent_recs = cq::collect_formal_recordings(cq::default_output_root_dir(), 15);
    ListView_DeleteAllItems(ui->list_recs);
    for (size_t i = 0; i < ui->recent_recs.size(); ++i) {
        const auto& r = ui->recent_recs[i];
        std::wstring wfolder = cq::utf8_to_wide(r.folder_name.empty() ? "根目录" : r.folder_name);
        LVITEMW lvi{};
        lvi.mask = LVIF_TEXT;
        lvi.iItem = static_cast<int>(i);
        lvi.pszText = wfolder.data();
        ListView_InsertItem(ui->list_recs, &lvi);

        std::wstring wname = cq::utf8_to_wide(r.display_name);
        ListView_SetItemText(ui->list_recs, static_cast<int>(i), 1, wname.data());

        std::wstring wsz = cq::utf8_to_wide(cq::format_bytes(r.file_size_bytes));
        ListView_SetItemText(ui->list_recs, static_cast<int>(i), 2, wsz.data());

        std::string st = !r.transcript_path.empty()
            ? "已生成双角色 .md"
            : (!r.roles_audio_path.empty() ? "可转文字" : "仅视频");
        std::wstring wst = cq::utf8_to_wide(st);
        ListView_SetItemText(ui->list_recs, static_cast<int>(i), 3, wst.data());
    }
}

static void switch_workspace_tab(AppUiState* ui, int tab) {
    if (!ui) return;
    ui->active_tab = tab;
    for (HWND h : ui->cleaner_ctrls) ShowWindow(h, tab == 0 ? SW_SHOW : SW_HIDE);
    for (HWND h : ui->recorder_ctrls) ShowWindow(h, tab == 1 ? SW_SHOW : SW_HIDE);
    if (tab == 1) {
        refresh_asr_engine_status(ui);
        update_archive_preview(ui);
        refresh_recent_recordings(ui);
    } else {
        if (ui->btn_install_asr) ShowWindow(ui->btn_install_asr, SW_HIDE);
        refresh_apps_list(ui);
    }
    InvalidateRect(ui->btn_tab_cleaner, nullptr, FALSE);
    InvalidateRect(ui->btn_tab_recorder, nullptr, FALSE);
    InvalidateRect(ui->hwnd, nullptr, FALSE);
}

static void open_path_in_shell(const std::string& utf8_path, bool create_dir_if_needed = false) {
    namespace fs = std::filesystem;
    fs::path p = cq::u8path_safe(utf8_path);
    if (create_dir_if_needed) {
        std::error_code ec;
        fs::create_directories(p, ec);
    }
    ShellExecuteW(nullptr, L"open", p.wstring().c_str(), nullptr, nullptr, SW_SHOWNORMAL);
}

static void do_quick_screenshot(AppUiState* ui, cq::QuickScreenshotMode mode, bool hide_window_first) {
    if (!ui) return;
    bool rec = ui->recorder.is_recording() && !ui->active_rec_is_test;
    int elapsed = rec ? ui->recorder.elapsed_seconds() : -1;
    auto target = cq::resolve_screenshot_output_path(
        cq::default_output_root_dir(),
        ui->cfg.session_folder_name,
        ui->cfg.custom_round_name,
        rec ? ui->active_session_dir : "",
        rec ? ui->active_session_prefix : "",
        elapsed,
        mode
    );

    bool was_visible = hide_window_first && IsWindowVisible(ui->hwnd);
    if (was_visible) {
        ShowWindow(ui->hwnd, SW_HIDE);
        Sleep(160);
    }

    bool ok = (mode == cq::QuickScreenshotMode::InteractiveArea)
        ? cq::capture_interactive_region_png(target.file_path, true)
        : cq::capture_silent_fullscreen_png(target.file_path, true);

    if (was_visible) {
        ShowWindow(ui->hwnd, SW_SHOW);
        SetForegroundWindow(ui->hwnd);
    }

    if (ok) {
        std::string label = (mode == cq::QuickScreenshotMode::InteractiveArea) ? "框选截图" : "静默快拍";
        if (rec) {
            ui->active_snapshots.push_back({elapsed, label, target.file_path});
        }
        std::string fn = cq::wide_to_utf8(cq::u8path_safe(target.file_path).filename().wstring());
        set_banner(ui, "已" + label + "并复制到剪贴板 (Ctrl+V 可直接粘贴)：" + target.folder_label + "\\截图\\" + fn);
    }
}

static void trigger_async_transcription(
    AppUiState* ui,
    const std::string& roles_wav,
    const std::string& video_mp4,
    const std::string& out_md,
    const std::vector<cq::CapturedInterviewSnapshot>& shots
) {
    if (!ui || ui->is_transcribing) return;
    if (!cq::has_local_sensevoice_engine()) {
        set_banner(ui, "录像已保存；如需生成双角色逐字稿，请先点击「一键配置高精模型」");
        return;
    }
    ui->is_transcribing = true;
    std::thread([ui, roles_wav, video_mp4, out_md, shots]() {
        std::string err;
        bool ok = cq::transcribe_roles_wav_to_markdown(
            roles_wav,
            video_mp4,
            out_md,
            shots,
            [ui](const std::string& prog) { post_banner_async(ui, prog); },
            &err
        );
        if (ok) {
            std::string fn = cq::wide_to_utf8(cq::u8path_safe(out_md).filename().wstring());
            post_banner_async(ui, "已生成双角色逐字稿：" + fn);
        } else {
            post_banner_async(ui, "逐字稿生成未完成：" + err);
        }
        PostMessageW(ui->hwnd, WM_ASYNC_DONE_ASR, 0, 0);
    }).detach();
}

static void stop_interview_recording(AppUiState* ui) {
    if (!ui || !ui->recorder.is_recording()) return;
    std::string vid = ui->recorder.video_path();
    std::string roles = ui->recorder.roles_wav_path();
    bool was_test = ui->active_rec_is_test;
    auto shots = ui->active_snapshots;

    set_banner(ui, "正在安全封装保存面试录像与双声道音轨…");
    ui->recorder.stop();
    SetThreadExecutionState(ES_CONTINUOUS);

    ui->active_rec_is_test = false;
    ui->self_test_countdown_ticks = 0;
    ui->active_session_dir.clear();
    ui->active_session_prefix.clear();
    ui->active_snapshots.clear();

    if (!was_test && !ui->cfg.custom_round_name.empty()) {
        ui->cfg.custom_round_name.clear();
        SetWindowTextW(ui->edit_round, L"");
        cq::save_app_config(ui->cfg);
    }

    update_archive_preview(ui);
    refresh_recent_recordings(ui);
    SetWindowTextW(ui->btn_toggle_rec, L"⏺  立即开始轻量面试录屏");
    InvalidateRect(ui->btn_toggle_rec, nullptr, FALSE);

    std::error_code ec;
    uint64_t sz = static_cast<uint64_t>(std::filesystem::file_size(cq::u8path_safe(vid), ec));
    std::string fn = cq::wide_to_utf8(cq::u8path_safe(vid).filename().wstring());
    set_banner(ui, "录像已保存：" + fn + " (" + cq::format_bytes(sz) + ")" + (was_test ? " [位于 测试\\ 目录]" : ""));

    if (ui->cfg.auto_transcribe && !roles.empty() && std::filesystem::exists(cq::u8path_safe(roles), ec)) {
        auto md_p = cq::u8path_safe(vid).replace_extension(L".md");
        trigger_async_transcription(ui, roles, vid, cq::path_to_utf8(md_p), shots);
    }
}

static void start_interview_recording(AppUiState* ui, bool is_test) {
    if (!ui || ui->recorder.is_recording()) return;
    ui->cfg.session_folder_name = get_window_utf8(ui->edit_folder);
    ui->cfg.custom_round_name = get_window_utf8(ui->edit_round);
    cq::save_app_config(ui->cfg);

    namespace fs = std::filesystem;
    fs::path session_dir;
    std::string prefix;
    std::string folder_label;

    if (is_test) {
        session_dir = cq::u8path_safe(cq::default_output_root_dir()) / cq::utf8_to_wide(cq::kTestSubfolderName);
        prefix = "试录";
        folder_label = cq::kTestSubfolderName;
    } else {
        auto resolved = cq::resolve_formal_session_directory(
            cq::default_output_root_dir(),
            ui->cfg.session_folder_name,
            ui->cfg.custom_round_name
        );
        session_dir = cq::u8path_safe(resolved.folder_path);
        prefix = resolved.file_prefix;
        folder_label = resolved.folder_label;
    }

    std::error_code ec;
    fs::create_directories(session_dir / L".tracks", ec);

    std::string stamp = cq::current_timestamp_for_filename();
    std::string base = prefix + "_" + stamp;
    fs::path vid_p = session_dir / cq::utf8_to_wide(base + ".mp4");
    fs::path roles_p = session_dir / L".tracks" / cq::utf8_to_wide(base + ".roles.wav");

    cq::RecorderStartOptions opts;
    opts.video_mp4_path = cq::path_to_utf8(vid_p);
    opts.roles_wav_path = cq::path_to_utf8(roles_p);
    opts.max_width = (ui->cfg.quality_preset == 1) ? 1920 : 1280;
    opts.fps = (ui->cfg.quality_preset == 1) ? 20 : 12;
    opts.video_bitrate = (ui->cfg.quality_preset == 1) ? 1800000 : 850000;
    opts.capture_system_audio = ui->cfg.capture_system_audio;
    opts.capture_microphone = ui->cfg.capture_microphone;

    std::string err;
    if (!ui->recorder.start(opts, &err)) {
        set_banner(ui, "启动录屏失败：" + err);
        return;
    }

    SetThreadExecutionState(ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED);
    ui->active_rec_is_test = is_test;
    ui->self_test_countdown_ticks = is_test ? 5 : 0;
    ui->active_session_dir = cq::path_to_utf8(session_dir);
    ui->active_session_prefix = prefix;
    ui->active_snapshots.clear();

    SetWindowTextW(ui->btn_toggle_rec, L"⏹  停止面试录制 · 00:00");
    InvalidateRect(ui->btn_toggle_rec, nullptr, FALSE);
    set_banner(ui, is_test
        ? "正在试录 5 秒（文件单独存入「测试\\」目录）…"
        : ("正在录制至「" + folder_label + "\\" + base + ".mp4」…"));
}

static void run_main_cleanup(AppUiState* ui) {
    if (!ui) return;
    std::vector<cq::RunningAppGroup> targets;
    ui->cfg.kept_exes.clear();
    for (const auto& app : ui->manageable_apps) {
        std::string low = to_lower_str(app.exe_name);
        bool ticked = ui->checked_exes.count(low) > 0;
        if (ui->cfg.keep_selected_mode && ticked) {
            ui->cfg.kept_exes.push_back(low);
        }
        bool will_quit = ui->cfg.keep_selected_mode ? !ticked : ticked;
        if (will_quit) targets.push_back(app);
    }
    cq::save_app_config(ui->cfg);

    if (targets.empty() && !ui->cfg.close_explorer_windows) {
        set_banner(ui, "当前没有待关闭的非常驻应用");
        return;
    }

    auto sum = cq::quit_app_groups(targets, ui->cfg.force_quit, ui->cfg.close_explorer_windows);
    refresh_apps_list(ui);

    std::ostringstream oss;
    oss << "清理完成：关闭 " << sum.closed_apps << " 个应用";
    if (sum.closed_explorer_windows > 0) oss << " · 关闭 " << sum.closed_explorer_windows << " 个文件夹窗口";
    if (sum.freed_bytes > 0) oss << " · 释放物理内存 " << cq::format_bytes(sum.freed_bytes);
    set_banner(ui, oss.str());
}

static void run_one_click_speedup(AppUiState* ui) {
    if (!ui || ui->is_planning_speedup) return;
    ui->is_planning_speedup = true;
    SetWindowTextW(ui->btn_speedup, L"⚡ 检测中…");
    InvalidateRect(ui->btn_speedup, nullptr, FALSE);
    set_banner(ui, "正在采样 2 秒 CPU 与磁盘 I/O 活动，识别无主残留与常驻膨胀子进程…");

    auto kept = ui->cfg.kept_exes;
    auto ess = ui->cfg.custom_essential_exes;
    std::thread([ui, kept, ess]() {
        auto before_mem = cq::capture_system_memory();
        auto plan = cq::sample_and_plan_speed_up(1.6, kept, ess);
        int stopped = 0;
        for (const auto& c : plan.candidates) {
            if (c.preselected) {
                stopped += cq::terminate_pid_list(c.pids);
            }
        }
        Sleep(250);
        auto after_mem = cq::capture_system_memory();
        uint64_t freed = before_mem.used_phys_bytes > after_mem.used_phys_bytes
            ? (before_mem.used_phys_bytes - after_mem.used_phys_bytes)
            : 0;

        std::ostringstream msg;
        if (stopped > 0) {
            msg << "⚡ 一键加速完成：安全回收 " << stopped << " 个无主/膨胀子进程";
            if (freed > 0) msg << " · 释放 " << cq::format_bytes(freed);
        } else {
            msg << "⚡ 一键加速检测完毕：当前所有后台进程均健康活跃，无需清理";
        }
        post_banner_async(ui, msg.str());
        PostMessageW(ui->hwnd, WM_ASYNC_SPEEDUP, 0, 0);
    }).detach();
}

static void draw_rounded_button_gdiplus(
    const DRAWITEMSTRUCT* dis,
    Gdiplus::Color top_c,
    Gdiplus::Color bot_c,
    bool with_orange_glow
) {
    Gdiplus::Graphics g(dis->hDC);
    g.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);

    RECT rc = dis->rcItem;
    float w = static_cast<float>(rc.right - rc.left);
    float h = static_cast<float>(rc.bottom - rc.top);
    bool pressed = (dis->itemState & ODS_SELECTED) != 0;

    // Clear parent background
    Gdiplus::SolidBrush bg_clear(with_orange_glow ? Gdiplus::Color(255, 255, 255) : Gdiplus::Color(244, 246, 250));
    g.FillRectangle(&bg_clear, 0.0f, 0.0f, w, h);

    auto make_capsule = [](float x, float y, float rw, float rh, float rad, Gdiplus::GraphicsPath& path) {
        float d = std::min({rad * 2.0f, rw, rh});
        path.AddArc(x, y, d, d, 180.0f, 90.0f);
        path.AddArc(x + rw - d, y, d, d, 270.0f, 90.0f);
        path.AddArc(x + rw - d, y + rh - d, d, d, 0.0f, 90.0f);
        path.AddArc(x, y + rh - d, d, d, 90.0f, 90.0f);
        path.CloseFigure();
    };

    float pad = with_orange_glow ? 3.0f : 1.5f;
    float bx = pad;
    float by = pad + (pressed ? 1.0f : 0.0f);
    float bw = w - pad * 2.0f;
    float bh = h - pad * 2.0f - (with_orange_glow ? 1.5f : 0.5f);
    float radius = with_orange_glow ? (bh * 0.5f) : 8.0f;

    // Drop shadow for tactile elevation
    if (!pressed) {
        Gdiplus::GraphicsPath sh_path;
        make_capsule(bx, by + (with_orange_glow ? 2.2f : 1.2f), bw, bh, radius, sh_path);
        Gdiplus::SolidBrush sh_brush(with_orange_glow
            ? Gdiplus::Color(96, 232, 102, 18)
            : Gdiplus::Color(42, 0, 0, 0));
        g.FillPath(&sh_brush, &sh_path);
    }

    Gdiplus::GraphicsPath body;
    make_capsule(bx, by, bw, bh, radius, body);
    Gdiplus::LinearGradientBrush grad(
        Gdiplus::PointF(bx, by),
        Gdiplus::PointF(bx, by + bh),
        top_c,
        bot_c
    );
    g.FillPath(&grad, &body);

    Gdiplus::Pen rim(Gdiplus::Color(95, 255, 255, 255), 1.0f);
    g.DrawPath(&rim, &body);

    wchar_t text[256] = {};
    GetWindowTextW(dis->hwndItem, text, 255);
    SetBkMode(dis->hDC, TRANSPARENT);
    SetTextColor(dis->hDC, RGB(255, 255, 255));
    RECT trc{
        static_cast<LONG>(bx),
        static_cast<LONG>(by),
        static_cast<LONG>(bx + bw),
        static_cast<LONG>(by + bh)
    };
    DrawTextW(dis->hDC, text, -1, &trc, DT_CENTER | DT_VCENTER | DT_SINGLELINE);
}

static void add_tray_icon(HWND hwnd, HICON icon) {
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(nid);
    nid.hWnd = hwnd;
    nid.uID = 1;
    nid.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
    nid.uCallbackMessage = WM_TRAYICON;
    nid.hIcon = icon;
    wcscpy_s(nid.szTip, L"CleanQuit 智能内存清理与面试录屏");
    Shell_NotifyIconW(NIM_ADD, &nid);
}

static void remove_tray_icon(HWND hwnd) {
    NOTIFYICONDATAW nid{};
    nid.cbSize = sizeof(nid);
    nid.hWnd = hwnd;
    nid.uID = 1;
    Shell_NotifyIconW(NIM_DELETE, &nid);
}

static void sync_hotkeys(AppUiState* ui) {
    if (!ui || !ui->hwnd) return;
    UnregisterHotKey(ui->hwnd, HK_CLEANUP);
    UnregisterHotKey(ui->hwnd, HK_SHOT_AREA);
    UnregisterHotKey(ui->hwnd, HK_SHOT_FULL);

    if (ui->cfg.clean_hotkey_enabled) {
        RegisterHotKey(ui->hwnd, HK_CLEANUP, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, 'K');
    }
    if (ui->cfg.screenshot_hotkeys_enabled) {
        RegisterHotKey(ui->hwnd, HK_SHOT_AREA, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, 'A');
        RegisterHotKey(ui->hwnd, HK_SHOT_FULL, MOD_CONTROL | MOD_ALT | MOD_NOREPEAT, 'S');
    }
}

static void create_child_controls(AppUiState* ui) {
    HINSTANCE hinst = GetModuleHandleW(nullptr);
    auto mk = [&](const wchar_t* cls, const wchar_t* txt, DWORD style, int x, int y, int w, int h, int id) -> HWND {
        HWND hw = CreateWindowExW(
            0, cls, txt, WS_CHILD | WS_VISIBLE | style,
            ui->sc(x), ui->sc(y), ui->sc(w), ui->sc(h),
            ui->hwnd, reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), hinst, nullptr
        );
        SendMessageW(hw, WM_SETFONT, reinterpret_cast<WPARAM>(ui->font_regular), TRUE);
        return hw;
    };

    // Header actions
    ui->btn_hdr_shot    = mk(L"BUTTON", L"截图", BS_PUSHBUTTON, 286, 14, 52, 26, IDC_BTN_HEADER_SHOT);
    ui->btn_hdr_refresh = mk(L"BUTTON", L"刷新", BS_PUSHBUTTON, 342, 14, 52, 26, IDC_BTN_HEADER_REFRESH);
    ui->btn_hdr_tray    = mk(L"BUTTON", L"托盘", BS_PUSHBUTTON, 398, 14, 52, 26, IDC_BTN_HEADER_TRAY);

    // Tactile elevated orange "⚡ 一键加速" inside memory card
    ui->btn_speedup = mk(L"BUTTON", L"⚡ 一键加速", BS_OWNERDRAW, 272, 55, 98, 30, IDC_BTN_SPEEDUP);
    SendMessageW(ui->btn_speedup, WM_SETFONT, reinterpret_cast<WPARAM>(ui->font_bold), TRUE);

    // Workspace tabs
    ui->btn_tab_cleaner  = mk(L"BUTTON", L"🧹 内存清理", BS_OWNERDRAW, 16, 132, 214, 32, IDC_TAB_CLEANER);
    ui->btn_tab_recorder = mk(L"BUTTON", L"🎙️ 面试录屏与截图", BS_OWNERDRAW, 236, 132, 214, 32, IDC_TAB_RECORDER);
    SendMessageW(ui->btn_tab_cleaner, WM_SETFONT, reinterpret_cast<WPARAM>(ui->font_bold), TRUE);
    SendMessageW(ui->btn_tab_recorder, WM_SETFONT, reinterpret_cast<WPARAM>(ui->font_bold), TRUE);

    // ---------------- Tab 0: Memory Cleaner ----------------
    ui->rad_keep = mk(L"BUTTON", L"选保留 · 关其余", BS_AUTORADIOBUTTON | WS_GROUP, 18, 174, 130, 24, IDC_RAD_MODE_KEEP);
    ui->rad_quit = mk(L"BUTTON", L"勾选退出", BS_AUTORADIOBUTTON, 154, 174, 96, 24, IDC_RAD_MODE_QUIT);
    SendMessageW(ui->cfg.keep_selected_mode ? ui->rad_keep : ui->rad_quit, BM_SETCHECK, BST_CHECKED, 0);

    ui->btn_keep_all  = mk(L"BUTTON", L"全选", BS_PUSHBUTTON, 338, 173, 52, 25, IDC_BTN_KEEP_ALL);
    ui->btn_clear_all = mk(L"BUTTON", L"全清", BS_PUSHBUTTON, 396, 173, 52, 25, IDC_BTN_CLEAR_ALL);

    ui->list_apps = CreateWindowExW(
        WS_EX_CLIENTEDGE, WC_LISTVIEWW, L"",
        WS_CHILD | WS_VISIBLE | LVS_REPORT | LVS_SINGLESEL | LVS_SHOWSELALWAYS,
        ui->sc(16), ui->sc(204), ui->sc(434), ui->sc(288),
        ui->hwnd, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_LIST_APPS)), hinst, nullptr
    );
    SendMessageW(ui->list_apps, WM_SETFONT, reinterpret_cast<WPARAM>(ui->font_regular), TRUE);
    ListView_SetExtendedListViewStyle(ui->list_apps, LVS_EX_CHECKBOXES | LVS_EX_FULLROWSELECT | LVS_EX_DOUBLEBUFFER | LVS_EX_GRIDLINES);

    auto add_col = [&](HWND lv, int idx, const wchar_t* title, int w) {
        LVCOLUMNW col{};
        col.mask = LVCF_TEXT | LVCF_WIDTH | LVCF_SUBITEM;
        col.pszText = const_cast<wchar_t*>(title);
        col.cx = ui->sc(w);
        col.iSubItem = idx;
        ListView_InsertColumn(lv, idx, &col);
    };
    add_col(ui->list_apps, 0, L"非常驻应用", 198);
    add_col(ui->list_apps, 1, L"物理内存", 82);
    add_col(ui->list_apps, 2, L"进程树", 68);
    add_col(ui->list_apps, 3, L"动作", 64);

    ui->lbl_essentials = mk(L"STATIC", L"🛡 基础常驻保护中…", SS_LEFTNOWORDWRAP, 18, 498, 430, 20, 0);
    SendMessageW(ui->lbl_essentials, WM_SETFONT, reinterpret_cast<WPARAM>(ui->font_small), TRUE);

    ui->chk_explorer = mk(L"BUTTON", L"同时关闭资源管理器文件夹窗口", BS_AUTOCHECKBOX, 18, 522, 224, 22, IDC_CHK_EXPLORER);
    ui->chk_force    = mk(L"BUTTON", L"强制结束进程 (跳过保存提示)", BS_AUTOCHECKBOX, 248, 522, 200, 22, IDC_CHK_FORCE);
    SendMessageW(ui->chk_explorer, BM_SETCHECK, ui->cfg.close_explorer_windows ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(ui->chk_force, BM_SETCHECK, ui->cfg.force_quit ? BST_CHECKED : BST_UNCHECKED, 0);

    ui->btn_run_clean = mk(L"BUTTON", L"一键清理非常驻应用 (Ctrl+Alt+K)", BS_OWNERDRAW, 16, 550, 434, 40, IDC_BTN_RUN_CLEAN);
    SendMessageW(ui->btn_run_clean, WM_SETFONT, reinterpret_cast<WPARAM>(ui->font_bold), TRUE);

    ui->cleaner_ctrls = {
        ui->rad_keep, ui->rad_quit, ui->btn_keep_all, ui->btn_clear_all,
        ui->list_apps, ui->lbl_essentials, ui->chk_explorer, ui->chk_force, ui->btn_run_clean
    };

    // ---------------- Tab 1: Interview Recorder & Quick Screenshot ----------------
    ui->lbl_asr_status  = mk(L"STATIC", L"转写引擎检测中…", SS_LEFTNOWORDWRAP, 18, 174, 316, 20, 0);
    SendMessageW(ui->lbl_asr_status, WM_SETFONT, reinterpret_cast<WPARAM>(ui->font_small), TRUE);
    ui->btn_install_asr = mk(L"BUTTON", L"一键配置高精模型", BS_PUSHBUTTON, 338, 170, 112, 25, IDC_BTN_INSTALL_ASR);

    ui->btn_test_5s       = mk(L"BUTTON", L"试录 5 秒", BS_PUSHBUTTON, 18, 198, 86, 26, IDC_BTN_TEST_5S);
    ui->btn_open_test     = mk(L"BUTTON", L"测试目录", BS_PUSHBUTTON, 108, 198, 76, 26, IDC_BTN_OPEN_TEST_DIR);
    ui->btn_shot_area     = mk(L"BUTTON", L"框选 Ctrl+Alt+A", BS_PUSHBUTTON, 192, 198, 102, 26, IDC_BTN_SHOT_AREA);
    ui->btn_shot_full     = mk(L"BUTTON", L"静默快拍 Ctrl+Alt+S", BS_PUSHBUTTON, 298, 198, 112, 26, IDC_BTN_SHOT_FULL);
    ui->btn_open_shot     = mk(L"BUTTON", L"图库", BS_PUSHBUTTON, 412, 198, 38, 26, IDC_BTN_OPEN_SHOT_DIR);
    for (HWND b : {ui->btn_test_5s, ui->btn_open_test, ui->btn_shot_area, ui->btn_shot_full, ui->btn_open_shot, ui->btn_install_asr}) {
        SendMessageW(b, WM_SETFONT, reinterpret_cast<WPARAM>(ui->font_small), TRUE);
    }

    ui->lbl_folder = mk(L"STATIC", L"归档目录：", SS_LEFT, 18, 234, 68, 22, 0);
    ui->edit_folder = CreateWindowExW(
        WS_EX_CLIENTEDGE, L"EDIT", cq::utf8_to_wide(ui->cfg.session_folder_name).c_str(),
        WS_CHILD | ES_AUTOHSCROLL,
        ui->sc(86), ui->sc(231), ui->sc(186), ui->sc(25),
        ui->hwnd, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_EDIT_FOLDER)), hinst, nullptr
    );
    SendMessageW(ui->edit_folder, WM_SETFONT, reinterpret_cast<WPARAM>(ui->font_regular), TRUE);
    SendMessageW(ui->edit_folder, EM_SETCUEBANNER, TRUE, reinterpret_cast<LPARAM>(L"大目录 (如：小米面试、蚂蚁面试)"));

    ui->edit_round = CreateWindowExW(
        WS_EX_CLIENTEDGE, L"EDIT", cq::utf8_to_wide(ui->cfg.custom_round_name).c_str(),
        WS_CHILD | ES_AUTOHSCROLL,
        ui->sc(278), ui->sc(231), ui->sc(108), ui->sc(25),
        ui->hwnd, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_EDIT_ROUND)), hinst, nullptr
    );
    SendMessageW(ui->edit_round, WM_SETFONT, reinterpret_cast<WPARAM>(ui->font_regular), TRUE);
    ui->btn_open_cur = mk(L"BUTTON", L"打开", BS_PUSHBUTTON, 392, 231, 58, 25, IDC_BTN_OPEN_CUR_DIR);

    ui->lbl_preview = mk(L"STATIC", L"下次保存预览…", SS_LEFTNOWORDWRAP, 18, 260, 432, 18, 0);
    SendMessageW(ui->lbl_preview, WM_SETFONT, reinterpret_cast<WPARAM>(ui->font_small), TRUE);

    ui->combo_quality = CreateWindowExW(
        0, L"COMBOBOX", L"",
        WS_CHILD | CBS_DROPDOWNLIST,
        ui->sc(18), ui->sc(282), ui->sc(432), ui->sc(120),
        ui->hwnd, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_COMBO_QUALITY)), hinst, nullptr
    );
    SendMessageW(ui->combo_quality, WM_SETFONT, reinterpret_cast<WPARAM>(ui->font_regular), TRUE);
    SendMessageW(ui->combo_quality, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"省流轻量档 (推荐 · 1280p 12帧 · 硬件 H.264 · CPU < 2% · ~350MB/h)"));
    SendMessageW(ui->combo_quality, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"清晰演示档 (1920p 20帧 · 适合手撕代码与全屏架构图共享 · ~750MB/h)"));
    SendMessageW(ui->combo_quality, CB_SETCURSEL, ui->cfg.quality_preset == 1 ? 1 : 0, 0);

    ui->chk_sys_audio = mk(L"BUTTON", L"录系统声音 (面试官)", BS_AUTOCHECKBOX, 18, 314, 150, 22, IDC_CHK_SYS_AUDIO);
    ui->chk_mic_audio = mk(L"BUTTON", L"录麦克风 (我)", BS_AUTOCHECKBOX, 174, 314, 110, 22, IDC_CHK_MIC_AUDIO);
    ui->chk_auto_asr  = mk(L"BUTTON", L"停录自动生成分角色 .md", BS_AUTOCHECKBOX, 288, 314, 162, 22, IDC_CHK_AUTO_ASR);
    SendMessageW(ui->chk_sys_audio, BM_SETCHECK, ui->cfg.capture_system_audio ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(ui->chk_mic_audio, BM_SETCHECK, ui->cfg.capture_microphone ? BST_CHECKED : BST_UNCHECKED, 0);
    SendMessageW(ui->chk_auto_asr, BM_SETCHECK, ui->cfg.auto_transcribe ? BST_CHECKED : BST_UNCHECKED, 0);

    ui->btn_toggle_rec = mk(L"BUTTON", L"⏺  立即开始轻量面试录屏", BS_OWNERDRAW, 16, 342, 434, 40, IDC_BTN_TOGGLE_REC);
    SendMessageW(ui->btn_toggle_rec, WM_SETFONT, reinterpret_cast<WPARAM>(ui->font_bold), TRUE);

    ui->list_recs = CreateWindowExW(
        WS_EX_CLIENTEDGE, WC_LISTVIEWW, L"",
        WS_CHILD | LVS_REPORT | LVS_SINGLESEL | LVS_SHOWSELALWAYS,
        ui->sc(16), ui->sc(390), ui->sc(434), ui->sc(162),
        ui->hwnd, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_LIST_RECS)), hinst, nullptr
    );
    SendMessageW(ui->list_recs, WM_SETFONT, reinterpret_cast<WPARAM>(ui->font_small), TRUE);
    ListView_SetExtendedListViewStyle(ui->list_recs, LVS_EX_FULLROWSELECT | LVS_EX_DOUBLEBUFFER | LVS_EX_GRIDLINES);
    add_col(ui->list_recs, 0, L"大目录", 86);
    add_col(ui->list_recs, 1, L"面试场次", 168);
    add_col(ui->list_recs, 2, L"大小", 66);
    add_col(ui->list_recs, 3, L"逐字稿状态", 96);

    ui->btn_open_md   = mk(L"BUTTON", L"查看逐字稿", BS_PUSHBUTTON, 16, 558, 102, 28, IDC_BTN_OPEN_MD);
    ui->btn_run_md    = mk(L"BUTTON", L"重新转文字", BS_PUSHBUTTON, 124, 558, 102, 28, IDC_BTN_RUN_MD);
    ui->btn_play_vid  = mk(L"BUTTON", L"播放录像", BS_PUSHBUTTON, 232, 558, 102, 28, IDC_BTN_PLAY_VID);
    ui->btn_open_root = mk(L"BUTTON", L"总录像目录", BS_PUSHBUTTON, 340, 558, 110, 28, IDC_BTN_OPEN_ROOT_DIR);

    ui->recorder_ctrls = {
        ui->lbl_asr_status, ui->btn_install_asr,
        ui->btn_test_5s, ui->btn_open_test, ui->btn_shot_area, ui->btn_shot_full, ui->btn_open_shot,
        ui->lbl_folder, ui->edit_folder, ui->edit_round, ui->btn_open_cur,
        ui->lbl_preview, ui->combo_quality,
        ui->chk_sys_audio, ui->chk_mic_audio, ui->chk_auto_asr,
        ui->btn_toggle_rec, ui->list_recs,
        ui->btn_open_md, ui->btn_run_md, ui->btn_play_vid, ui->btn_open_root
    };

    // Bottom status banner
    ui->lbl_banner = mk(L"STATIC", cq::utf8_to_wide(ui->banner_text).c_str(), SS_LEFT, 18, 598, 432, 36, 0);
    SendMessageW(ui->lbl_banner, WM_SETFONT, reinterpret_cast<WPARAM>(ui->font_small), TRUE);
}

static void paint_main_window(AppUiState* ui, HDC hdc) {
    RECT rc{};
    GetClientRect(ui->hwnd, &rc);

    Gdiplus::Graphics g(hdc);
    g.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);

    Gdiplus::SolidBrush win_bg(Gdiplus::Color(244, 246, 250));
    g.FillRectangle(&win_bg, 0, 0, rc.right, rc.bottom);

    // Header title
    SetBkMode(hdc, TRANSPARENT);
    HGDIOBJ of = SelectObject(hdc, ui->font_bold);
    SetTextColor(hdc, RGB(24, 28, 36));
    RECT hdr_rc{ui->sc(18), ui->sc(12), ui->sc(280), ui->sc(34)};
    DrawTextW(hdc, L"CleanQuit 智能内存清理", -1, &hdr_rc, DT_LEFT | DT_VCENTER | DT_SINGLELINE);

    SelectObject(hdc, ui->font_small);
    SetTextColor(hdc, RGB(108, 116, 128));
    std::string sub = "非常驻 " + std::to_string(ui->manageable_apps.size()) +
                      " 个 · 基础常驻 " + std::to_string(ui->essential_apps.size()) + " 个";
    RECT sub_rc{ui->sc(18), ui->sc(31), ui->sc(280), ui->sc(47)};
    DrawTextW(hdc, cq::utf8_to_wide(sub).c_str(), -1, &sub_rc, DT_LEFT | DT_VCENTER | DT_SINGLELINE);

    // Memory Card (rounded white card)
    float cx = static_cast<float>(ui->sc(16));
    float cy = static_cast<float>(ui->sc(50));
    float cw = static_cast<float>(ui->sc(434));
    float ch = static_cast<float>(ui->sc(74));

    Gdiplus::GraphicsPath card_path;
    float d = static_cast<float>(ui->sc(16));
    card_path.AddArc(cx, cy, d, d, 180, 90);
    card_path.AddArc(cx + cw - d, cy, d, d, 270, 90);
    card_path.AddArc(cx + cw - d, cy + ch - d, d, d, 0, 90);
    card_path.AddArc(cx, cy + ch - d, d, d, 90, 90);
    card_path.CloseFigure();

    Gdiplus::SolidBrush white_br(Gdiplus::Color(255, 255, 255));
    g.FillPath(&white_br, &card_path);
    Gdiplus::Pen border_pen(Gdiplus::Color(26, 0, 0, 0), 1.0f);
    g.DrawPath(&border_pen, &card_path);

    // Memory numbers
    SelectObject(hdc, ui->font_bold);
    SetTextColor(hdc, RGB(30, 34, 42));
    std::string mem_line = "物理内存 " + cq::format_bytes(ui->mem_snap.used_phys_bytes) +
                           " / " + cq::format_bytes(ui->mem_snap.total_phys_bytes);
    RECT mrc{ui->sc(28), ui->sc(58), ui->sc(268), ui->sc(80)};
    DrawTextW(hdc, cq::utf8_to_wide(mem_line).c_str(), -1, &mrc, DT_LEFT | DT_VCENTER | DT_SINGLELINE);

    // Pressure badge
    Gdiplus::Color p_col = Gdiplus::Color(36, 168, 92);
    if (ui->mem_snap.pressure == cq::MemoryPressureLevel::Elevated) p_col = Gdiplus::Color(235, 138, 24);
    else if (ui->mem_snap.pressure == cq::MemoryPressureLevel::Critical) p_col = Gdiplus::Color(224, 56, 56);

    Gdiplus::SolidBrush pill_bg(Gdiplus::Color(36, p_col.GetR(), p_col.GetG(), p_col.GetB()));
    g.FillRectangle(&pill_bg, static_cast<float>(ui->sc(376)), static_cast<float>(ui->sc(59)),
                    static_cast<float>(ui->sc(64)), static_cast<float>(ui->sc(22)));
    SelectObject(hdc, ui->font_small);
    SetTextColor(hdc, RGB(p_col.GetR(), p_col.GetG(), p_col.GetB()));
    RECT prc{ui->sc(376), ui->sc(59), ui->sc(440), ui->sc(81)};
    DrawTextW(hdc, cq::utf8_to_wide(ui->mem_snap.pressure_label()).c_str(), -1, &prc, DT_CENTER | DT_VCENTER | DT_SINGLELINE);

    // Progress bar
    float bx = static_cast<float>(ui->sc(28));
    float by = static_cast<float>(ui->sc(88));
    float bw = static_cast<float>(ui->sc(410));
    float bh = static_cast<float>(ui->sc(8));
    Gdiplus::SolidBrush track_br(Gdiplus::Color(230, 234, 240));
    g.FillRectangle(&track_br, bx, by, bw, bh);

    float ratio = std::clamp(static_cast<float>(ui->mem_snap.memory_load_percent) / 100.0f, 0.03f, 1.0f);
    Gdiplus::SolidBrush fill_br(p_col);
    g.FillRectangle(&fill_br, bx, by, bw * ratio, bh);

    // Sub-ledger caption
    SetTextColor(hdc, RGB(112, 120, 132));
    std::string ledger = "占用率 " + std::to_string(ui->mem_snap.memory_load_percent) +
                         "%  ·  可用物理内存 " + cq::format_bytes(ui->mem_snap.avail_phys_bytes) +
                         "  ·  提交量/交换区 " + cq::format_bytes(ui->mem_snap.commit_used_bytes);
    RECT lrc{ui->sc(28), ui->sc(100), ui->sc(440), ui->sc(120)};
    DrawTextW(hdc, cq::utf8_to_wide(ledger).c_str(), -1, &lrc, DT_LEFT | DT_VCENTER | DT_SINGLELINE);

    SelectObject(hdc, of);
}

static LRESULT CALLBACK main_wndproc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
    AppUiState* ui = g_ui;
    switch (msg) {
        case WM_CREATE:
            return 0;

        case WM_SHOW_EXISTING:
            ShowWindow(hwnd, SW_RESTORE);
            ShowWindow(hwnd, SW_SHOW);
            SetForegroundWindow(hwnd);
            return 0;

        case WM_CTLCOLORSTATIC: {
            HDC hdc_st = reinterpret_cast<HDC>(wp);
            SetBkMode(hdc_st, TRANSPARENT);
            SetTextColor(hdc_st, RGB(58, 64, 76));
            static HBRUSH s_bg = CreateSolidBrush(RGB(244, 246, 250));
            return reinterpret_cast<LRESULT>(s_bg);
        }

        case WM_DRAWITEM: {
            auto* dis = reinterpret_cast<const DRAWITEMSTRUCT*>(lp);
            if (!dis || !ui) break;
            if (dis->CtlID == IDC_BTN_SPEEDUP) {
                draw_rounded_button_gdiplus(
                    dis,
                    Gdiplus::Color(255, 154, 34),
                    Gdiplus::Color(230, 86, 16),
                    true
                );
                return TRUE;
            }
            if (dis->CtlID == IDC_BTN_RUN_CLEAN) {
                draw_rounded_button_gdiplus(
                    dis,
                    Gdiplus::Color(26, 126, 248),
                    Gdiplus::Color(12, 98, 224),
                    false
                );
                return TRUE;
            }
            if (dis->CtlID == IDC_BTN_TOGGLE_REC) {
                bool rec = ui->recorder.is_recording();
                draw_rounded_button_gdiplus(
                    dis,
                    rec ? Gdiplus::Color(236, 58, 58) : Gdiplus::Color(26, 126, 248),
                    rec ? Gdiplus::Color(198, 32, 32) : Gdiplus::Color(12, 98, 224),
                    false
                );
                return TRUE;
            }
            if (dis->CtlID == IDC_TAB_CLEANER || dis->CtlID == IDC_TAB_RECORDER) {
                bool active = (dis->CtlID == IDC_TAB_CLEANER && ui->active_tab == 0) ||
                              (dis->CtlID == IDC_TAB_RECORDER && ui->active_tab == 1);
                draw_rounded_button_gdiplus(
                    dis,
                    active ? Gdiplus::Color(52, 62, 78) : Gdiplus::Color(168, 176, 188),
                    active ? Gdiplus::Color(36, 44, 58) : Gdiplus::Color(148, 156, 168),
                    false
                );
                return TRUE;
            }
            break;
        }

        case WM_NOTIFY: {
            auto* nm = reinterpret_cast<NMHDR*>(lp);
            if (ui && nm && nm->idFrom == IDC_LIST_APPS && nm->code == LVN_ITEMCHANGED && !ui->syncing_list) {
                auto* nmlv = reinterpret_cast<NMLISTVIEW*>(lp);
                if ((nmlv->uChanged & LVIF_STATE) && ((nmlv->uNewState ^ nmlv->uOldState) & LVIS_STATEIMAGEMASK)) {
                    int idx = nmlv->iItem;
                    if (idx >= 0 && static_cast<size_t>(idx) < ui->manageable_apps.size()) {
                        bool checked = ListView_GetCheckState(ui->list_apps, idx) != 0;
                        std::string low = to_lower_str(ui->manageable_apps[idx].exe_name);
                        if (checked) ui->checked_exes.insert(low);
                        else ui->checked_exes.erase(low);

                        bool will_quit = ui->cfg.keep_selected_mode ? !checked : checked;
                        std::wstring wst = cq::utf8_to_wide(will_quit ? "待关闭" : "保留");
                        ListView_SetItemText(ui->list_apps, idx, 3, wst.data());
                        update_clean_button_caption(ui);
                    }
                }
            }
            break;
        }

        case WM_COMMAND: {
            if (!ui) break;
            int id = LOWORD(wp);
            int code = HIWORD(wp);

            if ((id == IDC_EDIT_FOLDER || id == IDC_EDIT_ROUND) && code == EN_CHANGE) {
                update_archive_preview(ui);
                return 0;
            }
            if (id == IDC_COMBO_QUALITY && code == CBN_SELCHANGE) {
                ui->cfg.quality_preset = (SendMessageW(ui->combo_quality, CB_GETCURSEL, 0, 0) == 1) ? 1 : 0;
                cq::save_app_config(ui->cfg);
                return 0;
            }

            switch (id) {
                case IDC_TAB_CLEANER:  switch_workspace_tab(ui, 0); break;
                case IDC_TAB_RECORDER: switch_workspace_tab(ui, 1); break;
                case IDC_BTN_HEADER_REFRESH: refresh_apps_list(ui); break;
                case IDC_BTN_HEADER_TRAY:
                    ShowWindow(hwnd, SW_HIDE);
                    break;
                case IDC_BTN_HEADER_SHOT:
                case IDC_BTN_SHOT_AREA:
                case IDM_TRAY_SHOT_AREA:
                    do_quick_screenshot(ui, cq::QuickScreenshotMode::InteractiveArea, true);
                    break;
                case IDC_BTN_SHOT_FULL:
                case IDM_TRAY_SHOT_FULL:
                    do_quick_screenshot(ui, cq::QuickScreenshotMode::SilentFullScreen, true);
                    break;
                case IDC_BTN_SPEEDUP:
                case IDM_TRAY_SPEEDUP:
                    run_one_click_speedup(ui);
                    break;

                case IDC_RAD_MODE_KEEP:
                    ui->cfg.keep_selected_mode = true;
                    cq::save_app_config(ui->cfg);
                    refresh_apps_list(ui);
                    break;
                case IDC_RAD_MODE_QUIT:
                    ui->cfg.keep_selected_mode = false;
                    cq::save_app_config(ui->cfg);
                    refresh_apps_list(ui);
                    break;
                case IDC_BTN_KEEP_ALL:
                    for (const auto& a : ui->manageable_apps) ui->checked_exes.insert(to_lower_str(a.exe_name));
                    refresh_apps_list(ui);
                    break;
                case IDC_BTN_CLEAR_ALL:
                    ui->checked_exes.clear();
                    refresh_apps_list(ui);
                    break;
                case IDC_CHK_EXPLORER:
                    ui->cfg.close_explorer_windows = (SendMessageW(ui->chk_explorer, BM_GETCHECK, 0, 0) == BST_CHECKED);
                    cq::save_app_config(ui->cfg);
                    break;
                case IDC_CHK_FORCE:
                    ui->cfg.force_quit = (SendMessageW(ui->chk_force, BM_GETCHECK, 0, 0) == BST_CHECKED);
                    cq::save_app_config(ui->cfg);
                    break;
                case IDC_BTN_RUN_CLEAN:
                    run_main_cleanup(ui);
                    break;

                case IDC_BTN_INSTALL_ASR:
                    if (!ui->is_installing_asr) {
                        ui->is_installing_asr = true;
                        refresh_asr_engine_status(ui);
                        std::thread([ui]() {
                            std::string err;
                            bool ok = cq::install_local_sensevoice_engine(
                                [ui](const std::string& p) { post_banner_async(ui, p); },
                                &err
                            );
                            post_banner_async(ui, ok
                                ? "✅ SenseVoiceSmall 离线大模型配置完成！后续录屏停录后将自动输出双角色 .md"
                                : ("自动配置模型失败：" + err));
                            PostMessageW(ui->hwnd, WM_ASYNC_DONE_ASR, 1, 0);
                        }).detach();
                    }
                    break;

                case IDC_BTN_TEST_5S:
                    if (!ui->recorder.is_recording()) start_interview_recording(ui, true);
                    break;
                case IDC_BTN_OPEN_TEST_DIR: {
                    auto p = cq::u8path_safe(cq::default_output_root_dir()) / cq::utf8_to_wide(cq::kTestSubfolderName);
                    open_path_in_shell(cq::path_to_utf8(p), true);
                    break;
                }
                case IDC_BTN_OPEN_SHOT_DIR: {
                    auto t = cq::resolve_screenshot_output_path(
                        cq::default_output_root_dir(), ui->cfg.session_folder_name, ui->cfg.custom_round_name,
                        "", "", -1, cq::QuickScreenshotMode::SilentFullScreen
                    );
                    open_path_in_shell(t.screenshots_dir, true);
                    break;
                }
                case IDC_BTN_OPEN_CUR_DIR: {
                    auto r = cq::resolve_formal_session_directory(
                        cq::default_output_root_dir(), ui->cfg.session_folder_name, ui->cfg.custom_round_name
                    );
                    open_path_in_shell(r.folder_path, true);
                    break;
                }
                case IDC_CHK_SYS_AUDIO:
                    ui->cfg.capture_system_audio = (SendMessageW(ui->chk_sys_audio, BM_GETCHECK, 0, 0) == BST_CHECKED);
                    cq::save_app_config(ui->cfg);
                    break;
                case IDC_CHK_MIC_AUDIO:
                    ui->cfg.capture_microphone = (SendMessageW(ui->chk_mic_audio, BM_GETCHECK, 0, 0) == BST_CHECKED);
                    cq::save_app_config(ui->cfg);
                    break;
                case IDC_CHK_AUTO_ASR:
                    ui->cfg.auto_transcribe = (SendMessageW(ui->chk_auto_asr, BM_GETCHECK, 0, 0) == BST_CHECKED);
                    cq::save_app_config(ui->cfg);
                    break;
                case IDC_BTN_TOGGLE_REC:
                case IDM_TRAY_TOGGLE_REC:
                    if (ui->recorder.is_recording()) stop_interview_recording(ui);
                    else start_interview_recording(ui, false);
                    break;

                case IDC_BTN_OPEN_MD: {
                    int sel = ListView_GetNextItem(ui->list_recs, -1, LVNI_SELECTED);
                    if (sel >= 0 && static_cast<size_t>(sel) < ui->recent_recs.size() && !ui->recent_recs[sel].transcript_path.empty()) {
                        open_path_in_shell(ui->recent_recs[sel].transcript_path);
                    } else {
                        set_banner(ui, "请先在列表中选中一条已生成逐字稿的录像记录");
                    }
                    break;
                }
                case IDC_BTN_RUN_MD: {
                    int sel = ListView_GetNextItem(ui->list_recs, -1, LVNI_SELECTED);
                    if (sel >= 0 && static_cast<size_t>(sel) < ui->recent_recs.size()) {
                        const auto& item = ui->recent_recs[sel];
                        if (!item.roles_audio_path.empty()) {
                            auto md_p = cq::u8path_safe(item.video_path).replace_extension(L".md");
                            trigger_async_transcription(ui, item.roles_audio_path, item.video_path, cq::path_to_utf8(md_p), {});
                        } else {
                            set_banner(ui, "该录像未包含双声道分轨音频");
                        }
                    }
                    break;
                }
                case IDC_BTN_PLAY_VID: {
                    int sel = ListView_GetNextItem(ui->list_recs, -1, LVNI_SELECTED);
                    if (sel >= 0 && static_cast<size_t>(sel) < ui->recent_recs.size()) {
                        open_path_in_shell(ui->recent_recs[sel].video_path);
                    }
                    break;
                }
                case IDC_BTN_OPEN_ROOT_DIR:
                    open_path_in_shell(cq::default_output_root_dir(), true);
                    break;

                case IDM_TRAY_SHOW:
                    ShowWindow(hwnd, SW_RESTORE);
                    ShowWindow(hwnd, SW_SHOW);
                    SetForegroundWindow(hwnd);
                    break;
                case IDM_TRAY_EXIT:
                    if (ui->recorder.is_recording()) stop_interview_recording(ui);
                    remove_tray_icon(hwnd);
                    DestroyWindow(hwnd);
                    break;
            }
            return 0;
        }

        case WM_HOTKEY:
            if (ui) {
                if (wp == HK_CLEANUP) run_main_cleanup(ui);
                else if (wp == HK_SHOT_AREA) do_quick_screenshot(ui, cq::QuickScreenshotMode::InteractiveArea, false);
                else if (wp == HK_SHOT_FULL) do_quick_screenshot(ui, cq::QuickScreenshotMode::SilentFullScreen, false);
            }
            return 0;

        case WM_TIMER:
            if (ui && wp == 1) {
                if (ui->recorder.is_recording()) {
                    int el = ui->recorder.elapsed_seconds();
                    uint64_t sz = ui->recorder.current_file_size();
                    std::string cap = "⏹  停止面试录制 · " + cq::format_timestamp(el) +
                                      (sz > 0 ? (" · " + cq::format_bytes(sz)) : "");
                    SetWindowTextW(ui->btn_toggle_rec, cq::utf8_to_wide(cap).c_str());
                    InvalidateRect(ui->btn_toggle_rec, nullptr, FALSE);

                    if (ui->active_rec_is_test && ui->self_test_countdown_ticks > 0) {
                        --ui->self_test_countdown_ticks;
                        if (ui->self_test_countdown_ticks == 0) {
                            stop_interview_recording(ui);
                        }
                    }
                } else {
                    ui->mem_snap = cq::capture_system_memory();
                    if (IsWindowVisible(hwnd)) {
                        RECT top_rc{0, 0, ui->sc(468), ui->sc(128)};
                        InvalidateRect(hwnd, &top_rc, FALSE);
                    }
                }
            }
            return 0;

        case WM_ASYNC_BANNER:
            if (ui && ui->lbl_banner) {
                std::string txt;
                {
                    std::lock_guard<std::mutex> lk(ui->banner_mu);
                    txt = ui->banner_text;
                }
                SetWindowTextW(ui->lbl_banner, cq::utf8_to_wide(txt).c_str());
            }
            return 0;

        case WM_ASYNC_DONE_ASR:
            if (ui) {
                if (wp == 1) ui->is_installing_asr = false;
                else ui->is_transcribing = false;
                refresh_asr_engine_status(ui);
                refresh_recent_recordings(ui);
            }
            return 0;

        case WM_ASYNC_SPEEDUP:
            if (ui) {
                ui->is_planning_speedup = false;
                SetWindowTextW(ui->btn_speedup, L"⚡ 一键加速");
                InvalidateRect(ui->btn_speedup, nullptr, FALSE);
                refresh_apps_list(ui);
            }
            return 0;

        case WM_TRAYICON:
            if (lp == WM_LBUTTONUP || lp == WM_LBUTTONDBLCLK) {
                if (IsWindowVisible(hwnd)) {
                    ShowWindow(hwnd, SW_HIDE);
                } else {
                    ShowWindow(hwnd, SW_RESTORE);
                    ShowWindow(hwnd, SW_SHOW);
                    SetForegroundWindow(hwnd);
                    refresh_apps_list(ui);
                }
            } else if (lp == WM_RBUTTONUP) {
                POINT pt{};
                GetCursorPos(&pt);
                HMENU menu = CreatePopupMenu();
                AppendMenuW(menu, MF_STRING, IDM_TRAY_SHOW, L"打开 CleanQuit 主面板");
                AppendMenuW(menu, MF_STRING, IDM_TRAY_SPEEDUP, L"⚡ 一键加速");
                AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
                AppendMenuW(menu, MF_STRING, IDM_TRAY_SHOT_AREA, L"✂️ 框选截图 (Ctrl+Alt+A)");
                AppendMenuW(menu, MF_STRING, IDM_TRAY_SHOT_FULL, L"📸 静默全屏快拍 (Ctrl+Alt+S)");
                AppendMenuW(menu, MF_STRING, IDM_TRAY_TOGGLE_REC,
                    (ui && ui->recorder.is_recording()) ? L"⏹ 停止面试录屏" : L"⏺ 开始面试录屏");
                AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
                AppendMenuW(menu, MF_STRING, IDM_TRAY_EXIT, L"退出 CleanQuit");
                SetForegroundWindow(hwnd);
                TrackPopupMenu(menu, TPM_RIGHTBUTTON, pt.x, pt.y, 0, hwnd, nullptr);
                DestroyMenu(menu);
            }
            return 0;

        case WM_PAINT: {
            PAINTSTRUCT ps{};
            HDC hdc = BeginPaint(hwnd, &ps);
            if (ui) paint_main_window(ui, hdc);
            EndPaint(hwnd, &ps);
            return 0;
        }

        case WM_CLOSE:
            // Minimize to system tray unless currently recording and user holds Shift, keep running in tray cleanly
            ShowWindow(hwnd, SW_HIDE);
            return 0;

        case WM_DESTROY:
            remove_tray_icon(hwnd);
            PostQuitMessage(0);
            return 0;
    }
    return DefWindowProcW(hwnd, msg, wp, lp);
}

} // namespace

int WINAPI wWinMain(HINSTANCE hInstance, HINSTANCE, PWSTR, int) {
    int argc = 0;
    LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc);
    if (argv) {
        for (int i = 1; i < argc; ++i) {
            if (std::wcscmp(argv[i], L"--self-check") == 0 && i + 1 < argc) {
                std::string out_utf8 = cq::wide_to_utf8(argv[i + 1]);
                auto mem = cq::capture_system_memory();
                auto apps = cq::scan_running_apps();
                std::ofstream ofs(cq::u8path_safe(out_utf8), std::ios::binary | std::ios::trunc);
                ofs << "{\n"
                    << "  \"platform\": \"windows-x64\",\n"
                    << "  \"version\": \"2.5.1\",\n"
                    << "  \"totalPhysBytes\": " << mem.total_phys_bytes << ",\n"
                    << "  \"memoryLoadPercent\": " << mem.memory_load_percent << ",\n"
                    << "  \"scannedAppGroups\": " << apps.size() << ",\n"
                    << "  \"senseVoiceReady\": " << (cq::has_local_sensevoice_engine() ? "true" : "false") << "\n"
                    << "}\n";
                LocalFree(argv);
                return 0;
            }
        }
        LocalFree(argv);
    }

    HANDLE single_mutex = CreateMutexW(nullptr, TRUE, L"Local\\CleanQuitWindowsSingleInstance");
    if (GetLastError() == ERROR_ALREADY_EXISTS) {
        if (HWND existing = FindWindowW(L"CleanQuitMainWndClass", nullptr)) {
            PostMessageW(existing, WM_SHOW_EXISTING, 0, 0);
        }
        if (single_mutex) CloseHandle(single_mutex);
        return 0;
    }

    SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
    CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

    INITCOMMONCONTROLSEX icc{};
    icc.dwSize = sizeof(icc);
    icc.dwICC = ICC_WIN95_CLASSES | ICC_LISTVIEW_CLASSES | ICC_STANDARD_CLASSES;
    InitCommonControlsEx(&icc);

    cq::GdiPlusSession gdip;

    AppUiState state;
    g_ui = &state;
    state.cfg = cq::load_app_config();
    cq::migrate_legacy_test_recordings(cq::default_output_root_dir());

    state.app_icon = static_cast<HICON>(LoadImageW(
        hInstance, MAKEINTRESOURCEW(IDI_APP_ICON), IMAGE_ICON, 0, 0, LR_DEFAULTSIZE | LR_SHARED
    ));
    if (!state.app_icon) state.app_icon = LoadIconW(nullptr, IDI_APPLICATION);

    WNDCLASSEXW wc{};
    wc.cbSize = sizeof(wc);
    wc.lpfnWndProc = main_wndproc;
    wc.hInstance = hInstance;
    wc.hIcon = state.app_icon;
    wc.hIconSm = state.app_icon;
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wc.hbrBackground = CreateSolidBrush(RGB(244, 246, 250));
    wc.lpszClassName = L"CleanQuitMainWndClass";
    RegisterClassExW(&wc);

    HDC hdc_scr = GetDC(nullptr);
    state.dpi = hdc_scr ? static_cast<UINT>(GetDeviceCaps(hdc_scr, LOGPIXELSX)) : 96;
    if (hdc_scr) ReleaseDC(nullptr, hdc_scr);

    auto make_font = [&](int pt, int weight) -> HFONT {
        return CreateFontW(
            -MulDiv(pt, static_cast<int>(state.dpi), 72),
            0, 0, 0, weight, FALSE, FALSE, FALSE,
            DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
            CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_SWISS, L"Microsoft YaHei UI"
        );
    };
    state.font_regular = make_font(9, FW_NORMAL);
    state.font_bold    = make_font(10, FW_SEMIBOLD);
    state.font_small   = make_font(8, FW_NORMAL);

    DWORD wnd_style = WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX;
    RECT wrc{0, 0, state.sc(466), state.sc(646)};
    AdjustWindowRectEx(&wrc, wnd_style, FALSE, WS_EX_APPWINDOW);
    int win_w = wrc.right - wrc.left;
    int win_h = wrc.bottom - wrc.top;

    int sx = (GetSystemMetrics(SM_CXSCREEN) - win_w) / 2;
    int sy = (GetSystemMetrics(SM_CYSCREEN) - win_h) / 2;

    state.hwnd = CreateWindowExW(
        WS_EX_APPWINDOW,
        wc.lpszClassName,
        L"CleanQuit — 智能内存清理与超轻量面试录屏",
        wnd_style,
        std::max(0, sx), std::max(0, sy), win_w, win_h,
        nullptr, nullptr, hInstance, nullptr
    );

    create_child_controls(&state);
    add_tray_icon(state.hwnd, state.app_icon);
    sync_hotkeys(&state);
    switch_workspace_tab(&state, 0);
    SetTimer(state.hwnd, 1, 1000, nullptr);

    ShowWindow(state.hwnd, SW_SHOW);
    UpdateWindow(state.hwnd);

    MSG msg{};
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    KillTimer(state.hwnd, 1);
    if (state.recorder.is_recording()) state.recorder.stop();
    DeleteObject(state.font_regular);
    DeleteObject(state.font_bold);
    DeleteObject(state.font_small);
    CoUninitialize();
    if (single_mutex) CloseHandle(single_mutex);
    g_ui = nullptr;
    return 0;
}
