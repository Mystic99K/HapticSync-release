import SwiftUI
import UniformTypeIdentifiers

private let mint = Color(red: 0.53, green: 0.96, blue: 0.77)
private let ink = Color(red: 0.035, green: 0.055, blue: 0.065)

struct ContentView: View {
    @StateObject private var player = HapticAudioPlayer()
    @StateObject private var library = TrackLibrary()
    @State private var selectedID = ""
    @State private var loadedID = ""
    @State private var loadedHapticURL: URL?
    @State private var showLibrary = false
    @State private var showSettings = false
    @State private var showLab = false
    @State private var dragging = false
    @State private var seekTime = 0.0
    @AppStorage("showArtwork") private var showArtwork = true
    @AppStorage("showGeneralIntensity") private var showStrength = true
    @AppStorage("showPlaybackOptions") private var showPlaybackOptions = true
    @AppStorage("showRange") private var showRange = true
    @AppStorage("hapticsEnabled") private var hapticsEnabled = true
    @AppStorage("repeatTrack") private var repeatTrack = false
    @AppStorage("autoNext") private var autoNext = true
    private var selected: TrackItem? { library.tracks.first { $0.id == selectedID } }

    var body: some View {
        ZStack {
            ink.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("HAPTIC LAB").font(.system(.caption, design: .monospaced)).tracking(3).foregroundColor(mint)
                            Text("Feel the music.").font(.system(.title, design: .rounded).weight(.bold))
                        }
                        Spacer()
                        Button { showSettings = true } label: {
                            Image(systemName: "slider.horizontal.3").font(.title3).padding(14).background(Color.white.opacity(0.07)).clipShape(Circle())
                        }.accessibilityLabel("Settings")
                    }
                    if showArtwork {
                        ZStack {
                            RoundedRectangle(cornerRadius: 32).fill(LinearGradient(gradient: Gradient(colors: [Color(red: 0.10, green: 0.25, blue: 0.24), ink]), startPoint: .topLeading, endPoint: .bottomTrailing))
                            PulseArtwork().stroke(mint, style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round)).padding(50)
                            VStack { Spacer(); HStack {
                                Label("BASS, IN MOTION", systemImage: "waveform").font(.system(.caption2, design: .monospaced))
                                Spacer()
                                Circle().fill(player.isPlaying ? mint : Color.gray).frame(width: 7, height: 7)
                            }.padding(24) }.foregroundColor(mint)
                        }.aspectRatio(1.16, contentMode: .fit).accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text(player.isPlaying ? "NOW FEELING" : "READY WHEN YOU ARE").font(.system(.caption2, design: .monospaced)).tracking(2).foregroundColor(mint)
                        Text(selected?.name ?? "Your next favorite feeling")
                            .font(.system(.title2, design: .rounded).weight(.bold)).fixedSize(horizontal: false, vertical: true)
                        Text(selected == nil ? "Open your library to get started." : (selected?.hapticURL == nil ? "Haptics generated as you listen" : "Audio + haptics"))
                            .font(.subheadline).foregroundColor(.gray)
                    }
                    VStack(spacing: 12) {
                        Slider(value: Binding(get: { dragging ? seekTime : player.currentTime }, set: { seekTime = $0 }), in: 0...max(player.duration, 0.01), onEditingChanged: { editing in
                            if editing { seekTime = player.currentTime; dragging = true }
                            else { dragging = false; player.seek(to: seekTime) }
                        }).accentColor(mint).disabled(!player.isReady).accessibilityLabel("Playback position")
                        HStack { Text(time(dragging ? seekTime : player.currentTime)); Spacer(); Text(time(player.duration)) }
                            .font(.system(.caption, design: .monospaced)).foregroundColor(.gray)
                        HStack(spacing: 40) {
                            Button { advance(-1) } label: { Image(systemName: "backward.end.fill").font(.title2) }.accessibilityLabel("Previous song")
                            Button {
                                if player.isPlaying || player.isStarting || player.isLoading || player.isBuffering { player.pause() }
                                else if !player.isReady || loadedID != selectedID, let track = selected { select(track) }
                                else { player.play() }
                            } label: {
                                ZStack {
                                    Circle().fill(mint).frame(width: 78, height: 78)
                                    if player.isStarting || player.isLoading || player.isBuffering { ProgressView().progressViewStyle(CircularProgressViewStyle(tint: ink)) }
                                    else { Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.title).foregroundColor(ink) }
                                }
                            }.accessibilityLabel(player.isPlaying || player.isStarting || player.isLoading || player.isBuffering ? "Pause" : "Play")
                            Button { advance(1) } label: { Image(systemName: "forward.end.fill").font(.title2) }.accessibilityLabel("Next song")
                        }.frame(maxWidth: .infinity).disabled(selected == nil)
                    }
                    Button { showLab=true } label: { Label("Experiment · A/B and diagnostics",systemImage:"waveform.path.ecg").font(.headline) }
                    if player.isBuffering { ProgressView("Preparing haptics…").font(.caption) }
                    if showPlaybackOptions {
                        HStack {
                            Button { repeatTrack.toggle(); if repeatTrack { autoNext = false } } label: { Label("Repeat", systemImage: "repeat.1").foregroundColor(repeatTrack ? mint : .gray) }
                            Spacer()
                            Button { autoNext.toggle(); if autoNext { repeatTrack = false } } label: { Label("Auto next", systemImage: "text.badge.plus").foregroundColor(autoNext ? mint : .gray) }
                        }.font(.subheadline)
                    }
                    if showStrength {
                        VStack(alignment: .leading, spacing: 16) {
                            Toggle("Feel the bass", isOn: $hapticsEnabled).toggleStyle(SwitchToggleStyle(tint: mint)).font(.headline)
                            if hapticsEnabled {
                                HStack {
                                    Text("Haptic intensity")
                                    Spacer()
                                    Text("\(Int((player.hapticMagnitude * 50).rounded()))%")
                                        .foregroundColor(mint).font(.system(.subheadline, design: .monospaced))
                                }.font(.subheadline)
                                Slider(value: $player.hapticMagnitude, in: 0...2)
                                    .accentColor(mint).disabled(player.syncHapticWithVolume)
                                    .accessibilityLabel("General haptic intensity")
                                Toggle("Follow phone volume", isOn: $player.syncHapticWithVolume)
                                    .font(.caption).toggleStyle(SwitchToggleStyle(tint: mint))
                            }
                        }.padding(22).background(Color.white.opacity(0.05)).cornerRadius(24)
                    }
                    if showRange {
                        HStack(spacing: 0) {
                            range("THUDS", "1–80 Hz")
                            Spacer()
                            Rectangle().fill(Color.white.opacity(0.12)).frame(width: 1, height: 30)
                            Spacer()
                            range("TEXTURE", "80–230 Hz")
                        }.padding(.horizontal, 16)
                    }
                    if let error = player.hapticError { Text(error).font(.caption).foregroundColor(.orange) }
                    Button { showLibrary = true } label: {
                        HStack { Image(systemName: "square.stack.fill"); Text("Your library").fontWeight(.semibold); Spacer(); Text("\(library.tracks.count)").foregroundColor(.gray); Image(systemName: "arrow.up.right") }
                            .padding(22).background(Color.white.opacity(0.07)).cornerRadius(22)
                    }
                }.padding(24).frame(maxWidth: 600)
                    .frame(maxWidth: .infinity)
            }
        }.foregroundColor(.white).preferredColorScheme(.dark).accentColor(mint)
        .sheet(isPresented: $showLibrary) {
            LibraryView(library: library, selectedID: selectedID, select: { track in select(track); showLibrary = false }, beforeDelete: { track in
                if track.id == selectedID { player.stop(); loadedID = ""; selectedID = "" }
            })
        }
        .sheet(isPresented: $showSettings) { settings }
        .sheet(isPresented: $showLab) { LabView(player:player) }
        .onChange(of: hapticsEnabled) { player.setHapticsEnabled($0) }
        .onAppear {
            player.setHapticsEnabled(hapticsEnabled)
            if selectedID.isEmpty { selectedID = library.tracks.first?.id ?? "" }
            player.onNextTrack = { advance(1) }
            player.onPreviousTrack = { advance(-1) }
            player.onPlaybackFinished = {
                if repeatTrack { player.seek(to: 0); player.play() }
                else if autoNext { advance(1) }
            }
        }
        .onReceive(library.$tracks) { tracks in
            if let current = tracks.first(where: { $0.id == loadedID }) {
                player.updateTrackName(current.name)
                if current.hapticURL != loadedHapticURL {
                    loadedHapticURL = current.hapticURL
                    player.updateHapticFile(current.hapticURL)
                }
            }
            if !tracks.contains(where: { $0.id == selectedID }) { selectedID = tracks.first?.id ?? "" }
        }
    }

    private func magnitudeSlider(_ title: String, value: Binding<Double>, maximum: Double = 3) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int((value.wrappedValue * 100).rounded()))%")
                    .foregroundColor(mint).font(.system(.subheadline, design: .monospaced))
            }.font(.subheadline)
            Slider(value: value, in: 0...maximum, step: 0.01).accentColor(mint).accessibilityLabel(title)
        }
    }

    private func range(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 6) { Text(label).font(.system(.caption2, design: .monospaced)).tracking(2).foregroundColor(.gray); Text(value).font(.subheadline).foregroundColor(mint) }
    }
    private var settings: some View {
        NavigationView {
            Form {
                Section(header: Text("Make it yours")) {
                    Toggle("Cover artwork", isOn: $showArtwork)
                    Toggle("Intensity controls", isOn: $showStrength)
                    Toggle("Repeat & auto next controls", isOn: $showPlaybackOptions)
                    Toggle("Frequency guide", isOn: $showRange)
                }
                Section(header: Text("Playback")) {
                    Toggle("Haptics enabled", isOn: $hapticsEnabled)
                    Toggle("Repeat this song", isOn: $repeatTrack).onChange(of: repeatTrack) { if $0 { autoNext = false } }
                    Toggle("Play next automatically", isOn: $autoNext).onChange(of: autoNext) { if $0 { repeatTrack = false } }
                }
                Section(header: Text("Advanced"), footer: Text("Layer magnitudes are scaled by the main intensity control. Settings are saved and apply during playback.")) {
                    magnitudeSlider("Thud magnitude", value: $player.tuning.thuds)
                    magnitudeSlider("Normal vibration magnitude", value: $player.tuning.vibration)
                    magnitudeSlider("Kick magnitude", value: $player.tuning.kicks, maximum: 3)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Dynamic range")
                            Spacer()
                            Text(String(format: "%.2f×", player.tuning.dynamicRange)).foregroundColor(mint)
                        }.font(.subheadline)
                        Slider(value: $player.tuning.dynamicRange, in: 0...3, step: 0.01)
                            .accentColor(mint).accessibilityLabel("Dynamic range")
                        Text("Lower: more even strength · Higher: more contrast")
                            .font(.caption2).foregroundColor(.secondary)
                    }
                    Button("Reset advanced defaults") { player.tuning = HapticTuning() }
                }
                Section(header: Text("Library"), footer: Text("Bundled songs can be removed from the library, but their files remain inside the installed app. Imported songs can be deleted from storage.")) {
                    Button("Restore removed bundled songs") { do { try library.restoreBundled() } catch { library.error = error.localizedDescription } }
                    if let error = library.error { Text(error).foregroundColor(.orange) }
                }
                Section(header: Text("Haptic mapping"), footer: Text("These ranges describe the music being mapped. Motor frequency is not directly controlled. Haptics are generated progressively on this phone. Open Haptic Lab for comparisons and measurement tools.")) {
                    Text("Thuds below 80 Hz · texture to 230 Hz")
                    Text("Kicks overlay the bass without silence.")
                }
            }.navigationTitle("Settings").toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showSettings = false } } }
        }.preferredColorScheme(.dark).accentColor(mint)
    }
    private func select(_ track: TrackItem) {
        selectedID = track.id
        loadedID = track.id
        loadedHapticURL = track.hapticURL
        player.loadTracks(audioURL: track.audioURL, hapticAudioURL: track.hapticURL, trackName: track.name, trackID:track.id)
        player.play()
    }
    private func advance(_ delta: Int) {
        guard !library.tracks.isEmpty else { return }
        let current = library.tracks.firstIndex { $0.id == selectedID } ?? 0
        select(library.tracks[(current + delta + library.tracks.count) % library.tracks.count])
    }
    private func time(_ value: Double) -> String { String(format: "%d:%02d", Int(max(0, value)) / 60, Int(max(0, value)) % 60) }
}

