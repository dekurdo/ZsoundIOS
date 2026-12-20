// Zsound iOS: Instagram-style Liquid Glass Tab Bar, Floating Mini Player, Full Player (Artwork/Lyrics, Scrubber, AirPlay), Queue & Sleep Timer.
import AVKit
import SwiftUI
import UIKit

// MARK: - Instagram-style Floating Liquid Glass Tab Bar

struct FloatingLiquidTabBar: View {
    @EnvironmentObject private var theme: ThemeManager
    @EnvironmentObject private var nav: NavigationCoordinator

    @Namespace private var tabGlassNS
    @State private var isDragging = false
    @State private var dragCenterX: CGFloat? = nil
    @State private var hoveredTab: AppTab? = nil

    private let barHeight: CGFloat = 58
    private let insetH: CGFloat = 5

    var body: some View {
        let p = theme.palette
        let tabs = AppTab.allCases

        GlassEffectContainer(spacing: 12) {
            tabBarContent(p: p, tabs: tabs)
                .frame(height: barHeight)
                .frame(maxWidth: 420)
                .zsGlassSurface(isCapsule: true, interactive: true)
                .scaleEffect(isDragging ? 1.018 : 1.0)
                .animation(.spring(response: 0.24, dampingFraction: 0.78), value: isDragging)
        }
    }

    @ViewBuilder
    private func tabBarContent(p: ZSPalette, tabs: [AppTab]) -> some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let slotWidth = (width - insetH * 2) / CGFloat(tabs.count)
            let activeTab = hoveredTab ?? nav.tab
            let restingX = insetH + slotWidth * (CGFloat(activeTab.rawValue) + 0.5)
            let minX = insetH + slotWidth * 0.5
            let maxX = width - insetH - slotWidth * 0.5
            let lensX = dragCenterX.map { rubberClamp($0, min: minX, max: maxX) } ?? restingX

            ZStack {
                let lensW = isDragging ? slotWidth * 1.16 : slotWidth
                let lensH: CGFloat = isDragging ? 60 : 48

                let lensShape = Capsule(style: .continuous)
                let lensTint: Color = p.isOLED
                    ? Color.white.opacity(isDragging ? 0.26 : 0.18)
                    : p.accent.opacity(isDragging ? 0.38 : 0.28)
                let lensRim: Color = p.isOLED ? Color.white.opacity(0.22) : p.accentLight.opacity(0.30)
                Color.clear
                    .frame(width: lensW, height: lensH)
                    .glassEffect(.regular.tint(lensTint).interactive(), in: lensShape)
                    .overlay(lensShape.strokeBorder(lensRim, lineWidth: 0.5).allowsHitTesting(false))
                    .glassEffectID("tabLens", in: tabGlassNS)
                    .offset(x: lensX - width / 2)
                    .animation(isDragging ? nil : .spring(response: 0.26, dampingFraction: 0.80), value: lensX)
                    .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isDragging)

                // Tab icons & labels with live proximity magnification under the glass lens
                HStack(spacing: 0) {
                    ForEach(tabs, id: \.self) { t in
                        let slotCenter = insetH + slotWidth * (CGFloat(t.rawValue) + 0.5)
                        let dist = abs(lensX - slotCenter)
                        let prox = max(0, 1 - dist / max(1, slotWidth))
                        let isSelected = activeTab == t
                        let iconScale: CGFloat = isDragging ? (1.0 + 0.14 * prox) : 1.0

                        VStack(spacing: 2) {
                            Image(systemName: isSelected ? t.activeIcon : t.icon)
                                .font(.system(size: 18, weight: isSelected ? .semibold : .medium))
                            Text(t.title)
                                .font(.system(size: 10, weight: isSelected ? .bold : .medium))
                                .lineLimit(1)
                        }
                        .foregroundColor(
                            isDragging
                                ? (prox > 0.45 ? (p.isOLED ? .white : p.accentLight) : p.textMuted)
                                : (isSelected ? (p.isOLED ? .white : p.textPrimary) : p.textMuted)
                        )
                        .scaleEffect(iconScale)
                        .frame(width: slotWidth, height: barHeight)
                        .contentShape(Rectangle())
                    }
                }
                .padding(.horizontal, insetH)
            }
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        let moved = abs(value.translation.width) > 6 || abs(value.translation.height) > 6
                        if moved {
                            if !isDragging { isDragging = true }
                            dragCenterX = value.location.x
                            let idx = tabIndex(at: value.location.x, slotWidth: slotWidth, count: tabs.count)
                            let candidate = tabs[idx]
                            if hoveredTab != candidate {
                                hoveredTab = candidate
                                Haptics.selection()
                            }
                        }
                    }
                    .onEnded { value in
                        let idx = tabIndex(at: value.location.x, slotWidth: slotWidth, count: tabs.count)
                        let target = tabs[idx]
                        nav.selectTab(target)
                        isDragging = false
                        dragCenterX = nil
                        hoveredTab = nil
                    }
            )
        }
    }

    private func tabIndex(at x: CGFloat, slotWidth: CGFloat, count: Int) -> Int {
        let raw = Int(floor((x - insetH) / max(1, slotWidth)))
        return min(max(0, raw), count - 1)
    }

    private func rubberClamp(_ x: CGFloat, min minVal: CGFloat, max maxVal: CGFloat) -> CGFloat {
        if x < minVal { return minVal - (minVal - x) * 0.22 }
        if x > maxVal { return maxVal + (x - maxVal) * 0.22 }
        return x
    }
}

// MARK: - Floating Mini Player Bar

struct MiniPlayerBar: View {
    let track: Track

    @EnvironmentObject private var theme: ThemeManager
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var offline: OfflineStore
    @EnvironmentObject private var nav: NavigationCoordinator

    @State private var dragX: CGFloat = 0

