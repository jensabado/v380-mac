import SwiftUI
import UIKit
import V380

/// Recording thumbnails are generated only for rows the user actually browses.
struct ThumbnailSegmentList: View {
    @ObservedObject var playback: PlaybackController
    @ObservedObject var thumbnails: RecordingThumbnailStore
    let fetchAllowed: Bool

    var body: some View {
        ScrollViewReader { proxy in
            List(playback.segments.reversed()) { segment in
                Button { playback.play(segment) } label: {
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 2).fill(SegmentColor.of(segment))
                            .frame(width: 4, height: 44)
                        RecordingThumbnail(image: thumbnails.image(config: playback.config, segment: segment))
                            .frame(width: 104, height: 59)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(PlaybackController.timeString(segment.start)) – \(PlaybackController.timeString(segment.end))")
                                .font(.callout.monospacedDigit())
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                            Text(SegmentList.describe(segment))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                    .padding(.vertical, 3)
                }
                .buttonStyle(.plain)
                .listRowBackground(segment == playback.current ? Color.accentColor.opacity(0.35) : Color.clear)
                .id(segment.id)
                .task(id: (RecordingThumbnailStore.key(config: playback.config, segment: segment) ?? "") + (fetchAllowed ? "-fetch" : "-cache")) {
                    // The parent has a chance to update its playback permission first.
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        thumbnails.request(config: playback.config, segment: segment, networkAllowed: fetchAllowed)
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(.ultraThinMaterial.opacity(0.9))
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay {
                if playback.segments.isEmpty {
                    switch playback.listState {
                    case .loading(let message):
                        VStack(spacing: 8) { ProgressView(); Text(message).font(.callout) }
                            .foregroundStyle(.white)
                    case .failed(let message):
                        VStack(spacing: 10) {
                            Text(message).font(.callout).multilineTextAlignment(.center)
                            Button("Retry") { playback.reloadList() }.buttonStyle(.borderedProminent)
                        }
                        .foregroundStyle(.white).padding(12)
                    default:
                        VStack(spacing: 8) {
                            Text("No recordings found").font(.callout)
                            Button("Refresh") { playback.reloadList() }.buttonStyle(.bordered)
                        }
                        .foregroundStyle(.white)
                    }
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if thumbnails.unavailable, fetchAllowed, !playback.segments.isEmpty {
                    Label("Previews unavailable · refresh to retry", systemImage: "exclamationmark.circle")
                        .font(.caption2).foregroundStyle(.secondary)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity)
                        .background(Color(white: 0.1))
                }
            }
            .padding(.horizontal, 10).padding(.bottom, 8)
            .onAppear { if let c = playback.current { proxy.scrollTo(c.id, anchor: .center) } }
        }
    }
}

struct RecordingThumbnail: View {
    let image: UIImage?

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                } else {
                    Image(systemName: "film")
                        .font(.title3)
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .accessibilityLabel(image == nil ? "Preview not yet available" : "Recording preview")
    }
}

/// A 24-hour timeline that can be zoomed into a 1-hour or 10-minute window.
private enum RecordingTimelineScale: Int, CaseIterable, Identifiable, Hashable {
    case day = 86400, hour = 3600, tenMinutes = 600
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .day: return "24h"
        case .hour: return "1h"
        case .tenMinutes: return "10m"
        }
    }
}

/// Only the scrub preview changes while dragging. One seek is sent on release.
struct SmartPlaybackTimeline: View {
    @ObservedObject var playback: PlaybackController
    @Binding var previewTime: UInt32?
    @State private var scale: RecordingTimelineScale = .day
    @State private var windowOffset = 0
    @State private var followsPlayback = true
    @GestureState private var pinching = false
    @State private var suppressSeek = false

    private var windowStart: UInt32 { playback.dayStart + UInt32(windowOffset) }
    private var windowEnd: UInt32 { windowStart + UInt32(scale.rawValue) }
    private var dayEnd: UInt32 { playback.dayStart + 86400 }

