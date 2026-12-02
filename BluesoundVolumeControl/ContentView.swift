import SwiftUI
import WidgetKit

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var browser = PlayerBrowser()
    @State private var volume = 30.0
    @State private var status: String?
    @State private var volumeGeneration = 0
    @State private var sliderIsEditing = false
    @State private var widgetName = ""
    @State private var widgetNameOwner: String?
    @State private var playersExpanded = false
    @FocusState private var widgetNameFocused: Bool

    var body: some View {
        NavigationStack {
            List {
                Section {
                    DisclosureGroup(isExpanded: $playersExpanded) {
                        if browser.players.isEmpty {
                            Text(browser.statusMessage)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(browser.listedPlayers) { player in
                                Button {
                                    select(player)
                                } label: {
                                    HStack {
                                        VStack(alignment: .leading) {
                                            Text(browser.displayName(for: player))
                                            Text("\(player.host):\(player.port)")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        if player.id == browser.selected?.id {
                                            Image(systemName: "checkmark")
                                                .foregroundStyle(.tint)
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    } label: {
                        Text("Players")
                    }
                }

                if !browser.players.isEmpty, !browser.statusMessage.isEmpty {
                    Text(browser.statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let selected = browser.selected {
                    Section {
                        TextField("Name on widget", text: $widgetName)
                            .focused($widgetNameFocused)
                            .submitLabel(.done)
                            .textInputAutocapitalization(.words)
                            .autocorrectionDisabled()
                            .onSubmit { commitWidgetName() }

                        VStack(alignment: .leading, spacing: 12) {
                            Text("\(Int(volume))")
                                .font(.system(size: 48, weight: .semibold, design: .rounded))
                                .frame(maxWidth: .infinity)

                            Slider(
                                value: $volume,
                                in: 0...100,
                                step: 1,
                                onEditingChanged: { editing in
                                    let wasEditing = sliderIsEditing
                                    sliderIsEditing = editing
                                    if wasEditing && !editing {
                                        Task { await applyVolume() }
                                    }
                                }
                            )

                            HStack {
                                Button("Quieter", systemImage: "speaker.minus.fill") {
                                    Task { await step(-5) }
                                }
                                .buttonStyle(.borderless)
                                Spacer()
                                Button("Louder", systemImage: "speaker.plus.fill") {
                                    Task { await step(5) }
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        .padding(.vertical, 4)

                        if let status {
                            Text(status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } header: {
                        Text(browser.displayName(for: selected))
                    }
                }
            }
            .navigationTitle("Bluesound")
            .toolbar {
                Button("Scan", systemImage: "arrow.clockwise") {
                    browser.start(force: true)
                }
                .disabled(browser.isScanning)
            }
            .safeAreaInset(edge: .bottom) {
                Text("Add a widget for each player. Touch and hold a widget to choose which player it controls.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
            }
        }
        .task {
            browser.start()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                browser.start()
            }
        }
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            while !Task.isCancelled {
                await syncVolumes()
                try? await Task.sleep(for: .seconds(PlayerStore.foregroundPollInterval))
            }
        }
        .onChange(of: widgetNameFocused) { _, focused in
            if !focused {
                commitWidgetName()
            }
        }
        .task(id: browser.selected?.id) {
            commitWidgetName()
            loadWidgetName()
            await refreshVolume()
        }
    }

    private func loadWidgetName() {
        guard let selected = browser.selected else {
            widgetName = ""
            widgetNameOwner = nil
            return
        }
        widgetName = browser.displayName(for: selected)
        widgetNameOwner = selected.id
    }

    private func commitWidgetName() {
        guard let owner = widgetNameOwner,
              let player = browser.players.first(where: { $0.id == owner }) else { return }
        browser.setDisplayName(widgetName, for: player)
        if browser.selected?.id == owner {
            widgetName = browser.displayName(for: player)
        }
    }

    private func select(_ player: BluesoundPlayer) {
        browser.selected = player
        PlayerStore.save(player: player)
    }

    /// Re-reads every saved player and reloads widgets from that same snapshot.
    private func syncVolumes() async {
        let generation = volumeGeneration
        let levels = await VolumeSync.refreshPlayers(forceReload: true)
        guard generation == volumeGeneration, !sliderIsEditing else { return }
        guard let selected = browser.selected, let level = levels[selected.id] else { return }
        volume = Double(level)
        status = nil
    }

    private func refreshVolume() async {
        let generation = volumeGeneration
        guard let player = browser.selected else { return }
        if let saved = PlayerStore.lastVolume(for: player.id), (0...100).contains(saved) {
            volume = Double(saved)
        }
        do {
            let level = try await BluesoundClient.volume(of: player)
            guard generation == volumeGeneration else { return }
            guard (0...100).contains(level) else {
                status = "This player is using a fixed volume."
                return
            }
            volume = Double(level)
            status = nil
            PlayerStore.saveVolume(level, for: player.id)
            WidgetCenter.shared.reloadTimelines(ofKind: PlayerStore.widgetKind)
        } catch {
            guard generation == volumeGeneration else { return }
            status = "Can't reach \(browser.displayName(for: player)) at \(player.host):\(player.port)."
        }
    }

    private func applyVolume() async {
        volumeGeneration += 1
        let generation = volumeGeneration
        await sendVolume(Int(volume.rounded()), generation: generation)
    }

    private func step(_ delta: Int) async {
        let target = BluesoundClient.roundedStep(Int(volume.rounded()), delta: delta)
        volume = Double(target)
        volumeGeneration += 1
        await sendVolume(target, generation: volumeGeneration)
    }

    private func sendVolume(_ target: Int, generation: Int) async {
        guard let player = browser.selected else { return }
        do {
            let level = try await BluesoundClient.setVolume(target, of: player)
            _ = await VolumeSync.refreshPlayers(forceReload: true, pinned: [player.id: level])
            guard generation == volumeGeneration else { return }
            volume = Double(level)
            status = nil
        } catch {
            guard generation == volumeGeneration else { return }
            status = "Can't change the volume."
        }
    }
}

#Preview {
    ContentView()
}
