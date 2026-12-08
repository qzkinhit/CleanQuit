import SwiftUI

struct InterviewRecorderView: View {
    @ObservedObject var recorder: InterviewRecorderService

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            permissionAndEngineCard
            quickScreenshotCard
            archiveFolderCard
            captureSettingsCard
            primaryRecordButton
            scheduleCard
            recentRecordingsCard

            if let banner = recorder.statusBanner {
                Text(banner)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.secondary.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        }
    }

    private var permissionAndEngineCard: some View {
        let ready = recorder.hasSenseVoiceReady
        let asrEngineLabel = ready
            ? "SenseVoiceSmall 离线大模型 (中英高精 · 录制期 0 驻留)"
            : "Apple 神经网络离线转写 (录制期 0 驻留)"

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                permissionBadge(title: "录屏+系统音", granted: recorder.screenPermissionGranted)
                permissionBadge(title: "麦克风", granted: recorder.micPermissionGranted)
                Spacer()

                if !recorder.screenPermissionGranted || !recorder.micPermissionGranted {
                    Button("一键授权") {
                        recorder.requestPermissionsInteractively()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                }

                if !recorder.screenPermissionGranted {
                    Button("修复权限") {
                        recorder.resetAndRepairScreenPermission()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .help("若系统设置中已打开 CleanQuit 仍重复询问或截屏仅壁纸，点此一键清理旧签名权限缓存并重启绑定")
                }

                Button("试录 5 秒") {
                    recorder.runFiveSecondSelfTest()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(recorder.isRecording || recorder.isStartingOrStopping)
                .help("面试前点一次试录 5 秒，确认授权与双路收音正常（单独存入「测试」文件夹）")

                Button("测试目录") {
                    recorder.openTestOutputFolder()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("打开 ~/Movies/CleanQuit面试录像/测试（与正式面试目录完全隔离）")
            }

            HStack(spacing: 5) {
                Image(systemName: "waveform.badge.magnifyingglass")
                    .font(.caption2)
                    .foregroundStyle(.teal)
                Text("转写：\(asrEngineLabel)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if ready {
                    Text("已就绪")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.teal)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.teal.opacity(0.14))
                        .clipShape(Capsule())
                } else if recorder.isInstallingASRModel {
                    ProgressView().controlSize(.mini)
                    Text("配置中…")
                        .font(.system(size: 10))
                        .foregroundStyle(.teal)
                } else {
                    Button("一键配置高精模型") {
                        recorder.installOfflineASRModel()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.teal)
                    .controlSize(.mini)
                    .help("自动下载配置 SenseVoiceSmall (int8) + Silero VAD 至 ~/Library/Application Support/CleanQuit/asr（平时 0 内存占用）")
                }
            }
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var quickScreenshotCard: some View {
        let areaSuffix = recorder.areaHotkeyDisplay.isEmpty ? "" : " \(recorder.areaHotkeyDisplay)"
        let fullSuffix = recorder.fullHotkeyDisplay.isEmpty ? "" : " \(recorder.fullHotkeyDisplay)"

        return HStack(spacing: 6) {
            Image(systemName: "camera.viewfinder")
                .font(.caption)
                .foregroundStyle(.indigo)
            Text("快捷截图")
                .font(.caption.weight(.semibold))
            Text("0驻留·复制+归档")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)

            Spacer(minLength: 4)

            Button("框选\(areaSuffix)") {
                recorder.captureQuickScreenshot(mode: .interactiveArea, dismissPopoverFirst: true)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .help("框选或按空格截取窗口：自动复制到剪贴板并归档至当前面试大目录/截图/")

            Button("静默快拍\(fullSuffix)") {
                recorder.captureQuickScreenshot(mode: .silentFullScreen, dismissPopoverFirst: true)
            }
            .buttonStyle(.borderedProminent)
            .tint(.indigo)
            .controlSize(.mini)
            .help("无快门声、不切鼠标，50ms 静默抓拍全屏并复制剪贴板 + 归档（录制中自动写入逐字稿时间轴）")

            Button("截图夹") {
                recorder.openScreenshotsFolder()
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .help("打开当前面试大目录的「截图」子文件夹")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func permissionBadge(title: String, granted: Bool) -> some View {
        HStack(spacing: 3) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? .green : .orange)
            Text(title)
        }
        .font(.caption2.weight(.medium))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background((granted ? Color.green : Color.orange).opacity(0.12))
        .clipShape(Capsule())
    }

    private var archiveFolderCard: some View {
        let preview = recorder.nextFormalRecordingPreview
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "folder.fill.badge.gearshape")
                    .font(.caption)
                    .foregroundStyle(.blue)
                Text("归档目录")
                    .font(.caption.weight(.semibold))

                TextField("大目录（如：小米面试、蚂蚁面试）", text: $recorder.sessionFolderName)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .font(.caption)
                    .disabled(recorder.isRecording)

                TextField("自动\(preview.autoRoundLabel)", text: $recorder.customRoundName)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .font(.caption)
                    .frame(width: 82)
                    .disabled(recorder.isRecording)
                    .help("留空则自动按一面、二面、三面递增命名；也可手动填如 HR面、加面")

                Button("打开") {
                    recorder.openCurrentSessionFolder()
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("在访达中打开当前面试大目录")
            }

            Text("下次保存：\(preview.folderLabel)/\(preview.filePrefix)_时间.mov + .md（试录单独存入「\(InterviewRecorderService.testSubfolderName)/」）")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var captureSettingsCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("画质与收音设置")
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(recorder.qualityPreset.subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Picker("档位", selection: $recorder.qualityPreset) {
                ForEach(RecordingQualityPreset.allCases, id: \.self) { preset in
                    Text(preset.title).tag(preset)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(recorder.isRecording)

            HStack(spacing: 12) {
                Toggle("录钉钉/系统声音(面试官)", isOn: $recorder.captureSystemAudio)
                    .disabled(recorder.isRecording)
                Toggle("录麦克风(我)", isOn: $recorder.captureMicrophone)
                    .disabled(recorder.isRecording)
                Spacer()
            }
            .font(.caption)
            .toggleStyle(.checkbox)

            HStack(spacing: 12) {
                Toggle("停录后自动生成「面试官 / 我」分角色逐字稿 (.md)", isOn: $recorder.autoTranscribeOnStop)
                Spacer()
            }
            .font(.caption)
            .toggleStyle(.checkbox)

            if recorder.isRecording {
                HStack(spacing: 10) {
                    audioMeterRow(label: "面试官", level: recorder.systemAudioLevel, tint: .cyan)
                    audioMeterRow(label: "麦克风", level: recorder.micAudioLevel, tint: .green)
                }
                .padding(.top, 2)
            }
        }
        .padding(9)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func audioMeterRow(label: String, level: Float, tint: Color) -> some View {
        HStack(spacing: 5) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.secondary.opacity(0.16))
                    RoundedRectangle(cornerRadius: 3)
                        .fill(tint)
                        .frame(width: max(3, geo.size.width * CGFloat(min(max(level, 0), 1))))
                }
            }
            .frame(height: 5)
        }
    }

    private var primaryRecordButton: some View {
        let active = recorder.isRecording
        let bgColor: Color = active ? .red : .accentColor
        let sizeNote = recorder.liveFileSizeBytes > 0
            ? " · \(MemoryFormatter.string(fromBytes: recorder.liveFileSizeBytes))"
            : ""

        return Button {
            recorder.toggleRecording()
        } label: {
            HStack(spacing: 7) {
                Spacer()
                Image(systemName: active ? "stop.circle.fill" : "record.circle")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                Text(
                    recorder.isStartingOrStopping
                        ? "正在处理录屏流…"
                        : (active
                            ? "停止面试录制 · \(recorder.formattedElapsed)\(sizeNote)（每5秒防崩存盘）"
                            : "立即开始轻量面试录屏")
                )
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                Spacer()
            }
            .padding(.vertical, 9)
            .background(bgColor)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(recorder.isStartingOrStopping)
    }

    private var scheduleCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Toggle(isOn: $recorder.scheduleConfig.isEnabled) {
                    HStack(spacing: 4) {
                        Image(systemName: "alarm.fill")
                            .foregroundStyle(.orange)
                        Text("预约定时自动开录（防忘点）")
                            .font(.caption.weight(.semibold))
                    }
                }
                .toggleStyle(.checkbox)

                Spacer()

                Button("今天 14:58") {
                    recorder.applyQuickSchedule(daysFromToday: 0, hour: 14, minute: 58)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)

                Button("明天 14:58") {
                    recorder.applyQuickSchedule(daysFromToday: 1, hour: 14, minute: 58)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            HStack(spacing: 8) {
                DatePicker(
                    "开录时间",
                    selection: $recorder.scheduleConfig.targetDate,
                    displayedComponents: [.date, .hourAndMinute]
                )
                .labelsHidden()
                .controlSize(.small)

                Spacer()

                Text("时长")
                    .font(.caption2)
                    .foregroundStyle(.secondary)

                Picker("自动停止", selection: $recorder.scheduleConfig.autoStopMinutes) {
                    Text("录 60 分钟").tag(60)
                    Text("录 90 分钟").tag(90)
                    Text("录 120 分钟").tag(120)
                    Text("手动停止").tag(0)
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 98)
            }
            .font(.caption)

            if let countdown = recorder.scheduleCountdownText {
                Text("\(countdown) · 期间自动阻止系统休眠并保护钉钉/会议软件不被清理")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
            }
        }
        .padding(9)
        .background(Color.orange.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var recentRecordingsCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("最近面试录像与逐字稿")
                    .font(.caption.weight(.semibold))
                if recorder.isTranscribing {
                    ProgressView().controlSize(.mini)
                    Text("转写中…")
                        .font(.caption2)
                        .foregroundStyle(.teal)
                }
                Spacer()
                Button {
                    recorder.openOutputFolder()
                } label: {
                    Label("打开目录", systemImage: "folder")
                        .font(.caption2)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            if recorder.recentRecordings.isEmpty {
                Text("暂无录像 · 保存位置：~/Movies/CleanQuit面试录像")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(recorder.recentRecordings) { item in
                            HStack(spacing: 6) {
                                VStack(alignment: .leading, spacing: 1) {
                                    HStack(spacing: 4) {
                                        if let folder = item.folderName, !folder.isEmpty {
                                            Text(folder)
                                                .font(.system(size: 9, weight: .semibold))
                                                .foregroundStyle(.blue)
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(Color.blue.opacity(0.12))
                                                .clipShape(Capsule())
                                        }
                                        Text(item.displayName)
                                            .font(.caption)
                                            .lineLimit(1)
                                    }
                                    Text(item.formattedSize + (item.transcriptURL != nil ? " · 已生成双角色逐字稿" : ""))
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()

                                if let mdURL = item.transcriptURL {
                                    Button("逐字稿") {
                                        recorder.openFile(mdURL)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(.teal)
                                    .controlSize(.mini)
                                } else if item.rolesAudioURL != nil {
                                    Button("转文字") {
                                        recorder.transcribeExistingItem(item)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .disabled(recorder.isTranscribing)
                                }

                                Button("播放") {
                                    recorder.openFile(item.videoURL)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)

                                Button {
                                    recorder.revealInFinder(item.videoURL)
                                } label: {
                                    Image(systemName: "magnifyingglass")
                                }
                                .buttonStyle(.borderless)
                                .help("在访达中定位文件")
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(Color(nsColor: .controlBackgroundColor).opacity(0.75))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                .frame(maxHeight: 108)
            }
        }
        .padding(8)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