    var body: some View {
        let p = theme.palette
        let liked = library.isLiked(track.id)

        ZStack(alignment: .top) {
            HStack(spacing: 11) {
                Button {
                    Haptics.light()
                    withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
                        nav.fullPlayerPresented = true
                    }
                } label: {
                    HStack(spacing: 11) {
                        CachedAsyncImage(
                            urlString: sizedThumb(track.thumbnail, px: 140),
                            cornerRadius: 10,
                            fallbackURLString: sizedThumb(track.thumbnail, px: 340)
                        )
                        .id(track.id)
                        .frame(width: 40, height: 40)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title)
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundColor(p.textPrimary)
                                .lineLimit(1)
                            HStack(spacing: 4) {
                                Text(track.artist)
                                    .font(.system(size: 12))
                                    .foregroundColor(p.textMuted)
                                    .lineLimit(1)
                                if player.isCurrentTrackCached {
                                    Image(systemName: "arrow.down.circle.fill")
                                        .font(.system(size: 10.5))
                                        .foregroundColor(p.isOLED ? .white.opacity(0.65) : p.accentLight)
                                }
                                if let meta = player.streamMeta, meta.effectiveQuality == .zs || meta.isLossless {
                                    Text("· ZS Quality")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundColor(p.isOLED ? .white.opacity(0.75) : p.accentLight)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)

                Button {
                    let nowLiked = library.toggleLike(track)
                    if nowLiked { player.notifyLiked(track) }
                    player.showToast(nowLiked ? "Ajouté aux titres likés" : "Retiré des titres likés")
                } label: {
                    Image(systemName: liked ? "heart.fill" : "heart")
                        .font(.system(size: 19, weight: .semibold))
                        .foregroundColor(liked ? p.accentLight : p.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle(scale: 0.88))

                Button {
                    player.togglePlayPause()
                } label: {
                    ZStack {
                        let glyph = Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 19, weight: .bold))
                            .foregroundColor(p.textPrimary)
                        glyph.contentTransition(.symbolEffect(.replace))
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressScaleStyle(scale: 0.88))
            }
            .padding(.leading, 8)
            .padding(.trailing, 8)
            .frame(height: 56)

            // Top razor progress indicator (isolated so only this 2pt bar re-renders on clock ticks)
            MiniPlayerProgressBar(accentColor: p.isOLED ? .white : p.accentLight)
                .frame(height: 2)
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .frame(maxWidth: 420)
        .zsGlassSurface(cornerRadius: 22, isCapsule: false, interactive: true)
        .offset(x: dragX)
        .gesture(
            DragGesture(minimumDistance: 20)
                .onChanged { value in
                    if abs(value.translation.width) > abs(value.translation.height) {
                        dragX = value.translation.width * 0.35
                    }
                }
                .onEnded { value in
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                        dragX = 0
                    }
                    if value.translation.width < -65 {
                        player.next()
                    } else if value.translation.width > 65 {
                        player.previous()
                    }
                }
        )
    }
}

// MARK: - Full-Screen Player

struct FullPlayerView: View {
    @EnvironmentObject private var theme: ThemeManager
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var offline: OfflineStore
    @EnvironmentObject private var nav: NavigationCoordinator

    @State private var showLyrics = false
    @State private var lyrics: LyricsResult?
    @State private var lyricsLoading = false
    @State private var dismissOffsetY: CGFloat = 0
    @State private var ambientColor: Color? = nil

    private var track: Track? { player.current }

