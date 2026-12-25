import SwiftUI
import V380

/// A small icon button (the shared recordings components use it; the Mac defines its own).
struct IconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.body.weight(.semibold)).frame(width: 36, height: 32)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .accessibilityLabel(help)
    }
}

/// SD-card recordings for one camera: video, transport, a day's timeline and its recordings.
struct RecordingsScreen: View {
    @ObservedObject var model: AppModel
    @ObservedObject var playback: PlaybackController
    @EnvironmentObject private var lock: AppLock
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("automaticRecordingThumbnails") private var automaticThumbnails = true
    @State private var screenVisible = false
    @State private var scrubTime: UInt32?
    @State private var zoom: CGFloat = 1
    /// The video pane's height, resizable with the handle under it (remembered).
    @AppStorage("recordingsVideoHeight") private var videoHeight: Double = 300
    @State private var dragStartHeight: Double?

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC") // camera local time, kept as if UTC (as everywhere in the app)
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        GeometryReader { geo in
        VStack(spacing: 0) {
            CameraChips(model: model)
            video
                .frame(height: clampedHeight(in: geo.size.height))
            resizeHandle(maxHeight: maxVideoHeight(in: geo.size.height))
            transport
            DayNavigator(playback: playback)
                .padding(.horizontal, 8).padding(.top, 6)
            SmartPlaybackTimeline(playback: playback, previewTime: $scrubTime)
                .padding(.horizontal, 12).padding(.vertical, 6)
            ThumbnailSegmentList(playback: playback, thumbnails: playback.thumbnails,
                                 fetchAllowed: canFetchThumbnails)
        }
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
        .navigationTitle(model.selectedCamera.map { "\($0.name) · Recordings" } ?? "Recordings")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            screenVisible = true
            model.setMode(.recordings)
            playback.renderer.view.resetZoom()
            updateThumbnailAccess()
        }
        .onChange(of: model.selectedCamera?.id) { _, _ in
            scrubTime = nil
            playback.renderer.view.resetZoom()
            zoom = 1
            updateThumbnailAccess()
        }
        .onChange(of: canFetchThumbnails) { _, _ in updateThumbnailAccess() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { scrubTime = nil }
            updateThumbnailAccess()
        }
        .onChange(of: lock.isLocked) { _, locked in
            if locked { scrubTime = nil }
            updateThumbnailAccess()
        }
        .onDisappear {
            screenVisible = false
            scrubTime = nil
            playback.thumbnails.suspend()
            model.setMode(.live)
        }
    }

    private var canFetchThumbnails: Bool {
        guard automaticThumbnails, screenVisible, scenePhase == .active,
              !lock.isLocked, model.mode == .recordings, playback.listState == .idle else { return false }
        switch playback.state {
        case .idle, .ended, .failed: return true
        default: return false // paused playback also holds a camera connection
        }
    }

    private func updateThumbnailAccess() {
        if canFetchThumbnails { playback.thumbnails.resume() }
        else { playback.thumbnails.suspend() }
    }

    private var video: some View {
        ZStack {
            Color.black
            // Recordings always show the complete encoded picture, including both
            // lenses on a dual-lens camera. Lens selection is exclusive to live view.
            VideoSurface(renderer: playback.renderer, onZoom: { zoom = $0 }, lens: .both)
            switch playback.state {
            case .loading(let message):
                VStack(spacing: 8) { ProgressView().tint(.white); Text(message).font(.callout) }.foregroundStyle(.white)
            case .failed(let message):
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.white).multilineTextAlignment(.center).padding()
            case .idle:
                Text(playback.current != nil ? "Playback stopped · press Play or choose a recording" :
                     (playback.segments.isEmpty ? "No recording selected" : "Pick a recording below or tap the timeline"))
                    .font(.callout).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.7))
                    .padding(.horizontal, 12)
            default:
                EmptyView()
            }
            if zoom > 1.01 {
                VStack {
                    HStack {
                        Spacer()
                        Button { playback.renderer.view.resetZoom() } label: {
                            Label(String(format: "%.1f×", zoom), systemImage: "arrow.down.right.and.arrow.up.left")
                                .font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent).controlSize(.mini)
                    }
                    Spacer()
                }
                .padding(8)
            }
            if let scrubTime {
                RecordingScrubPreview(playback: playback, thumbnails: playback.thumbnails, time: scrubTime)
            }
        }
    }

    private func maxVideoHeight(in total: CGFloat) -> CGFloat { max(160, total - 300) }

    private func clampedHeight(in total: CGFloat) -> CGFloat {
        min(max(CGFloat(videoHeight), 160), maxVideoHeight(in: total))
    }

    /// Drag to resize the video; double-tap to switch between compact and tall.
    private func resizeHandle(maxHeight: CGFloat) -> some View {
        Capsule().fill(Color.white.opacity(0.45)).frame(width: 44, height: 5)
            .frame(maxWidth: .infinity).frame(height: 18)
            .background(Color(white: 0.08))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 2)
                .onChanged { g in
                    let start = dragStartHeight ?? min(videoHeight, Double(maxHeight))
                    dragStartHeight = start
                    videoHeight = min(max(start + g.translation.height, 160), Double(maxHeight))
                }
                .onEnded { _ in dragStartHeight = nil })
            .onTapGesture(count: 2) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    videoHeight = videoHeight < Double(maxHeight) - 40 ? Double(maxHeight) : 300
                }
            }
            .accessibilityLabel("Resize video")
    }

    private var transport: some View {
        HStack(spacing: 4) {
            IconButton(symbol: "gobackward.10", help: "Back 10 seconds") { playback.skip(-10) }
            IconButton(symbol: playback.state == .playing ? "pause.fill" : "play.fill", help: "Play or pause") {
                if playback.state == .idle, let current = playback.current {
                    playback.play(current, from: playback.position)
                } else if playback.current == nil, let first = playback.segments.first {
                    playback.play(first)
                } else {
                    playback.togglePause()
                }
            }
            IconButton(symbol: "stop.fill", help: "Stop playback and browse previews") {
                playback.stop()
            }
            .disabled(playback.state == .idle)
            IconButton(symbol: "goforward.10", help: "Forward 10 seconds") { playback.skip(10) }
            Text(playback.current == nil ? "--:--:--" : Self.clock.string(from: Date(timeIntervalSince1970: TimeInterval(playback.position))))
                .font(.callout.monospacedDigit()).foregroundStyle(.white)
                .frame(minWidth: 72)
            Spacer()
            Menu {
                ForEach([1.0, 2, 4, 8, 16, 32], id: \.self) { s in
                    Button { playback.setSpeed(s) } label: {
                        if s == playback.speed { Label("\(Int(s))×", systemImage: "checkmark") } else { Text("\(Int(s))×") }
                    }
                }
            } label: {
                Text("\(Int(playback.speed))×").font(.callout.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Color.white.opacity(0.15), in: Capsule())
                    .foregroundStyle(.white)
            }
            IconButton(symbol: model.muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                       help: model.muted ? "Unmute" : "Mute") { model.setMuted(!model.muted) }
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(Color(white: 0.1))
    }
}
