#pragma once

#include "core.hpp"

#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace cq {

// GDI+ initialization guard
class GdiPlusSession {
public:
    GdiPlusSession();
    ~GdiPlusSession();
    bool ok() const { return token_ != 0; }
private:
    uintptr_t token_ = 0;
};

// Lossless PNG save + Screenshot capture
bool save_bgra_to_png(const std::string& png_path_utf8, const uint8_t* bgra_top_down, int width, int height, int stride_bytes);
bool capture_silent_fullscreen_png(const std::string& png_path_utf8, bool copy_to_clipboard = true);
bool capture_interactive_region_png(const std::string& png_path_utf8, bool copy_to_clipboard = true);

// Standalone Media Foundation MP4 (H.264 + AAC) writer (directly unit-testable)
class Mp4AudioVideoMuxer {
public:
    Mp4AudioVideoMuxer() = default;
    ~Mp4AudioVideoMuxer();

    bool open(
        const std::string& mp4_path_utf8,
        int width,
        int height,
        int fps,
        uint32_t video_bitrate,
        bool enable_audio,
        std::string* out_error = nullptr
    );

    bool write_video_frame_bgra_bottom_up(
        const uint8_t* bgra_data,
        size_t byte_len,
        int64_t pts_100ns,
        int64_t duration_100ns
    );

    bool write_audio_pcm48k_stereo(
        const int16_t* stereo_samples,
        size_t frame_count,
        int64_t pts_100ns
    );

    void close();
    bool is_open() const { return opened_; }

private:
    void* sink_writer_ = nullptr; // IMFSinkWriter*
    uint32_t video_stream_index_ = 0;
    uint32_t audio_stream_index_ = 0;
    int width_ = 0;
    int height_ = 0;
    bool has_audio_ = false;
    bool opened_ = false;
    bool mf_started_ = false;
};

// Offline SenseVoiceSmall + Silero VAD management on Windows
bool has_local_sensevoice_engine(const std::string& asr_dir_utf8 = "");

bool install_local_sensevoice_engine(
    const std::function<void(const std::string&)>& on_progress,
    std::string* out_error = nullptr,
    const std::string& asr_dir_utf8 = ""
);

bool transcribe_roles_wav_to_markdown(
    const std::string& roles_wav_utf8,
    const std::string& video_path_utf8,
    const std::string& output_md_utf8,
    const std::vector<CapturedInterviewSnapshot>& snapshots,
    const std::function<void(const std::string&)>& on_progress,
    std::string* out_error = nullptr,
    const std::string& asr_dir_utf8 = ""
);

// Live Interview Screen + WASAPI System Loopback + WASAPI Microphone Recorder
struct RecorderStartOptions {
    std::string video_mp4_path;
    std::string roles_wav_path;
    int max_width = 1280;
    int fps = 12;
    uint32_t video_bitrate = 850000;
    bool capture_system_audio = true;
    bool capture_microphone = true;
};

class WindowsInterviewRecorder {
public:
    WindowsInterviewRecorder() = default;
    ~WindowsInterviewRecorder();

    bool start(const RecorderStartOptions& opts, std::string* out_error = nullptr);
    void stop();

    bool is_recording() const { return recording_.load(); }
    int elapsed_seconds() const { return elapsed_sec_.load(); }
    uint64_t current_file_size() const { return file_size_.load(); }
    float system_level() const { return sys_level_.load(); }
    float mic_level() const { return mic_level_.load(); }
    std::string video_path() const;
    std::string roles_wav_path() const;

private:
    void record_loop(RecorderStartOptions opts);

    std::atomic<bool> recording_{false};
    std::atomic<bool> stop_requested_{false};
    std::atomic<int> elapsed_sec_{0};
    std::atomic<uint64_t> file_size_{0};
    std::atomic<float> sys_level_{0.0f};
    std::atomic<float> mic_level_{0.0f};

    mutable std::mutex path_mu_;
    std::string active_video_path_;
    std::string active_roles_path_;
    std::thread worker_;
};

} // namespace cq