    var body: some View {
        let p = theme.palette
        let activeGlow = ambientColor ?? Color(hex: "1C1C24")
        GeometryReader { geo in
            let artSide = max(230, min(geo.size.width - 44, geo.size.height * 0.48))
            Group {
                if let track {
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 0) {
                            Capsule()
                                .fill(Color.white.opacity(0.24))
                                .frame(width: 36, height: 4)
                                .padding(.top, 10)

                            // Top Bar (calm, minimal, breathable)
                            HStack(spacing: 8) {
                                Button {
                                    Haptics.light()
                                    nav.fullPlayerPresented = false
                                } label: {
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 19, weight: .semibold))
                                        .foregroundColor(.white.opacity(0.88))
                                        .frame(width: 44, height: 44)
                                }

                                Text(player.source?.title ?? "Zsound")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundColor(.white.opacity(0.66))
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity)

                                Button {
                                    Haptics.light()
                                    nav.openTrackMenu(track)
                                } label: {
                                    Image(systemName: "ellipsis")
                                        .font(.system(size: 19, weight: .semibold))
                                        .foregroundColor(.white.opacity(0.88))
                                        .frame(width: 44, height: 44)
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.top, 4)

                            Spacer(minLength: 18)

                            // Center Stage: Heroic Full-Width Artwork <-> Synced Lyrics
                            ZStack {
                                if showLyrics {
                                    FullPlayerLyricsContainer(
                                        lyrics: lyrics,
                                        isLoading: lyricsLoading,
                                        onSeek: { player.seek(to: $0) }
                                    )
                                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
                                } else {
                                    FullPlayerArtworkStage(
                                        track: track,
                                        artSide: artSide,
                                        isPlaying: player.isPlaying,
                                        direction: player.trackChangeDirection,
                                        onNext: { player.next() },
                                        onPrevious: { player.previous() }
                                    )
                                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: max(artSide + 12, 240))
                            .padding(.horizontal, 22)

                            Spacer(minLength: 22)

                            // Clean Spotify-inspired hierarchy: Title/Artist left, Download + Like right
                            HStack(alignment: .center, spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    MarqueeText(
                                        text: track.title,
                                        font: .system(size: 22, weight: .heavy),
                                        color: Color(hex: "F5F5F7")
                                    )
                                    .id("marquee-\(track.id)")

                                    Button {
                                        Haptics.light()
                                        nav.openArtists(for: track)
                                    } label: {
                                        HStack(spacing: 4) {
                                            let artistDisplay = track.resolvedArtists.isEmpty
                                                ? track.artist
                                                : track.resolvedArtists.map(\.name).joined(separator: " • ")
                                            Text(artistDisplay)
                                                .font(.system(size: 15.5, weight: .medium))
                                                .foregroundColor(.white.opacity(0.72))
                                                .lineLimit(1)
                                            if track.resolvedArtists.count > 1 {
                                                Image(systemName: "chevron.right")
                                                    .font(.system(size: 11, weight: .semibold))
                                                    .foregroundColor(.white.opacity(0.48))
                                            }
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                                .clipped()

                                HStack(spacing: 4) {
                                    OfflineDownloadButton(track: track, compact: false, circleSize: 44)

                                    Button {
                                        let liked = library.toggleLike(track)
                                        if liked { player.notifyLiked(track) }
                                        player.showToast(liked ? "Ajouté aux titres likés" : "Retiré des titres likés")
                                    } label: {
                                        Image(systemName: library.isLiked(track.id) ? "heart.fill" : "heart")
                                            .font(.system(size: 23, weight: .medium))
                                            .foregroundColor(library.isLiked(track.id) ? (p.isOLED ? .white : p.accentLight) : .white.opacity(0.86))
                                            .frame(width: 44, height: 44)
                                    }
                                    .buttonStyle(PressScaleStyle(scale: 0.85))
                                }
                                .fixedSize()
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 22)

                            // Ultra-thin 3pt White Seek Scrubber
                            FullPlayerSeekSection { targetTime in
                                player.seek(to: targetTime)
                            }
                            .padding(.horizontal, 22)
                            .padding(.top, 18)

                            // 5 Centered Main Transport Controls
                            FullPlayerTransportBar(
                                isPlaying: player.isPlaying,
                                isBuffering: player.isBuffering && player.isLoading,
                                shuffle: player.shuffle,
                                repeatMode: player.repeatMode,
                                onToggleShuffle: { player.toggleShuffle() },
                                onPrevious: { player.previous() },
                                onTogglePlayPause: { player.togglePlayPause() },
                                onNext: { player.next() },
                                onCycleRepeat: { player.cycleRepeat() }
                            )
                            .padding(.horizontal, 18)
                            .padding(.top, 18)

                            // Clean Bottom Row: non-truncated Audio Output + • ZS Quality left, Lyrics/Sleep/Queue right
                            HStack(spacing: 8) {
                                DynamicAudioOutputButton(
                                    device: player.outputDevice,
                                    palette: p,
                                    showZSQuality: (player.streamMeta?.effectiveQuality == .zs || player.streamMeta?.isLossless == true)
                                )

                                Spacer(minLength: 4)

                                Button {
                                    Haptics.light()
                                    withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                                        showLyrics.toggle()
                                    }
                                    if showLyrics { Task { await loadLyrics(for: track) } }
                                } label: {
                                    Image(systemName: showLyrics ? "quote.bubble.fill" : "quote.bubble")
                                        .font(.system(size: 18, weight: .medium))
                                        .foregroundColor(showLyrics ? (p.isOLED ? .white : p.accentLight) : .white.opacity(0.62))
                                        .frame(width: 36, height: 36)
                                }

                                Button {
                                    Haptics.light()
                                    nav.activeSheet = .sleepTimer
                                } label: {
                                    ZStack(alignment: .topTrailing) {
                                        Image(systemName: (player.sleepTimerEnd != nil || player.sleepAtEndOfTrack) ? "moon.zzz.fill" : "moon.zzz")
                                            .font(.system(size: 17, weight: .medium))
                                            .foregroundColor((player.sleepTimerEnd != nil || player.sleepAtEndOfTrack) ? (p.isOLED ? .white : p.accentLight) : .white.opacity(0.62))
                                            .frame(width: 36, height: 36)
                                        if let rem = player.sleepRemainingText {
                                            Text(rem)
                                                .font(.system(size: 8.5, weight: .bold))
                                                .foregroundColor(.white)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(p.accent)
                                                .clipShape(Capsule())
                                        }
                                    }
                                }

                                Button {
                                    Haptics.light()
                                    nav.activeSheet = .queue
                                } label: {
                                    Image(systemName: "list.bullet")
                                        .font(.system(size: 18, weight: .semibold))
                                        .foregroundColor(.white.opacity(0.62))
                                        .frame(width: 36, height: 36)
                                }
                            }
                            .padding(.horizontal, 22)
                            .padding(.top, 20)
                            .padding(.bottom, 16)
                        }
                        .frame(minHeight: geo.size.height)

                        // Optional scrollable Synced Lyrics preview card below the main player
                        if let lyr = lyrics, !lyr.lines.isEmpty, !showLyrics {
                            Button {
                                Haptics.light()
                                withAnimation(.spring(response: 0.32, dampingFraction: 0.85)) {
                                    showLyrics = true
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 10) {
                                    HStack {
                                        Text("Paroles synchronisées")
                                            .font(.system(size: 14, weight: .bold))
                                            .foregroundColor(.white)
                                        Spacer()
                                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundColor(.white.opacity(0.7))
                                    }
                                    ForEach(Array(lyr.lines.prefix(5).enumerated()), id: \.offset) { _, line in
                                        Text(line.text)
                                            .font(.system(size: 16, weight: .semibold))
                                            .foregroundColor(.white.opacity(0.88))
                                            .multilineTextAlignment(.leading)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(18)
                                .background(
                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .fill(activeGlow.opacity(0.32))
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.6)
                                )
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 20)
                            .padding(.bottom, 32)
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .background {
                ZStack {
                    Color.black
                    if theme.dynamicGlow {
                        LinearGradient(
                            stops: [
                                .init(color: activeGlow.opacity(p.isOLED ? 0.44 : 0.60), location: 0.0),
                                .init(color: activeGlow.opacity(p.isOLED ? 0.16 : 0.24), location: 0.44),
                                .init(color: Color.black, location: 0.80),
                                .init(color: Color.black, location: 1.0),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .animation(.easeOut(duration: 0.45), value: ambientColor)
                    }
                }
                .ignoresSafeArea()
            }
        }
        .task(id: track?.id) {
            guard let cur = track else {
                ambientColor = nil
                lyrics = nil
                return
            }
            if !cur.thumbnail.isEmpty, let extracted = await DominantColorCache.extract(from: cur.thumbnail) {
                ambientColor = extracted
            }
            await loadLyrics(for: cur)
        }
        .clipShape(RoundedRectangle(cornerRadius: min(36, max(0, dismissOffsetY * 0.18)), style: .continuous))
        .scaleEffect(1.0 - min(0.04, max(0, dismissOffsetY) / 3500.0))
        .offset(y: dismissOffsetY)
        .gesture(
            DragGesture(minimumDistance: 20)
                .onChanged { value in
                    if value.translation.height > 0 && abs(value.translation.height) > abs(value.translation.width) {
                        dismissOffsetY = value.translation.height
                    }
                }
                .onEnded { value in
                    if value.translation.height > 110 || value.predictedEndTranslation.height > 200 {
                        Haptics.light()
                        withAnimation(.spring(response: 0.34, dampingFraction: 0.88)) {
                            nav.fullPlayerPresented = false
                            dismissOffsetY = 0
                        }
                    } else {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.80)) {
                            dismissOffsetY = 0
                        }
                    }
                }
        )
        .onChange(of: track?.id) { _ in
            if showLyrics, let t = track {
                Task { await loadLyrics(for: t) }
            } else {
                lyrics = nil
            }
        }
        .onChange(of: showLyrics) { on in
            UIApplication.shared.isIdleTimerDisabled = on && library.keepScreenAwakeLyrics
        }
        .onChange(of: library.keepScreenAwakeLyrics) { awake in
            UIApplication.shared.isIdleTimerDisabled = showLyrics && awake
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .sheet(item: Binding(
            get: { nav.fullPlayerPresented ? nav.activeSheet : nil },
            set: { nav.activeSheet = $0 }
        )) { sheet in
            SheetPresenter(sheet: sheet)
        }
    }

    private func loadLyrics(for track: Track) async {
        if let local = offline.localLyrics(for: track.id) {
            lyrics = local
            lyricsLoading = false
            return
        }
        if library.offlineMode {
            lyrics = nil
            lyricsLoading = false
            return
        }
        lyricsLoading = true
        lyrics = nil
        let res = await LyricsService.fetch(for: track)
        if player.current?.id == track.id {
            lyrics = res
        }
        lyricsLoading = false
    }
}

// MARK: - Full Player Artwork Stage & Transport Controls (Extracted for Zero Re-renders)

private struct FullPlayerArtworkStage: View {
    let track: Track
    let artSide: CGFloat
    let isPlaying: Bool
    let direction: Int
    let onNext: () -> Void
    let onPrevious: () -> Void

    @State private var dragX: CGFloat = 0

    var body: some View {
        let insertionEdge: Edge = direction >= 0 ? .trailing : .leading
        let removalEdge: Edge = direction >= 0 ? .leading : .trailing

        ZStack {
            CachedAsyncImage(
                urlString: sizedThumb(track.thumbnail, px: 720),
                cornerRadius: 12,
                fallbackURLString: sizedThumb(track.thumbnail, px: 140),
                keepPreviousImage: false
            )
            .id(track.id)
            .frame(width: artSide, height: artSide)
            .scaleEffect(isPlaying ? 1.0 : 0.94)
            .shadow(color: .black.opacity(0.52), radius: 22, y: 12)
            .animation(.spring(response: 0.42, dampingFraction: 0.76), value: isPlaying)
            .transition(
                .asymmetric(
                    insertion: .move(edge: insertionEdge)
                        .combined(with: .scale(scale: 0.93))
                        .combined(with: .opacity),
                    removal: .move(edge: removalEdge)
                        .combined(with: .scale(scale: 0.93))
                        .combined(with: .opacity)
                )
            )
        }
        .animation(.spring(response: 0.36, dampingFraction: 0.84), value: track.id)
        .offset(x: dragX)
        .rotationEffect(.degrees(Double(dragX) * 0.015))
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 16)
                .onChanged { value in
                    if abs(value.translation.width) > abs(value.translation.height) {
                        dragX = value.translation.width * 0.55
                    }
                }
                .onEnded { value in
                    if value.translation.width < -58 {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                            dragX = 0
                        }
                        onNext()
                    } else if value.translation.width > 58 {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.82)) {
                            dragX = 0
                        }
                        onPrevious()
                    } else {
                        withAnimation(.spring(response: 0.30, dampingFraction: 0.78)) {
                            dragX = 0
                        }
                    }
                }
        )
    }
}

