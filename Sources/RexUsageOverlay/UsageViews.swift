import AppKit
import SwiftUI
import UsageModels

/// Root view inside the transparent Rex sidebar overlay panel.
struct RexUsageOverlayView: View {
    @State private var store = UsageStore()
    @State private var isExpanded: Bool
    @State private var showsDetail = false
    @State private var showsHidden = false
    @State private var isHoveringHandle = false
    @State private var dragStartHeight: CGFloat?
    @State private var dragStartMouseY: CGFloat?

    let onToggleExpanded: (Bool) -> Void
    let onResizeHeight: (CGFloat, Bool) -> Void
    let getCurrentHeight: () -> CGFloat
    let onQuit: () -> Void

    init(
        initialExpanded: Bool,
        onToggleExpanded: @escaping (Bool) -> Void,
        onResizeHeight: @escaping (CGFloat, Bool) -> Void,
        getCurrentHeight: @escaping () -> CGFloat,
        onQuit: @escaping () -> Void
    ) {
        _isExpanded = State(initialValue: initialExpanded)
        self.onToggleExpanded = onToggleExpanded
        self.onResizeHeight = onResizeHeight
        self.getCurrentHeight = getCurrentHeight
        self.onQuit = onQuit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isExpanded {
                resizeHandle
            } else {
                Rectangle()
                    .fill(Color.white.opacity(0.08))
                    .frame(height: 1)
            }
            header
            if isExpanded {
                Rectangle()
                    .fill(Color.white.opacity(0.06))
                    .frame(height: 1)
                content
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(red: 0.105, green: 0.110, blue: 0.125))
        .preferredColorScheme(.dark)
        .task { store.start() }
        .onDisappear { store.stop() }
    }

    /// Subtle top divider that acts as a vertical resize handle when expanded.
    private var resizeHandle: some View {
        ZStack {
            Rectangle()
                .fill(isHoveringHandle ? Color.white.opacity(0.28) : Color.white.opacity(0.10))
                .frame(height: isHoveringHandle ? 2 : 1)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 7)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHoveringHandle = hovering
            if hovering {
                NSCursor.resizeUpDown.push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { _ in
                    let mouseY = NSEvent.mouseLocation.y
                    if dragStartHeight == nil {
                        dragStartHeight = getCurrentHeight()
                        dragStartMouseY = mouseY
                    }
                    guard let startHeight = dragStartHeight, let startMouseY = dragStartMouseY else { return }
                    // AppKit screen coordinates have +Y upward, independent of window frame changes.
                    let next = max(110, startHeight + (mouseY - startMouseY))
                    onResizeHeight(next, false)
                }
                .onEnded { _ in
                    if let startHeight = dragStartHeight, let startMouseY = dragStartMouseY {
                        let next = max(110, startHeight + (NSEvent.mouseLocation.y - startMouseY))
                        onResizeHeight(next, true)
                    }
                    dragStartHeight = nil
                    dragStartMouseY = nil
                }
        )
    }