    var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 6) {
                Picker("Timeline range", selection: Binding(get: { scale }, set: { choose($0) })) {
                    ForEach(RecordingTimelineScale.allCases) { value in Text(value.label).tag(value) }
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("Timeline zoom")

                IconButton(symbol: "chevron.left", help: "Previous time window") { move(-1) }
                    .disabled(windowOffset == 0)
                IconButton(symbol: "chevron.right", help: "Next time window") { move(1) }
                    .disabled(windowOffset + scale.rawValue >= 86400)
                if playback.current != nil {
                    IconButton(symbol: "scope", help: "Follow playback position") {
                        followsPlayback = true
                        moveTo(playback.position)
                    }
                }
            }
            timeline
                .frame(height: 39)
        }
        .onChange(of: playback.dayStart) { _, _ in
            previewTime = nil
            scale = .day
            windowOffset = 0
            followsPlayback = true
        }
        .onChange(of: playback.config?.deviceKey) { _, _ in
            previewTime = nil
            scale = .day
            windowOffset = 0
            followsPlayback = true
        }
        .onChange(of: playback.position) { _, time in
            if followsPlayback, previewTime == nil, playback.current != nil,
               time >= playback.dayStart, time < dayEnd,
               time < windowStart || time >= windowEnd {
                moveTo(time)
            }
        }
    }

    private var timeline: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let start = windowStart, end = windowEnd
            let span = max(1, Double(scale.rawValue))
            let x: (UInt32) -> CGFloat = { t in
                CGFloat(Double(Int64(t) - Int64(start)) / span) * width
            }
            let visible = playback.segments.filter { $0.end > start && $0.start < end }

            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 5).fill(Color.white.opacity(0.12))
                    .frame(height: 17).offset(y: 5)
                ForEach(visible) { segment in
                    let left = x(max(start, segment.start))
                    let right = x(min(end, segment.end))
                    Rectangle().fill(SegmentColor.of(segment))
                        .frame(width: max(1, right - left), height: 17)
                        .offset(x: left, y: 5)
                }
                if playback.current != nil, playback.position >= start, playback.position < end {
                    Rectangle().fill(.white).frame(width: 2, height: 27)
                        .offset(x: min(max(0, x(playback.position) - 1), width - 2))
                }
                if let t = previewTime, t >= start, t < end {
                    Rectangle().fill(Color.accentColor).frame(width: 3, height: 28)
                        .offset(x: min(max(0, x(t) - 1.5), width - 3))
                }
                ForEach(0..<5) { index in
                    let t = start + UInt32(scale.rawValue * index / 4)
                    let label = t == dayEnd ? "24:00" : String(PlaybackController.timeString(t).prefix(5))
                    Text(label).font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.65))
                        .position(x: min(max(21, x(t)), max(21, width - 21)), y: 32)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard !pinching, !suppressSeek else { return }
                    previewTime = time(at: value.location.x, width: width)
                }
                .onEnded { value in
                    guard !pinching, !suppressSeek else { previewTime = nil; return }
                    let time = time(at: value.location.x, width: width)
                    previewTime = nil
                    followsPlayback = true
                    // Existing SD-card behavior seeks to the current recording or the next
                    // recorded segment in a gap; it never fabricates missing footage.
                    playback.play(at: time)
                })
            .simultaneousGesture(MagnifyGesture()
                .updating($pinching) { _, state, _ in state = true }
                .onChanged { _ in suppressSeek = true; previewTime = nil }
                .onEnded { value in
                    let anchor = time(at: value.startAnchor.x * width, width: width)
                    if value.magnification > 1.2 { zoomIn(around: anchor) }
                    else if value.magnification < 0.83 { zoomOut(around: anchor) }
                    // The simultaneous drag may end in the same event cycle.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { suppressSeek = false }
                })
            .onChange(of: pinching) { _, active in
                if !active {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { suppressSeek = false }
                }
            }
            .accessibilityLabel("Recording timeline")
            .accessibilityHint("Drag to preview and release to seek; choose a range to zoom.")
        }
    }

    private func time(at px: CGFloat, width: CGFloat) -> UInt32 {
        let seconds = Int(min(max(0, Double(px / width)), 1) * Double(scale.rawValue))
        return windowStart + UInt32(min(scale.rawValue - 1, seconds))
    }

    private func choose(_ next: RecordingTimelineScale, around focus: UInt32? = nil) {
        guard next != scale else { return }
        let anchor: UInt32
        if let focus { anchor = focus }
        else if let previewTime { anchor = previewTime }
        else if playback.current != nil, playback.position >= windowStart, playback.position < windowEnd {
            anchor = playback.position
        } else if scale == .day, let latest = playback.segments.last {
            anchor = latest.start
        } else {
            anchor = windowStart + UInt32(scale.rawValue / 2)
        }
        previewTime = nil
        if focus != nil { followsPlayback = false }
        scale = next
        moveTo(anchor)
    }

    private func moveTo(_ time: UInt32) {
        let seconds = min(max(0, Int64(time) - Int64(playback.dayStart)), 86399)
        windowOffset = Int(seconds) / scale.rawValue * scale.rawValue
    }

    private func move(_ direction: Int) {
        previewTime = nil
        followsPlayback = false
        windowOffset = min(max(0, windowOffset + direction * scale.rawValue), 86400 - scale.rawValue)
    }

    private func zoomIn(around anchor: UInt32) {
        switch scale {
        case .day: choose(.hour, around: anchor)
        case .hour: choose(.tenMinutes, around: anchor)
        case .tenMinutes: break
        }
    }
    private func zoomOut(around anchor: UInt32) {
        switch scale {
        case .day: break
        case .hour: choose(.day, around: anchor)
        case .tenMinutes: choose(.hour, around: anchor)
        }
    }
}

/// An honest cached preview of the selected recording, not a claim that the still
/// is the exact frame at the scrubbed timestamp. The source timestamp is shown separately.
struct RecordingScrubPreview: View {
    @ObservedObject var playback: PlaybackController
    @ObservedObject var thumbnails: RecordingThumbnailStore
    let time: UInt32

    var body: some View {
        let current = playback.segments.first { time >= $0.start && time < $0.end }
        let next = current == nil ? playback.segments.first { $0.start > time } : nil
        let segment = current ?? next

        VStack(spacing: 7) {
            Text(PlaybackController.timeString(time))
                .font(.title3.monospacedDigit().weight(.semibold))
            if let segment {
                RecordingThumbnail(image: thumbnails.image(config: playback.config, segment: segment))
                    .frame(width: 144, height: 81)
                if current != nil {
                    Text("Clip preview · starts \(PlaybackController.timeString(segment.start))")
                        .font(.caption2)
                } else {
                    Text("No footage here · next \(PlaybackController.timeString(segment.start))")
                        .font(.caption2)
                }
            } else {
                Label("No recording at or after this time", systemImage: "clock")
                    .font(.caption)
            }
        }
        .foregroundStyle(.white)
        .padding(10)
        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
        .allowsHitTesting(false)
    }
}