private struct FullPlayerTransportBar: View {
    let isPlaying: Bool
    let isBuffering: Bool
    let shuffle: Bool
    let repeatMode: RepeatMode
    let onToggleShuffle: () -> Void
    let onPrevious: () -> Void
    let onTogglePlayPause: () -> Void
    let onNext: () -> Void
    let onCycleRepeat: () -> Void

    @EnvironmentObject private var theme: ThemeManager
    @State private var prevNudge: CGFloat = 0
    @State private var nextNudge: CGFloat = 0
    @State private var bufferAngle: Double = 0

    var body: some View {
        let p = theme.palette
        HStack {
            // Shuffle (>= 48pt hit target)
            Button {
                onToggleShuffle()
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: "shuffle")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundColor(shuffle ? p.accentLight : .white.opacity(0.46))
                    Circle()
                        .fill(p.accentLight)
                        .frame(width: 4.5, height: 4.5)
                        .scaleEffect(shuffle ? 1.0 : 0.01)
                        .opacity(shuffle ? 1 : 0)
                        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: shuffle)
                }
                .frame(width: 52, height: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle(scale: 0.88))
            .accessibilityLabel("Lecture aléatoire")

            Spacer()

            // Previous (>= 48pt hit target, left spring nudge)
            Button {
                prevNudge = -7
                withAnimation(.spring(response: 0.28, dampingFraction: 0.58)) {
                    prevNudge = 0
                }
                onPrevious()
            } label: {
                Image(systemName: "backward.end.fill")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundColor(p.textPrimary)
                    .offset(x: prevNudge)
                    .frame(width: 56, height: 56)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle(scale: 0.88))
            .accessibilityLabel("Précédent")