struct PulseArtwork: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let points: [(CGFloat, CGFloat)] = [(0,0.5),(0.18,0.5),(0.28,0.28),(0.40,0.78),(0.53,0.08),(0.66,0.72),(0.76,0.5),(1,0.5)]
        for (i, point) in points.enumerated() {
            let position = CGPoint(x: rect.minX + point.0 * rect.width, y: rect.minY + point.1 * rect.height)
            if i == 0 { p.move(to: position) } else { p.addLine(to: position) }
        }
        return p
    }
}

private struct ShareFiles: Identifiable { let id = UUID(); let urls: [URL] }
private struct ShareSheet: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            if let folder = urls.first?.deletingLastPathComponent(), folder.lastPathComponent.hasPrefix("Export-") {
                try? FileManager.default.removeItem(at: folder)
            }
        }
        return controller
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

struct LibraryView: View {
    @ObservedObject var library: TrackLibrary
    let selectedID: String
    let select: (TrackItem) -> Void
    let beforeDelete: (TrackItem) -> Void
    @Environment(\.presentationMode) private var presentation
    @State private var search = ""
    @State private var importing = false
    @State private var renaming: TrackItem?
    @State private var renameText = ""
    @State private var deleting: TrackItem?
    @State private var sharing: ShareFiles?
    private var filtered: [TrackItem] { library.tracks.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) } }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                HStack { Image(systemName: "magnifyingglass"); TextField("Find a feeling", text: $search) }.padding(14).background(Color.white.opacity(0.06)).cornerRadius(14).padding()
                if library.busy {
                    VStack(spacing: 8) {
                        ProgressView(library.operation, value: library.progress).font(.caption)
                        Button("Cancel") { library.cancelWork() }
                    }.padding()
                }
                if let error = library.error { Text(error).foregroundColor(.orange).font(.caption).padding(.horizontal) }
                if filtered.isEmpty { Text(search.isEmpty ? "Import your first song to get started." : "No matching songs.").foregroundColor(.secondary).padding() }
                List {
                    Section(footer: Text("Import a song and play it to generate haptics progressively. A supplied AHAP is used for the Original comparison. Use the ••• menu to rename, export or delete.")) {
                        ForEach(filtered) { track in
                            HStack(spacing: 12) {
                                Button { select(track) } label: {
                                    HStack(spacing: 14) {
                                        Image(systemName: track.id == selectedID ? "waveform" : "music.note").foregroundColor(mint).frame(width: 40, height: 44).background(mint.opacity(0.08)).cornerRadius(10)
                                        VStack(alignment: .leading, spacing: 5) {
                                            Text(track.name).font(.subheadline).foregroundColor(.primary).lineLimit(2)
                                            Text((track.bundled ? "Included" : "Imported") + (track.hapticURL == nil ? " · Analyze on playback" : " · Haptics ready")).font(.caption2).foregroundColor(.secondary)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                }.buttonStyle(PlainButtonStyle())
                                Menu {
                                    if track.hapticURL == nil {
                                        Button("Generate haptics") { library.generateHaptics(for: track) }
                                    }
                                    Button("Rename", action: { renameText = track.name; renaming = track })
                                    Button("Export audio & haptics") { library.export(track) { sharing = ShareFiles(urls: $0) } }
                                    Button(track.bundled ? "Remove from library" : "Delete files") { deleting = track }
                                } label: { Image(systemName: "ellipsis").frame(width: 32, height: 44) }.accessibilityLabel("Manage \(track.name)")
                            }.padding(.vertical, 5)
                        }
                    }
                }.listStyle(InsetGroupedListStyle()).disabled(library.busy)
            }.navigationTitle("Your library")
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) { Button("Done") { presentation.wrappedValue.dismiss() } }
                    ToolbarItem(placement: .navigationBarTrailing) { Button { importing = true } label: { Image(systemName: "plus") }.accessibilityLabel("Import songs").disabled(library.busy) }
                }
        }.preferredColorScheme(.dark).accentColor(mint)
            .fileImporter(isPresented: $importing, allowedContentTypes: [.audio, UTType(filenameExtension: "ahap") ?? .data], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): library.importFiles(urls) {}
                case .failure(let error): library.error = error.localizedDescription
                }
            }
            .sheet(item: $sharing, onDismiss: { /* Export files remain available until the share extension has finished. */ }) { ShareSheet(urls: $0.urls) }
            .sheet(item: $renaming) { track in
                NavigationView {
                    Form { TextField("Song name", text: $renameText) }.navigationTitle("Rename song")
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { renaming = nil } }
                            ToolbarItem(placement: .confirmationAction) { Button("Save") {
                                do { try library.rename(track, to: renameText); renaming = nil } catch { library.error = error.localizedDescription }
                            }.disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) }
                        }
                }.preferredColorScheme(.dark)
            }
            .alert(item: $deleting) { track in
                Alert(title: Text(track.bundled ? "Remove song?" : "Delete song files?"), message: Text(track.bundled ? "You can restore included songs in Settings." : "This deletes the imported audio and its haptic file from this app."), primaryButton: .destructive(Text(track.bundled ? "Remove" : "Delete")) {
                    do { beforeDelete(track); try library.delete(track) } catch { library.error = error.localizedDescription }
                }, secondaryButton: .cancel())
            }
    }
}
