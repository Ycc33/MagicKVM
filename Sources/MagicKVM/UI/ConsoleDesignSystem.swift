import MagicKVMCore
import SwiftUI

/// 主控制台左上方品牌状态徽标：黑曜石渐变玻璃微章 + 高精度双屏互联矢量图，彻底告别粗糙的纯绿底圆环图标
struct BrandHeroEmblem: View {
    let visualState: StatusBarVisualState
    let accentColor: Color

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.145, green: 0.165, blue: 0.215),
                            Color(red: 0.092, green: 0.106, blue: 0.142)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .overlay(
                    RadialGradient(
                        colors: [accentColor.opacity(0.28), Color.clear],
                        center: .center,
                        startRadius: 2,
                        endRadius: 28
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [accentColor.opacity(0.55), Color.white.opacity(0.10)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.85
                        )
                )

            Image(nsImage: StatusBarIconRenderer.image(for: visualState))
                .renderingMode(.template)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .frame(width: 26, height: 21)
                .foregroundStyle(.white.opacity(0.95))
        }
        .frame(width: 46, height: 46)
    }
}

/// 精绘 Apple Studio Display / 现代工作站显示器微缩插画（支持本机、macOS 对端、Windows 对端与休眠离线态）
struct StudioDisplayIllustration: View {
    let platform: PeerPlatform
    let seed: Int
    let isOnline: Bool
    let isLocal: Bool
    let width: CGFloat

    private var screenHeight: CGFloat { width * 0.64 }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                // 外壳钛金属精雕框
                RoundedRectangle(cornerRadius: max(3.5, width * 0.10), style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(white: 0.26),
                                Color(white: 0.13)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: width, height: screenHeight)
                    .overlay(
                        RoundedRectangle(cornerRadius: max(3.5, width * 0.10), style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(isOnline || isLocal ? 0.36 : 0.16),
                                        Color.white.opacity(0.06)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                ),
                                lineWidth: 0.8
                            )
                    )

                // 内部面板壁纸与 OS 微细节
                ZStack {
                    RoundedRectangle(cornerRadius: max(2, width * 0.065), style: .continuous)
                        .fill(screenGradient)

                    if isOnline || isLocal {
                        // 玻璃微光斜反射
                        LinearGradient(
                            colors: [Color.white.opacity(0.22), Color.clear],
                            startPoint: .topLeading,
                            endPoint: .center
                        )
                        .clipShape(RoundedRectangle(cornerRadius: max(2, width * 0.065), style: .continuous))

                        if platform == .macos || isLocal {
                            VStack {
                                // 顶部极细菜单栏
                                Capsule()
                                    .fill(Color.white.opacity(0.28))
                                    .frame(width: width * 0.62, height: max(1.5, width * 0.032))
                                    .padding(.top, max(2, width * 0.045))
                                Spacer()
                                // 底部悬浮毛玻璃 Dock 条
                                Capsule()
                                    .fill(Color.white.opacity(0.45))
                                    .frame(width: width * 0.44, height: max(2, width * 0.052))
                                    .padding(.bottom, max(2, width * 0.055))
                            }
                        } else {
                            // Windows 四格极简视窗光斑与居底任务栏
                            VStack {
                                Spacer()
                                Grid(horizontalSpacing: 1.5, verticalSpacing: 1.5) {
                                    GridRow {
                                        RoundedRectangle(cornerRadius: 0.6).fill(.white.opacity(0.62))
                                            .frame(width: width * 0.09, height: width * 0.09)
                                        RoundedRectangle(cornerRadius: 0.6).fill(.white.opacity(0.48))
                                            .frame(width: width * 0.09, height: width * 0.09)
                                    }
                                    GridRow {
                                        RoundedRectangle(cornerRadius: 0.6).fill(.white.opacity(0.48))
                                            .frame(width: width * 0.09, height: width * 0.09)
                                        RoundedRectangle(cornerRadius: 0.6).fill(.white.opacity(0.62))
                                            .frame(width: width * 0.09, height: width * 0.09)
                                    }
                                }
                                Spacer()
                                Rectangle()
                                    .fill(Color.white.opacity(0.32))
                                    .frame(width: width - 6, height: max(1.8, width * 0.045))
                            }
                        }
                    } else {
                        // 离线待机微亮框线
                        RoundedRectangle(cornerRadius: max(1.5, width * 0.04), style: .continuous)
                            .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.6)
                            .padding(3)
                    }
                }
                .frame(width: width - 5, height: screenHeight - 5)
                .clipShape(RoundedRectangle(cornerRadius: max(2, width * 0.065), style: .continuous))
            }

            // 阳极氧化铝精致支架颈与薄底座
            Rectangle()
                .fill(
                    LinearGradient(
                        colors: [Color(white: 0.44), Color(white: 0.64)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: max(5, width * 0.16), height: max(3, width * 0.085))

            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color(white: 0.72), Color(white: 0.48)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: width * 0.40, height: max(2.2, width * 0.045))
        }
        .opacity(isOnline || isLocal ? 1.0 : 0.72)
    }

    private var screenGradient: LinearGradient {
        let colors: [Color]
        if isLocal {
            colors = [
                Color(red: 0.10, green: 0.56, blue: 0.94),
                Color(red: 0.22, green: 0.28, blue: 0.76)
            ]
        } else if !isOnline {
            colors = [
                Color(red: 0.12, green: 0.13, blue: 0.16),
                Color(red: 0.09, green: 0.10, blue: 0.12)
            ]
        } else if platform == .windows {
            colors = [
                Color(red: 0.12, green: 0.44, blue: 0.88),
                Color(red: 0.14, green: 0.24, blue: 0.62)
            ]
        } else if seed % 2 == 0 {
            colors = [
                Color(red: 0.12, green: 0.68, blue: 0.64),
                Color(red: 0.20, green: 0.36, blue: 0.78)
            ]
        } else {
            colors = [
                Color(red: 0.34, green: 0.56, blue: 0.92),
                Color(red: 0.44, green: 0.28, blue: 0.82)
            ]
        }
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

/// 统一连续圆角玻璃卡片容器（替代传统粗糙的 GroupBox）
struct ConsoleGlassCard<Content: View>: View {
    let cornerRadius: CGFloat
    let padding: CGFloat
    @ViewBuilder let content: () -> Content

    init(cornerRadius: CGFloat = 14, padding: CGFloat = 14, @ViewBuilder content: @escaping () -> Content) {
        self.cornerRadius = cornerRadius
        self.padding = padding
        self.content = content
    }

    var body: some View {
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.038), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.085), lineWidth: 0.6)
            )
    }
}