            Spacer()

            // Central Play / Pause (68pt clean white button, subtle dark depth, no clashing neon halo)
            Button {
                onTogglePlayPause()
            } label: {
                ZStack {
                    Circle()
                        .fill(Color.white)
                        .frame(width: 68, height: 68)
                        .shadow(color: .black.opacity(0.42), radius: 14, y: 6)

                    if isBuffering {
                        Circle()
                            .trim(from: 0, to: 0.28)
                            .stroke(Color.white.opacity(0.75), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                            .frame(width: 76, height: 76)
                            .rotationEffect(.degrees(bufferAngle))
                            .onAppear {
                                bufferAngle = 0
                                withAnimation(.linear(duration: 0.85).repeatForever(autoreverses: false)) {
                                    bufferAngle = 360
                                }
                            }
                    }

                    let glyph = Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 26, weight: .bold))
                        .foregroundColor(.black)
                        .offset(x: isPlaying ? 0 : 2)
                    glyph.contentTransition(.symbolEffect(.replace))
                }
                .frame(width: 76, height: 76)
                .contentShape(Circle())
            }
            .buttonStyle(PressScaleStyle(scale: 0.90))
            .accessibilityLabel(isPlaying ? "Pause" : "Lecture")

            Spacer()

            // Next (>= 48pt hit target, right spring nudge)
            Button {
                nextNudge = 7
                withAnimation(.spring(response: 0.28, dampingFraction: 0.58)) {
                    nextNudge = 0
                }
                onNext()
            } label: {
                Image(systemName: "forward.end.fill")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundColor(p.textPrimary)
                    .offset(x: nextNudge)
                    .frame(width: 56, height: 56)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle(scale: 0.88))
            .accessibilityLabel("Suivant")

            Spacer()

            // Repeat (>= 48pt hit target)
            Button {
                onCycleRepeat()
            } label: {
                VStack(spacing: 4) {
                    Image(systemName: repeatMode == .one ? "repeat.1" : "repeat")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundColor(repeatMode != .off ? p.accentLight : .white.opacity(0.46))
                    Circle()
                        .fill(p.accentLight)
                        .frame(width: 4.5, height: 4.5)
                        .scaleEffect(repeatMode != .off ? 1.0 : 0.01)
                        .opacity(repeatMode != .off ? 1 : 0)
                        .animation(.spring(response: 0.25, dampingFraction: 0.7), value: repeatMode)
                }
                .frame(width: 52, height: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle(scale: 0.88))
            .accessibilityLabel("Répéter")
        }
    }
}

// MARK: - Isolated PlaybackClock Observers & Synced Lyrics Stage

private struct MiniPlayerProgressBar: View {
    @EnvironmentObject private var clock: PlaybackClock
    let accentColor: Color

    private var progress: Double {
        guard clock.duration > 0 else { return 0 }
        return min(1, max(0, clock.currentTime / clock.duration))
    }

    var body: some View {
        GeometryReader { geo in
            let barW = max(0, geo.size.width - 24)
            Capsule()
                .fill(accentColor)
                .frame(width: barW * progress, height: 2)
                .padding(.horizontal, 12)
        }
    }
}

private struct FullPlayerSeekSection: View {
    @EnvironmentObject private var clock: PlaybackClock
    @EnvironmentObject private var theme: ThemeManager
    let onSeek: (Double) -> Void

    @State private var isDraggingSeek = false
    @State private var dragProgress: Double = 0

    var body: some View {
        let p = theme.palette
        VStack(spacing: 4) {
            SeekBar(
                progress: isDraggingSeek ? dragProgress : (clock.duration > 0 ? clock.currentTime / clock.duration : 0),
                isDragging: $isDraggingSeek,
                onDrag: { dragProgress = $0 },
                onCommit: { pVal in
                    if clock.duration > 0 {
                        onSeek(pVal * clock.duration)
                    }
                }
            )
            HStack {
                let shownNow = isDraggingSeek ? dragProgress * clock.duration : clock.currentTime
                let remaining = max(0, clock.duration - shownNow)
                Text(formatTime(shownNow))
                Spacer()
                Text("-\(formatTime(remaining))")
            }
            .font(.system(size: 12, weight: .medium).monospacedDigit())
            .foregroundColor(p.textMuted)
        }
    }
}

private struct FullPlayerLyricsContainer: View {
    @EnvironmentObject private var clock: PlaybackClock
    let lyrics: LyricsResult?
    let isLoading: Bool
    let onSeek: (Double) -> Void

    var body: some View {
        LyricsStageView(
            lyrics: lyrics,
            isLoading: isLoading,
            currentTime: clock.currentTime,
            onSeek: onSeek
        )
    }
}

private struct LyricsStageView: View {
    let lyrics: LyricsResult?
    let isLoading: Bool
    let currentTime: Double
    let onSeek: (Double) -> Void

    @EnvironmentObject private var theme: ThemeManager

    private var activeIndex: Int? {
        guard let lines = lyrics?.synced, !lines.isEmpty else { return nil }
        let t = currentTime + 0.25
        var last: Int?
        for (i, line) in lines.enumerated() {
            if line.time <= t { last = i } else { break }
        }
        return last
    }

