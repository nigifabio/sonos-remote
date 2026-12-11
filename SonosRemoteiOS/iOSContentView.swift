import SwiftUI

struct iOSContentView: View {
    @EnvironmentObject var vm: SonosViewModel
    @State private var showingLibrary = false
    @State private var showingRadio = false
    @State private var showingQueue = false
    @State private var showingAlarms = false
    @State private var showingSettings = false
    @State private var showingHistory = false

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationTitle("Sonos Remote")
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            showingSettings = true
                        } label: {
                            Image(systemName: "gear")
                        }
                    }
                    ToolbarItem(placement: .navigation) {
                        Button {
                            Task { await vm.refreshTopology() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                }
        } detail: {
            if let group = vm.selectedGroup {
                GroupDetailView(group: group)
                    .toolbar {
                        ToolbarItemGroup(placement: .primaryAction) {
                            Button {
                                vm.togglePartyMode()
                            } label: {
                                if vm.isBusyGrouping {
                                    ProgressView()
                                } else {
                                    Image(systemName: vm.isPartyMode ? "party.popper.fill" : "party.popper")
                                }
                            }
                            .disabled(vm.isBusyGrouping || !vm.canTogglePartyMode)

                            Menu {
                                Button {
                                    showingLibrary = true
                                } label: {
                                    Label("Library", systemImage: "music.note.list")
                                }
                                .disabled(vm.selectedGroup == nil)

                                Button {
                                    showingRadio = true
                                } label: {
                                    Label("Radio", systemImage: "dot.radiowaves.left.and.right")
                                }
                                .disabled(vm.selectedGroup == nil)

                                Button {
                                    showingQueue = true
                                } label: {
                                    Label("Queue", systemImage: "list.number")
                                }
                                .disabled(vm.selectedGroup == nil)

                                Button {
                                    showingAlarms = true
                                } label: {
                                    Label("Alarms", systemImage: "alarm")
                                }
                                .disabled(vm.allDevices.isEmpty)

                                Button {
                                    showingHistory = true
                                } label: {
                                    Label("Recently Played", systemImage: "clock.arrow.circlepath")
                                }

                                Divider()

                                RoutineMenuItems()
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }
                        }
                    }
            } else if vm.isDiscovering {
                ProgressView("Looking for Sonos speakers…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView(
                    "No Sonos speakers found",
                    systemImage: "hifispeaker.and.homepod",
                    description: Text(vm.errorMessage ?? "Make sure this device is on the same Wi-Fi network as your Sonos system.")
                )
            }
        }
        .sheet(isPresented: $showingLibrary) {
            if let group = vm.selectedGroup { LibraryView(group: group).environmentObject(vm) }
        }
        .sheet(isPresented: $showingRadio) {
            if let group = vm.selectedGroup { LibraryView(group: group, root: .radio).environmentObject(vm) }
        }
        .sheet(isPresented: $showingQueue) {
            if let group = vm.selectedGroup { QueueView(group: group).environmentObject(vm) }
        }
        .sheet(isPresented: $showingAlarms) {
            AlarmsView().environmentObject(vm)
        }
        .sheet(isPresented: $showingSettings) {
            iOSSettingsView()
        }
        .sheet(isPresented: $showingHistory) {
            HistoryView().environmentObject(vm)
        }
        .bannerOverlay(vm)
    }
}