/// 统一章节标题栏（30×30 语义色圆角图标 + 主标题 + 副标题 + 右侧操作槽位）
struct ConsoleSectionHeader<Trailing: View>: View {
    let symbol: String
    let tint: Color
    let title: String
    let subtitle: String?
    @ViewBuilder let trailing: () -> Trailing

    init(
        symbol: String,
        tint: Color = .accentColor,
        title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing = { EmptyView() }
    ) {
        self.symbol = symbol
        self.tint = tint
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .fill(tint.opacity(0.14))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                            .strokeBorder(tint.opacity(0.24), lineWidth: 0.5)
                    )
                Image(systemName: symbol)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(tint)
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 1.5) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 8)
            trailing()
        }
    }
}

enum ConsoleButtonTone {
    case accent
    case orange
    case subtle
    case dangerSubtle
}

/// 现代高质感胶囊/连续圆角按钮（支持快捷键徽章、悬停微反馈与统一禁用态）
struct ConsolePillButton: View {
    let title: String
    let systemImage: String?
    let keycap: String?
    let tone: ConsoleButtonTone
    let compact: Bool
    let isDisabled: Bool
    let action: () -> Void

    @State private var isHovering = false

    init(
        _ title: String,
        systemImage: String? = nil,
        keycap: String? = nil,
        tone: ConsoleButtonTone = .subtle,
        compact: Bool = false,
        isDisabled: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.keycap = keycap
        self.tone = tone
        self.compact = compact
        self.isDisabled = isDisabled
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5.5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: compact ? 11 : 12, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: compact ? 11.5 : 12.5, weight: .medium))
                if let keycap {
                    ConsoleKeycap(text: keycap, onDarkAccent: tone == .accent || tone == .orange)
                }
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, compact ? 10 : 12)
            .padding(.vertical, compact ? 5 : 6.5)
            .background(backgroundView, in: RoundedRectangle(cornerRadius: compact ? 7.5 : 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: compact ? 7.5 : 9, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 0.6)
            )
            .contentShape(RoundedRectangle(cornerRadius: compact ? 7.5 : 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1.0)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.13)) {
                isHovering = hovering
            }
        }
    }

    private var foregroundColor: Color {
        switch tone {
        case .accent, .orange:
            return .white
        case .subtle:
            return .primary.opacity(isHovering && !isDisabled ? 1.0 : 0.90)
        case .dangerSubtle:
            return (isHovering && !isDisabled) ? .red : .secondary
        }
    }

    private var backgroundView: Color {
        switch tone {
        case .accent:
            return Color.accentColor.opacity(isHovering && !isDisabled ? 1.0 : 0.88)
        case .orange:
            return Color.orange.opacity(isHovering && !isDisabled ? 1.0 : 0.90)
        case .subtle:
            return Color.primary.opacity(isHovering && !isDisabled ? 0.11 : 0.06)
        case .dangerSubtle:
            return (isHovering && !isDisabled) ? Color.red.opacity(0.14) : Color.primary.opacity(0.055)
        }
    }

    private var borderColor: Color {
        switch tone {
        case .accent:
            return Color.white.opacity(0.18)
        case .orange:
            return Color.white.opacity(0.18)
        case .subtle:
            return Color.primary.opacity(isHovering && !isDisabled ? 0.18 : 0.10)
        case .dangerSubtle:
            return (isHovering && !isDisabled) ? Color.red.opacity(0.32) : Color.primary.opacity(0.09)
        }
    }
}

/// 仿物理键盘键帽微章
struct ConsoleKeycap: View {
    let text: String
    var onDarkAccent: Bool = false

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium, design: .rounded))
            .foregroundStyle(onDarkAccent ? Color.white.opacity(0.92) : Color.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                onDarkAccent ? Color.white.opacity(0.18) : Color.primary.opacity(0.065),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(
                        onDarkAccent ? Color.white.opacity(0.22) : Color.primary.opacity(0.10),
                        lineWidth: 0.5
                    )
            )
    }
}

/// 统一开关设置行
struct ConsoleToggleRow: View {
    let title: String
    let subtitle: String?
    @Binding var isOn: Bool

    init(_ title: String, subtitle: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.subtitle = subtitle
        self._isOn = isOn
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.vertical, 2)
    }
}

enum AppVersionInfo {
    static var shortVersionTag: String {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let raw, !raw.isEmpty {
            return raw.hasPrefix("v") ? raw : "v\(raw)"
        }
        return "dev"
    }
}