    var body: some View {
        let p = theme.palette
        if isLoading {
            VStack(spacing: 12) {
                ProgressView().tint(p.accentLight)
                Text("Chargement des paroles…")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundColor(p.textMuted)
            }
        } else if let synced = lyrics?.synced, !synced.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        Spacer().frame(height: 60)
                        ForEach(Array(synced.enumerated()), id: \.element.id) { idx, line in
                            let isOn = idx == activeIndex
                            Button {
                                Haptics.selection()
                                onSeek(line.time)
                            } label: {
                                Text(line.text)
                                    .font(.system(size: 23, weight: .bold))
                                    .foregroundColor(isOn ? p.textPrimary : Color.white.opacity(0.32))
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .scaleEffect(isOn ? 1.02 : 1.0, anchor: .leading)
                                    .animation(.easeOut(duration: 0.22), value: isOn)
                            }
                            .buttonStyle(.plain)
                            .id(idx)
                        }
                        Spacer().frame(height: 80)
                    }
                    .padding(.horizontal, 4)
                }
                .scrollIndicators(.hidden)
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black, location: 0.14),
                            .init(color: .black, location: 0.86),
                            .init(color: .clear, location: 1.0),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .onChange(of: activeIndex) { idx in
                    guard let idx else { return }
                    withAnimation(.easeInOut(duration: 0.35)) {
                        proxy.scrollTo(idx, anchor: .center)
                    }
                }
            }
        } else if let plain = lyrics?.plain, !plain.isEmpty {
            ScrollView {
                Text(plain)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(p.textSecondary)
                    .lineSpacing(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 24)
            }
            .scrollIndicators(.hidden)
        } else {
            Text("Paroles indisponibles pour ce titre.")
                .font(.system(size: 15, weight: .medium))
                .foregroundColor(p.textMuted)
                .multilineTextAlignment(.center)
        }
    }
}

// MARK: - Seek Bar & AirPlay

private struct SeekBar: View {
    let progress: Double
    @Binding var isDragging: Bool
    let onDrag: (Double) -> Void
    let onCommit: (Double) -> Void

    @EnvironmentObject private var theme: ThemeManager

    var body: some View {
        let p = theme.palette
        let clamped = min(1, max(0, progress))
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let thumb: CGFloat = isDragging ? 14 : 9
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.22))
                    .frame(height: isDragging ? 5 : 3)

                Capsule()
                    .fill(Color.white)
                    .frame(width: width * clamped, height: isDragging ? 5 : 3)

                Circle()
                    .fill(Color.white)
                    .frame(width: thumb, height: thumb)
                    .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
                    .offset(x: (width - thumb) * clamped)
            }
            .frame(height: 28)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        isDragging = true
                        let next = min(1, max(0, val.location.x / width))
                        onDrag(next)
                    }
                    .onEnded { val in
                        let next = min(1, max(0, val.location.x / width))
                        isDragging = false
                        onCommit(next)
                    }
            )
        }
        .frame(height: 28)
    }
}

final class AirPlayPickerController: ObservableObject {
    weak var pickerView: AVRoutePickerView?

    func present() {
        guard let root = pickerView else { return }
        if let button = Self.findButton(in: root) {
            button.sendActions(for: .touchUpInside)
        }
    }

    private static func findButton(in view: UIView) -> UIButton? {
        if let btn = view as? UIButton { return btn }
        for sub in view.subviews {
            if let found = findButton(in: sub) { return found }
        }
        return nil
    }
}

private struct DynamicAudioOutputButton: View {
    let device: AudioOutputDevice
    let palette: ZSPalette
    let showZSQuality: Bool

    @StateObject private var pickerController = AirPlayPickerController()

    var body: some View {
        Button {
            Haptics.light()
            pickerController.present()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: device.symbolName)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(device.isExternal ? (palette.isOLED ? .white : palette.accentLight) : .white.opacity(0.72))
                Text(device.name)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundColor(device.isExternal ? .white : .white.opacity(0.72))
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .multilineTextAlignment(.leading)
                if showZSQuality {
                    Text("• ZS Quality")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(palette.isOLED ? .white.opacity(0.72) : palette.accentLight)
                        .fixedSize()
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleStyle(scale: 0.96))
        .background(
            AirPlayRouteHost(controller: pickerController)
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .allowsHitTesting(false)
        )
        .accessibilityLabel("Sortie audio : \(device.name)")
    }
}

private struct AirPlayRouteHost: UIViewRepresentable {
    let controller: AirPlayPickerController

    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.backgroundColor = .clear
        view.tintColor = .clear
        view.activeTintColor = .clear
        view.prioritizesVideoDevices = false
        controller.pickerView = view
        return view
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        controller.pickerView = uiView
    }
}

// MARK: - Queue Sheet & Sleep Timer Sheet

struct QueueSheetView: View {
    @EnvironmentObject private var theme: ThemeManager
    @EnvironmentObject private var player: PlayerEngine
    @EnvironmentObject private var library: LibraryStore