    private var header: some View {
        HStack(spacing: 5) {
            Button {
                isExpanded.toggle()
                onToggleExpanded(isExpanded)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Text("AI usage")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.9))
                }
            }
            .buttonStyle(.plain)

            Spacer(minLength: 0)
            freshness

            Button {
                withAnimation(.easeInOut(duration: 0.15)) { showsDetail.toggle() }
            } label: {
                Image(systemName: showsDetail ? "clock.fill" : "clock")
                    .font(.system(size: 10))
            }
            .buttonStyle(.plain)
            .foregroundStyle(showsDetail ? Color.accentColor : .secondary)
            .help(showsDetail ? "Hide reset times" : "Show reset times")

            Button {
                Task { await store.refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10))
                    .rotationEffect(.degrees(store.isRefreshing ? 360 : 0))
                    .animation(
                        store.isRefreshing
                            ? .linear(duration: 0.8).repeatForever(autoreverses: false)
                            : .default,
                        value: store.isRefreshing
                    )
            }
            .buttonStyle(.plain)
            .foregroundStyle(store.isRefreshing ? Color.accentColor : .secondary)
            .disabled(store.isRefreshing)
            .help(store.isRefreshing ? "Refreshing..." : "Refresh now")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .contextMenu {
            Button("Refresh now") { Task { await store.refresh() } }
            Button(showsDetail ? "Hide reset times" : "Show reset times") {
                showsDetail.toggle()
            }
            Button("Reset height") {
                onResizeHeight(280, true)
            }
            Divider()
            Button("Quit AI Usage Overlay") {
                onQuit()
            }
        }
    }

    @ViewBuilder
    private var freshness: some View {
        if store.isRefreshing {
            ProgressView().controlSize(.mini)
        } else {
            switch store.health {
            case .loading:
                ProgressView().controlSize(.mini)
            case .live:
                TimelineView(.periodic(from: store.snapshot.generatedAt, by: 60)) { context in
                    Text(Self.freshnessLabel(for: store.snapshot.generatedAt, now: context.date))
                        .font(.system(size: 8.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            case let .unreachable(reason):
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .help("Daemon unreachable: \(reason)")
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if store.snapshot.accounts.isEmpty && (store.snapshot.hidden ?? []).isEmpty {
            emptyState
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(UsageProvider.allCases, id: \.self) { provider in
                        let accounts = store.snapshot.accounts.filter { $0.provider == provider }
                        if !accounts.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(provider.displayName)
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .textCase(.uppercase)
                                    .padding(.bottom, 1)
                                ForEach(accounts) { account in
                                    AccountRow(account: account, showsDetail: showsDetail)
                                        .contextMenu {
                                            Button("Hide \(account.displayName)") {
                                                Task { await store.setHidden(account.id, true) }
                                            }
                                        }
                                }
                            }
                        }
                    }
                    hiddenList
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
        }
    }

    @ViewBuilder
    private var hiddenList: some View {
        let hidden = store.snapshot.hidden ?? []
        if !hidden.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { showsHidden.toggle() }
                } label: {
                    HStack(spacing: 3) {
                        Text("Hidden · \(hidden.count)")
                            .font(.system(size: 9, weight: .semibold))
                            .textCase(.uppercase)
                            .monospacedDigit()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 7, weight: .semibold))
                            .rotationEffect(.degrees(showsHidden ? 90 : 0))
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if showsHidden {
                    ForEach(hidden) { account in
                        HStack(spacing: 5) {
                            Text(account.displayName)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                            Button("Show") {
                                Task { await store.setHidden(account.id, false) }
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                            .disabled(store.isRefreshing)
                        }
                    }
                }
            }
        }
    }

    nonisolated static func freshnessLabel(for date: Date, now: Date = .now) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 60 { return "now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        return "\(hours / 24)d ago"
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("No data yet")
                .font(.system(size: 10.5, weight: .medium))
            Text("Start `aiusaged` to populate usage.")
                .font(.system(size: 9.5))
                .foregroundStyle(.secondary)
        }
        .padding(10)
    }
}

