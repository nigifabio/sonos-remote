import SwiftUI

/// Browses Favorites, Radio, Playlists, and the local Music Library, and plays
/// whatever's selected on the given group's coordinator. Favorites/tracks
/// play immediately; containers (playlists/albums/artists) can be drilled
/// into, or played whole via the trailing Play button.
struct LibraryView: View {
    let group: SonosGroup
    @EnvironmentObject var vm: SonosViewModel
    @Environment(\.dismiss) private var dismiss

    enum Root: String, CaseIterable, Identifiable {
        case favorites = "Favorites"
        case radio = "Radio"
        case playlists = "Playlists"
        case library = "Local Library"
        #if os(macOS)
        case myMac = "My Mac"
        #endif
        var id: String { rawValue }
        var objectID: String {
            switch self {
            case .favorites: return BrowseRoot.favorites
            case .radio: return ""
            case .playlists: return BrowseRoot.playlists
            case .library: return BrowseRoot.musicLibraryRoot
            #if os(macOS)
            case .myMac: return ""
            #endif
            }
        }
    }

    @State private var root: Root

    // Wide enough that every tab fits, the Mac having one more (My Mac).
    #if os(macOS)
    private static let sheetWidth: CGFloat = 580
    #else
    private static let sheetWidth: CGFloat = 460
    #endif

    init(group: SonosGroup, root: Root = .favorites) {
        self.group = group
        _root = State(initialValue: root)
    }
    @State private var path: [BrowseItem] = []
    @State private var items: [BrowseItem] = []
    @State private var isLoading = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                if !path.isEmpty {
                    Button {
                        path.removeLast()
                        Task { await load() }
                    } label: {
                        Image(systemName: "chevron.left")
                    }
                }
                Text(path.last?.title ?? root.rawValue)
                    .font(.headline)
                Spacer()
                Button("Close") { dismiss() }
            }
            .padding([.horizontal, .top])

            Picker("", selection: $root) {
                ForEach(Root.allCases) { r in Text(r.rawValue).tag(r) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding()
            .disabled(!path.isEmpty)
            .onChange(of: root) {
                path = []
                Task { await load() }
            }

            Divider()

            if isLoading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(items) { item in
                    LibraryRow(item: item, onTap: { await handleTap(item) }, onPlay: { await play(item) }, onQueue: { queue(item) })
                }
                .listStyle(.plain)
            }
        }
        .frame(width: Self.sheetWidth, height: 560)
        .bannerOverlay(vm)
        .task { await load() }
    }

    private func load() async {
        // Built-in list: no network, and the same in demo mode.
        if root == .radio {
            items = RadioStation.italian.map(\.browseItem)
            errorMessage = nil
            return
        }
        if vm.isDemo {
            items = vm.demoLibraryItems(root: root.rawValue, container: path.last)
            errorMessage = nil
            return
        }
        #if os(macOS)
        if root == .myMac {
            isLoading = true
            errorMessage = nil
            items = loadMyMacItems()
            if items.isEmpty { errorMessage = myMacEmptyMessage }
            isLoading = false
            return
        }
        #endif
        guard let device = group.coordinator else { return }
        isLoading = true
        errorMessage = nil
        let objectID = path.last?.id ?? root.objectID
        do {
            items = try await SonosController.browse(device, objectID: objectID)
            if items.isEmpty { errorMessage = "Nothing here." }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func handleTap(_ item: BrowseItem) async {
        if item.isContainer {
            path.append(item)
            await load()
        } else {
            await play(item)
        }
    }

    private func play(_ item: BrowseItem) async {
        #if os(macOS)
        if root == .myMac, item.isContainer, let rootURL = myMacRootURL {
            vm.playLocalFiles(LocalLibraryService.files(root: rootURL, relativePath: item.id), in: group)
            dismiss()
            return
        }
        #endif
        vm.playLibraryItem(item, in: group)
        dismiss()
    }

    /// Adds to the end of the queue, leaving what's playing alone (and the
    /// browser open, so several things can be queued in a row).
    private func queue(_ item: BrowseItem) {
        #if os(macOS)
        if root == .myMac, item.isContainer, let rootURL = myMacRootURL {
            vm.addToQueue(LocalLibraryService.files(root: rootURL, relativePath: item.id), in: group)
            return
        }
        #endif
        vm.addToQueue([item], in: group)
    }

    #if os(macOS)
    private var myMacRootURL: URL? {
        let path = UserDefaults.standard.string(forKey: LocalLibraryService.defaultsKey) ?? ""
        guard !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    private func loadMyMacItems() -> [BrowseItem] {
        guard let rootURL = myMacRootURL else { return [] }
        let relativePath = path.last?.id ?? ""
        return LocalLibraryService.list(root: rootURL, relativePath: relativePath)
    }

    private var myMacEmptyMessage: String {
        myMacRootURL == nil ? "No folder set — pick one in Settings." : "Nothing here."
    }
    #endif
}

private struct LibraryRow: View {
    let item: BrowseItem
    let onTap: () async -> Void
    let onPlay: () async -> Void
    let onQueue: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            artwork
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).lineLimit(1)
                if !item.subtitle.isEmpty {
                    Text(item.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if item.isContainer {
                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
            }
            // A live stream has no end, so it makes no sense in the queue.
            if !isRadio {
                Button(action: onQueue) {
                    Image(systemName: "text.badge.plus")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Add to the end of the queue")
                .accessibilityLabel("Add \(item.title) to queue")
            }
            Button {
                Task { await onPlay() }
            } label: {
                Image(systemName: "play.circle.fill")
            }
            .buttonStyle(.plain)
            .help(item.isContainer ? "Play all" : "Play")
            .accessibilityLabel("Play \(item.title)")
        }
        .contentShape(Rectangle())
        .onTapGesture { Task { await onTap() } }
        .padding(.vertical, 2)
    }

    private var isRadio: Bool { RadioStation.isRadioURI(item.uri) }

    @ViewBuilder
    private var artwork: some View {
        if let url = item.albumArtURL {
            AsyncImage(url: url) { phase in
                if let image = phase.image { image.resizable().aspectRatio(contentMode: .fill) }
                else { placeholder }
            }
            .frame(width: 36, height: 36)
            .clipShape(RoundedRectangle(cornerRadius: 4))
        } else {
            placeholder.frame(width: 36, height: 36)
        }
    }

    private var placeholder: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4).fill(.quaternary)
            Image(systemName: item.isContainer ? "square.stack.fill" : isRadio ? "dot.radiowaves.left.and.right" : "music.note")
                .foregroundStyle(.secondary)
        }
    }
}