    var body: some View {
        let p = theme.palette
        let upcoming = player.queue.indices.contains(player.index + 1)
            ? Array(player.queue[(player.index + 1)...])
            : []

        ZStack {
            p.surface.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("File d'attente")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundColor(p.textPrimary)
                        if library.crossfadeSeconds > 0 {
                            Text("Fondu \(Int(library.crossfadeSeconds)) s")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundColor(p.accentLight)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(p.accent.opacity(0.18))
                                .clipShape(Capsule())
                        }
                        Spacer()
                        if !upcoming.isEmpty {
                            Button("Vider") {
                                player.clearUpcomingQueue()
                            }
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundColor(Color.red.opacity(0.9))
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 18)

                    if let cur = player.current {
                        Text("En cours")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(p.textMuted)
                            .padding(.horizontal, 20)

                        HStack(spacing: 12) {
                            CachedAsyncImage(urlString: sizedThumb(cur.thumbnail, px: 120), cornerRadius: 7)
                                .frame(width: 48, height: 48)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(cur.title)
                                    .font(.system(size: 15.5, weight: .semibold))
                                    .foregroundColor(p.accentLight)
                                    .lineLimit(1)
                                Text(cur.artist)
                                    .font(.system(size: 13))
                                    .foregroundColor(p.textMuted)
                                    .lineLimit(1)
                            }
                            Spacer()
                            AnimatedEqualizer(isPlaying: player.isPlaying)
                        }
                        .padding(.horizontal, 20)
                    }

                    Text("À suivre" + (player.source?.title != nil ? " · \(player.source!.title)" : ""))
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(p.textMuted)
                        .padding(.horizontal, 20)
                        .padding(.top, 6)

                    if upcoming.isEmpty && player.isBuildingMix {
                        HStack(spacing: 10) {
                            ProgressView().tint(p.accentLight)
                            Text("L'algorithme ZS prépare la suite…")
                                .font(.system(size: 14, weight: .medium))
                                .foregroundColor(p.accentLight)
                        }
                        .padding(.horizontal, 20)
                    } else if upcoming.isEmpty {
                        Text("Rien à suivre.")
                            .font(.system(size: 14))
                            .foregroundColor(p.textMuted)
                            .padding(.horizontal, 20)
                    } else {
                        ForEach(Array(upcoming.enumerated()), id: \.offset) { offset, track in
                            let qIndex = player.index + 1 + offset
                            HStack(spacing: 12) {
                                Button {
                                    player.playAt(qIndex)
                                } label: {
                                    HStack(spacing: 12) {
                                        CachedAsyncImage(urlString: sizedThumb(track.thumbnail, px: 120), cornerRadius: 7)
                                            .frame(width: 46, height: 46)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(track.title)
                                                .font(.system(size: 15, weight: .medium))
                                                .foregroundColor(p.textPrimary)
                                                .lineLimit(1)
                                            Text(track.artist)
                                                .font(.system(size: 12.5))
                                                .foregroundColor(p.textMuted)
                                                .lineLimit(1)
                                        }
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }

                                if offset > 0 {
                                    Button {
                                        player.moveQueueItemToNext(from: qIndex)
                                    } label: {
                                        Image(systemName: "arrow.up.to.line")
                                            .font(.system(size: 13.5, weight: .semibold))
                                            .foregroundColor(p.accentLight)
                                            .frame(width: 34, height: 34)
                                    }
                                    .accessibilityLabel("Lire juste après")
                                }

                                Button {
                                    player.removeFromQueue(at: qIndex)
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 14, weight: .semibold))
                                        .foregroundColor(p.textMuted)
                                        .frame(width: 36, height: 36)
                                }
                            }
                            .padding(.horizontal, 20)
                            .padding(.vertical, 3)
                        }
                    }

                    if library.autoplay {
                        Label("Lecture auto : une radio continuera après le dernier titre.", systemImage: "sparkles")
                            .font(.system(size: 13))
                            .foregroundColor(p.accentLight)
                            .padding(.horizontal, 20)
                            .padding(.top, 8)
                    }
                }
                .padding(.bottom, 32)
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

struct SleepTimerSheet: View {
    @EnvironmentObject private var theme: ThemeManager
    @EnvironmentObject private var player: PlayerEngine
    @Environment(\.dismiss) private var dismiss

    private let options = [15, 30, 45, 60]

    var body: some View {
        let p = theme.palette
        ZStack {
            p.surface.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 6) {
                Text("Minuteur de veille")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundColor(p.textPrimary)
                    .padding(.horizontal, 20)
                    .padding(.top, 20)
                    .padding(.bottom, 6)

                ForEach(options, id: \.self) { mins in
                    Button {
                        player.setSleepTimer(minutes: mins)
                        dismiss()
                    } label: {
                        HStack {
                            Text(mins == 60 ? "1 heure" : "\(mins) minutes")
                                .font(.system(size: 16, weight: .medium))
                                .foregroundColor(p.textPrimary)
                            Spacer()
                        }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 13)
                        .contentShape(Rectangle())
                    }
                }

                Button {
                    player.setSleepAtEndOfTrack(true)
                    dismiss()
                } label: {
                    HStack {
                        Text("Fin du titre en cours")
                            .font(.system(size: 16, weight: .medium))
                            .foregroundColor(player.sleepAtEndOfTrack ? p.accentLight : p.textPrimary)
                        Spacer()
                        if player.sleepAtEndOfTrack {
                            Image(systemName: "checkmark").foregroundColor(p.accentLight)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 13)
                    .contentShape(Rectangle())
                }

                if player.sleepTimerEnd != nil || player.sleepAtEndOfTrack {
                    Button {
                        player.setSleepTimer(minutes: nil)
                        dismiss()
                    } label: {
                        Text("Désactiver le minuteur")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(Color.red.opacity(0.9))
                            .padding(.horizontal, 20)
                            .padding(.vertical, 13)
                    }
                }
                Spacer()
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }
}

struct SheetPresenter: View {
    let sheet: ActiveSheet

    var body: some View {
        switch sheet {
        case .trackMenu(let track, let plId):
            TrackActionSheet(track: track, playlistId: plId)
        case .playlistPicker(let track):
            PlaylistPickerSheet(track: track)
        case .artistPicker(let track):
            ArtistPickerSheet(track: track)
        case .queue:
            QueueSheetView()
        case .sleepTimer:
            SleepTimerSheet()
        case .wrapped:
            ZSWrappedSheet()
        case .equalizer:
            EqualizerSheetView()
        case .playlistImport:
            PlaylistImportSheet()
        }
    }
}

// MARK: - 6-Band Equalizer & Sound FX Sheet

struct EqualizerSheetView: View {
    @EnvironmentObject private var theme: ThemeManager
    @EnvironmentObject private var library: LibraryStore
    @EnvironmentObject private var player: PlayerEngine

