#pragma once

#include <cstdint>
#include <filesystem>
#include <string>
#include <vector>

namespace cq {

std::wstring utf8_to_wide(const std::string& s);
std::string wide_to_utf8(const std::wstring& w);
std::filesystem::path u8path_safe(const std::string& utf8_path);
std::string path_to_utf8(const std::filesystem::path& p);

std::string format_bytes(uint64_t bytes);
std::string format_timestamp(double seconds);
std::string current_timestamp_for_filename();
std::string current_datetime_display();
std::string current_date_ymd();

// Directories
std::string default_output_root_dir();
std::string default_asr_dir();
std::string default_config_dir();

// Two-tier company folder & automatic round naming (100% parity with macOS CleanQuit)
constexpr const char* kTestSubfolderName = "测试";

std::string sanitize_folder_name(const std::string& raw);
std::string derive_brand_stem(const std::string& folder_label);
std::string chinese_round_label(int index);
int parse_round_index(const std::string& filename_stem);
int next_round_number(const std::string& folder_utf8);

struct ResolvedSessionTarget {
    std::string folder_path;
    std::string folder_label;
    std::string file_prefix;
    std::string auto_round_label;
};

ResolvedSessionTarget resolve_formal_session_directory(
    const std::string& base_dir,
    const std::string& custom_folder_name,
    const std::string& custom_round_name = "",
    const std::string& date_ymd = ""
);

enum class QuickScreenshotMode {
    InteractiveArea,
    SilentFullScreen
};

struct ResolvedScreenshotTarget {
    std::string screenshots_dir;
    std::string file_path;
    std::string folder_label;
};

ResolvedScreenshotTarget resolve_screenshot_output_path(
    const std::string& base_dir,
    const std::string& custom_folder_name,
    const std::string& custom_round_name,
    const std::string& active_session_dir,
    const std::string& active_prefix,
    int elapsed_seconds, // < 0 means not currently recording
    QuickScreenshotMode mode,
    const std::string& timestamp_override = ""
);

void migrate_legacy_test_recordings(const std::string& base_dir);

struct RecordedInterviewItem {
    std::string video_path;
    std::string roles_audio_path; // empty if absent
    std::string transcript_path;  // empty if absent
    std::string folder_name;
    std::string display_name;
    uint64_t file_size_bytes = 0;
    int64_t modified_epoch_ms = 0;
};

std::vector<RecordedInterviewItem> collect_formal_recordings(const std::string& root_dir, size_t limit = 12);

// Dual-role Transcript & WAV helpers
struct TranscriptUtterance {
    double start_seconds = 0.0;
    std::string speaker;
    std::string text;
};

struct CapturedInterviewSnapshot {
    int elapsed_seconds = -1;
    std::string mode_label;
    std::string file_path;
};

std::vector<TranscriptUtterance> parse_sherpa_vad_output(const std::string& raw_output, const std::string& speaker);
std::vector<TranscriptUtterance> merge_and_sort_utterances(const std::vector<TranscriptUtterance>& raw);
std::string format_transcript_markdown(
    const std::vector<TranscriptUtterance>& utterances,
    const std::string& video_path,
    double duration_seconds,
    const std::vector<CapturedInterviewSnapshot>& snapshots = {},
    const std::string& generated_at_override = "",
    const std::string& engine_label = "SenseVoiceSmall + Silero VAD 离线大模型（系统音=面试官 / 麦克风=我）"
);

bool write_mono_wav_16bit(const std::string& wav_path, const std::vector<int16_t>& samples, uint32_t sample_rate);
bool split_stereo_wav_16bit(
    const std::string& stereo_wav_path,
    std::vector<int16_t>& out_left,
    std::vector<int16_t>& out_right,
    uint32_t& out_sample_rate,
    double& out_duration_sec
);
double compute_rms_int16(const std::vector<int16_t>& samples);

// Windows Memory & Process Analysis
enum class MemoryPressureLevel {
    Normal,
    Elevated,
    Critical
};

struct SystemMemorySnapshot {
    uint64_t total_phys_bytes = 0;
    uint64_t used_phys_bytes = 0;
    uint64_t avail_phys_bytes = 0;
    uint64_t commit_used_bytes = 0;
    uint64_t commit_limit_bytes = 0;
    uint32_t memory_load_percent = 0;
    MemoryPressureLevel pressure = MemoryPressureLevel::Normal;

    std::string pressure_label() const;
};

struct RunningAppGroup {
    uint32_t root_pid = 0;
    std::string name;
    std::string exe_name;
    std::string exe_path;
    uint64_t working_set_bytes = 0;
    size_t process_count = 0;
    std::vector<uint32_t> pids;
    bool is_essential = false;
    bool is_meeting_app = false;
    bool is_foreground = false;
    bool has_visible_window = false;
};

struct SpeedUpCandidate {
    std::string id;
    std::string title;
    std::string reason;
    uint64_t memory_bytes = 0;
    std::vector<uint32_t> pids;
    bool preselected = false;
};

struct SpeedUpPlanResult {
    std::vector<SpeedUpCandidate> candidates;
    std::vector<std::string> protected_summaries;
    uint64_t preselected_bytes = 0;
};

bool is_builtin_essential_exe(const std::string& exe_name_lower);
bool is_meeting_exe(const std::string& exe_name_lower);
bool is_coding_agent_or_shell_exe(const std::string& exe_name_lower);

SystemMemorySnapshot capture_system_memory();
std::vector<RunningAppGroup> scan_running_apps(
    const std::vector<std::string>& custom_essential_exes = {},
    bool protect_meetings_strict = false
);
SpeedUpPlanResult sample_and_plan_speed_up(
    double sample_seconds,
    const std::vector<std::string>& kept_exes,
    const std::vector<std::string>& custom_essential_exes
);

struct CleanupExecutionSummary {
    int closed_apps = 0;
    int terminated_processes = 0;
    int closed_explorer_windows = 0;
    uint64_t freed_bytes = 0;
};

int close_explorer_folder_windows();
CleanupExecutionSummary quit_app_groups(
    const std::vector<RunningAppGroup>& targets,
    bool force_terminate,
    bool also_close_explorer_windows
);
int terminate_pid_list(const std::vector<uint32_t>& pids);

// Simple JSON-ish key-value config persistence in %APPDATA%\CleanQuit\config.ini
struct AppConfig {
    bool keep_selected_mode = true; // true = 选保留·关其余, false = 勾选退出
    bool close_explorer_windows = false;
    bool force_quit = false;
    bool clean_hotkey_enabled = true;
    bool screenshot_hotkeys_enabled = true;
    int quality_preset = 0; // 0 = Eco 12fps 1280p, 1 = HD 20fps 1920p
    bool capture_system_audio = true;
    bool capture_microphone = true;
    bool auto_transcribe = true;
    std::string session_folder_name;
    std::string custom_round_name;
    std::vector<std::string> kept_exes;
    std::vector<std::string> custom_essential_exes;
};

AppConfig load_app_config();
bool save_app_config(const AppConfig& cfg);

} // namespace cq
