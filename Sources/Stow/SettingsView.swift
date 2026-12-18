import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings: SettingsManager

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            guideBanner

            Form {
                Section("常规") {
                    Toggle(
                        "开机自动启动",
                        isOn: Binding(
                            get: { settings.launchAtLogin },
                            set: { settings.setLaunchAtLogin($0) }
                        )
                    )

                    if let errorMessage = settings.launchAtLoginError {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundColor(.red)
                    }

                    Toggle("启动时自动收起", isOn: $settings.collapseOnLaunch)

                    Picker("自动收起延迟", selection: $settings.autoCollapseDelay) {
                        ForEach(AutoCollapseDelay.allCases) { delay in
                            Text(delay.label).tag(delay)
                        }
                    }
                    .pickerStyle(.menu)
                }

                Section("收纳与交互") {
                    Toggle("启用永久隐藏区", isOn: $settings.enableAlwaysHiddenSection)

                    if settings.enableAlwaysHiddenSection {
                        Text("按住 ⌘ 将最不常用的图标拖到淡色双竖线左侧；按住 ⌥ + 左键点击开关可临时全部展开。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Toggle("鼠标悬停在开关图标上时自动展开", isOn: $settings.expandOnHover)

                    Picker("开关图标样式", selection: $settings.toggleIconStyle) {
                        ForEach(ToggleIconStyle.allCases) { style in
                            Text(style.label).tag(style)
                        }
                    }
                    .pickerStyle(.menu)
                }

                Section("全局快捷键") {
                    Toggle("启用全局快捷键切换", isOn: $settings.globalHotkeyEnabled)

                    if settings.globalHotkeyEnabled {
                        Picker("快捷键组合", selection: $settings.globalHotkeyPreset) {
                            ForEach(HotKeyPreset.allCases) { preset in
                                Text(preset.label).tag(preset)
                            }
                        }
                        .pickerStyle(.menu)
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Text("Stow v1.5.1")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("零权限原生菜单栏收纳")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 4)
        }
        .padding(18)
        .frame(width: 460)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear {
            settings.refreshLaunchAtLoginStatus()
        }
    }

    private var guideBanner: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "menubar.arrow.up.rectangle")
                .font(.system(size: 22))
                .foregroundStyle(Color.accentColor)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                Text("使用说明")
                    .font(.headline)
                Text("按住 ⌘ (Command) 键，将需要收起的图标拖到小圆点左侧，箭头保留在圆点右侧。点击箭头收起或展开。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 1)
        )
    }
}