    var body: some View {
        let p = theme.palette
        let presets = EQPreset.allCases.filter { $0 != .custom || library.eqPreset == .custom }
        ZStack {
            p.surface.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack {
                        Text("Égaliseur audio")
                            .font(.system(size: 22, weight: .heavy))
                            .foregroundColor(p.textPrimary)
                        Spacer()
                        Button("Réinitialiser") {
                            Haptics.light()
                            library.resetEQ()
                            player.syncDSP()
                        }
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(p.accentLight)
                    }
                    .padding(.top, 18)

                    Toggle(isOn: $library.eqEnabled) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Activer l'égaliseur")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundColor(p.textPrimary)
                            Text("DSP 6 bandes en temps réel · Zéro latence")
                                .font(.system(size: 12.5))
                                .foregroundColor(p.textMuted)
                        }
                    }
                    .tint(p.accent)
                    .onChange(of: library.eqEnabled) { _ in player.syncDSP() }
                    .padding(14)
                    .background(p.cardFill)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(presets) { preset in
                                let isOn = library.eqPreset == preset
                                Button {
                                    Haptics.selection()
                                    library.selectEQPreset(preset)
                                    player.syncDSP()
                                } label: {
                                    Text(preset.title)
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundColor(isOn ? .white : p.textSecondary)
                                        .padding(.horizontal, 14)
                                        .frame(height: 34)
                                        .background(isOn ? p.accent : p.cardFill)
                                        .clipShape(Capsule())
                                }
                            }
                        }
                    }

                    EQCurvePreview(
                        bands: library.eqBands,
                        bassBoost: library.bassBoostDb,
                        enabled: library.eqEnabled
                    )
                    .frame(height: 112)

                    VStack(spacing: 10) {
                        ForEach(0..<ZSEqualizerDSP.labels.count, id: \.self) { i in
                            let val = i < library.eqBands.count ? library.eqBands[i] : 0.0
                            HStack(spacing: 10) {
                                Text("\(ZSEqualizerDSP.labels[i]) Hz")
                                    .font(.system(size: 12.5, weight: .bold).monospacedDigit())
                                    .foregroundColor(p.textSecondary)
                                    .frame(width: 54, alignment: .leading)
                                Slider(
                                    value: Binding(
                                        get: { i < library.eqBands.count ? library.eqBands[i] : 0.0 },
                                        set: { newVal in
                                            library.setEQBand(i, gainDb: newVal)
                                            player.syncDSP()
                                        }
                                    ),
                                    in: -12...12,
                                    step: 0.5
                                )
                                .tint(library.eqEnabled ? p.accentLight : p.textMuted)
                                Text(String(format: "%+.1f dB", val))
                                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                                    .foregroundColor(library.eqEnabled ? p.accentLight : p.textMuted)
                                    .frame(width: 58, alignment: .trailing)
                            }
                        }
                    }
                    .padding(14)
                    .background(p.cardFill)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                    VStack(spacing: 12) {
                        HStack {
                            Label("Bass Boost", systemImage: "speaker.wave.3.fill")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(p.textPrimary)
                            Spacer()
                            Text(String(format: "+%.1f dB", library.bassBoostDb))
                                .font(.system(size: 13, weight: .bold).monospacedDigit())
                                .foregroundColor(p.accentLight)
                        }
                        Slider(value: $library.bassBoostDb, in: 0...6, step: 0.5)
                            .tint(p.accent)
                            .onChange(of: library.bassBoostDb) { val in
                                if val > 0 && !library.eqEnabled { library.eqEnabled = true }
                                player.syncDSP()
                            }

                        Divider().background(p.edge)

                        Toggle(isOn: $library.monoAudio) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Audio Mono")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundColor(p.textPrimary)
                                Text("Fusionne gauche et droite (utile avec un seul écouteur)")
                                    .font(.system(size: 12))
                                    .foregroundColor(p.textMuted)
                            }
                        }
                        .tint(p.accent)
                        .onChange(of: library.monoAudio) { _ in player.syncDSP() }
                    }
                    .padding(14)
                    .background(p.cardFill)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 32)
            }
            .scrollIndicators(.hidden)
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }
}

private struct EQCurvePreview: View {
    let bands: [Double]
    let bassBoost: Double
    let enabled: Bool

    @EnvironmentObject private var theme: ThemeManager

    var body: some View {
        let p = theme.palette
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let h = max(1, geo.size.height)
            let midY = h * 0.5
            let padX: CGFloat = 14
            let spanW = max(1, w - padX * 2)
            let points: [CGPoint] = (0..<6).map { i in
                let raw = (i < bands.count ? bands[i] : 0.0) + (i == 0 ? bassBoost : 0.0)
                let clamped = min(12.0, max(-12.0, raw))
                let x = padX + spanW * CGFloat(i) / 5.0
                let y = midY - CGFloat(clamped / 12.0) * (h * 0.38)
                return CGPoint(x: x, y: y)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(p.cardFill)
                Path { path in
                    path.move(to: CGPoint(x: padX, y: midY))
                    path.addLine(to: CGPoint(x: w - padX, y: midY))
                }
                .stroke(Color.white.opacity(0.12), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))

                Path { path in
                    guard let first = points.first else { return }
                    path.move(to: first)
                    for idx in 1..<points.count {
                        let prev = points[idx - 1]
                        let cur = points[idx]
                        let mid = CGPoint(x: (prev.x + cur.x) / 2, y: (prev.y + cur.y) / 2)
                        path.addQuadCurve(to: mid, control: prev)
                        if idx == points.count - 1 {
                            path.addQuadCurve(to: cur, control: mid)
                        }
                    }
                }
                .stroke(
                    enabled ? p.accentLight : p.textMuted.opacity(0.6),
                    style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round)
                )

                ForEach(0..<points.count, id: \.self) { idx in
                    Circle()
                        .fill(enabled ? p.accentLight : p.textMuted)
                        .frame(width: 8, height: 8)
                        .position(points[idx])
                }
            }
        }
    }
}