struct AccountRow: View {
    let account: UsageAccount
    var showsDetail = false
    var isMember = false
    @State private var showsMembers = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            header
            if showsDetail, let email = account.email {
                Text(email)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            switch account.state {
            case .ok, .stale:
                ForEach(groupedWindows, id: \.name) { group in
                    VStack(alignment: .leading, spacing: 2.5) {
                        if let name = group.name {
                            Text(name)
                                .font(.system(size: 8.5, weight: .medium))
                                .foregroundStyle(.tertiary)
                                .textCase(.uppercase)
                                .lineLimit(1)
                        }
                        ForEach(group.windows) { window in
                            UsageMeter(
                                window: window,
                                showsReset: showsDetail,
                                sourceDescription: account.isPool
                                    ? "\(account.reportingMemberCount(for: window))/\(memberCount) accounts reporting \(window.label)"
                                    : nil,
                                headroom: account.isPool
                                    ? account.headroomGains(for: window)
                                    : nil
                            )
                        }
                    }
                }
                if account.state == .stale { staleNote }
            case .signedOut:
                Text("Not signed in")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
            case .error:
                Text(account.detail ?? "Unavailable")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.red.opacity(0.8))
                    .lineLimit(2)
            }
            if account.isPool, missingMemberCount > 0 {
                Text("\(missingMemberCount) not reporting")
                    .font(.system(size: 8.5))
                    .foregroundStyle(.orange)
                    .help("Missing and stale readings are excluded from the average. Expand the pool for details.")
            }
            if showsMembers { memberList }
        }
        .padding(.vertical, isMember ? 1 : 2)
    }

    private var memberList: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(account.members ?? []) { member in
                AccountRow(account: member, showsDetail: showsDetail, isMember: true)
            }
        }
        .padding(.leading, 7)
        .overlay(alignment: .leading) {
            Rectangle().fill(.quaternary).frame(width: 1)
        }
        .padding(.top, 2)
    }

    private var memberCount: Int { account.members?.count ?? 0 }
    private var missingMemberCount: Int { memberCount - account.reportingMemberCount() }

    private var poolToggle: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) { showsMembers.toggle() }
        } label: {
            HStack(spacing: 2) {
                Text("\(account.reportingMemberCount())/\(memberCount)")
                    .font(.system(size: 8.5, weight: .medium))
                    .monospacedDigit()
                Image(systemName: "chevron.right")
                    .font(.system(size: 6.5, weight: .semibold))
                    .rotationEffect(.degrees(showsMembers ? 90 : 0))
            }
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(showsMembers
              ? "Hide pooled accounts"
              : "\(account.reportingMemberCount()) of \(memberCount) accounts reporting. Show each account.")
    }

    private var header: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(statusColor)
                .frame(width: isMember ? 4.5 : 5.5, height: isMember ? 4.5 : 5.5)
            Text(account.displayName)
                .font(.system(size: isMember ? 9.5 : 10.5, weight: isMember ? .medium : .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
            if let plan = account.plan {
                Text(plan)
                    .font(.system(size: 8.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 0.5)
                    .background(.quaternary, in: Capsule())
            }
            Spacer(minLength: 0)
            if account.isPool { poolToggle }
        }
        .help(account.email ?? account.displayName)
    }

    private var statusColor: Color {
        switch account.state {
        case .signedOut: .secondary.opacity(0.4)
        case .error: .red
        case .stale: .yellow
        case .ok: UsageMeter.tint(for: account.worstWindow?.usedFraction ?? 0)
        }
    }

    private var staleNote: some View {
        Text(showsDetail ? "Stale · \(staleAge) · \(account.detail ?? "refresh failed")"
                         : "Stale · \(staleAge)")
            .font(.system(size: 8.5))
            .foregroundStyle(.tertiary)
            .lineLimit(2)
    }

    private var staleAge: String {
        guard let updatedAt = account.updatedAt else { return "earlier" }
        return "\(max(1, Int(Date().timeIntervalSince(updatedAt) / 60)))m old"
    }

    private var groupedWindows: [(name: String?, windows: [UsageWindow])] {
        var order: [String?] = []
        var byGroup: [String?: [UsageWindow]] = [:]
        for window in account.windows {
            if byGroup[window.group] == nil { order.append(window.group) }
            byGroup[window.group, default: []].append(window)
        }
        return order.map { (name: $0, windows: byGroup[$0] ?? []) }
    }
}

struct UsageMeter: View {
    let window: UsageWindow
    var showsReset = false
    var sourceDescription: String? = nil
    var headroom: [HeadroomGain]? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 5) {
                Text(window.label)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: 24, alignment: .leading)

                GeometryReader { geometry in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(.quaternary)
                        Capsule()
                            .fill(UsageMeter.tint(for: window.usedFraction))
                            .frame(width: max(3, geometry.size.width * clampedFraction))
                    }
                }
                .frame(height: 4.5)

                Text("\(window.usedPercent)%")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(window.usedFraction >= 0.8 ? .primary : .secondary)
                    .frame(width: 28, alignment: .trailing)
                    .monospacedDigit()
            }

            if showsReset, let reset = resetText {
                Text(reset)
                    .font(.system(size: 8.5))
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 29)
            }
        }
        .help(helpText)
    }

    private var clampedFraction: Double { max(0, min(1, window.usedFraction)) }

    private var helpText: String {
        let usage = "\(window.usedPercent)% used"
        let reading = resetText.map { "\(usage) · \($0)" } ?? usage
        return sourceDescription.map { "\(reading)\n\($0)" } ?? reading
    }

    private var resetText: String? {
        if let headroom { return Self.headroomText(headroom) }
        guard let resetsAt = window.resetsAt else { return nil }
        return "resets \(Self.compactInterval(until: resetsAt))"
    }

    static func headroomText(_ gains: [HeadroomGain]) -> String? {
        guard !gains.isEmpty else { return nil }
        return gains.map { "+\($0.percent)% \($0.label)" }.joined(separator: " · ")
    }

    static func compactInterval(until date: Date, from now: Date = .now) -> String {
        let seconds = Int(date.timeIntervalSince(now))
        guard seconds > 0 else { return "now" }
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3600
        let minutes = (seconds % 3600) / 60
        if days > 0 { return hours > 0 ? "in \(days)d \(hours)h" : "in \(days)d" }
        if hours > 0 { return minutes > 0 ? "in \(hours)h \(minutes)m" : "in \(hours)h" }
        return "in \(max(1, minutes))m"
    }

    static func tint(for fraction: Double) -> Color {
        switch fraction {
        case ..<0.5: .green
        case ..<0.8: .orange
        default: .red
        }
    }
}
