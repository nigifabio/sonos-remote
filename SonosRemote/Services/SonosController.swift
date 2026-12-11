import Foundation

/// Talks directly to Sonos speakers over local UPnP/SOAP (port 1400).
/// No cloud, no third-party server — everything here stays on the LAN.
///
/// Every function that sends a SOAP action takes an optional `transport`
/// (defaulting to `URLSession.shared`) so tests can substitute a fake that
/// records requests and returns canned XML — see `SOAPTransport`. Discovery
/// (SSDP + device-description fetches) isn't part of this, since it isn't
/// SOAP and is already covered by `parseZoneGroups`/`SonosGenerationDetector`
/// tests plus the project's live-hardware verification passes.
enum SonosController {

    // MARK: - Discovery & topology

    /// Finds Sonos hosts via SSDP, then asks each one for its household's
    /// full topology (every room, its IP, and how rooms are grouped).
    ///
    /// A Sonos household only ever reports the rooms that belong to it —
    /// asking any one member returns the *whole* household's topology, but
    /// never a different household's, even if that other household's
    /// speakers are answering SSDP on the very same LAN. Sonos explicitly
    /// supports running an S1 household and an S2 household side by side on
    /// one network during a phased upgrade, so a single bootstrap host isn't
    /// enough to see everything — this queries every responding host and
    /// merges together whichever *distinct* households turn up, recognizing
    /// a repeat household by the fact its member UUIDs are already known
    /// (so a 5-speaker household still costs one real topology fetch, not
    /// five — the other four are skipped once their members are seen).
    ///
    /// `alsoAsking` are speakers already known: they are asked even if
    /// their SSDP reply got lost this time, so one dropped UDP packet can't
    /// make a whole (single-speaker) household vanish.
    static func discoverGroups(alsoAsking knownHosts: [String] = []) async -> [SonosGroup] {
        let found = await SSDPDiscovery.discoverHosts()
        return await mergedTopology(fromHosts: found + knownHosts.filter { !found.contains($0) })
    }

    /// Asks each host for its household's topology and merges the distinct
    /// households. Also the cheap way to re-read topology when the speakers'
    /// addresses are already known: pass one host per household and no SSDP
    /// scan is needed.
    static func mergedTopology(fromHosts hosts: [String], transport: SOAPTransport = URLSession.shared) async -> [SonosGroup] {
        var allGroups: [SonosGroup] = []
        var seenMemberUUIDs = Set<String>()
        for host in hosts {
            guard let groups = try? await fetchTopology(bootstrapHost: host, transport: transport), !groups.isEmpty else { continue }
            let memberUUIDs = Set(groups.flatMap { $0.members.map(\.uuid) })
            guard !memberUUIDs.isSubset(of: seenMemberUUIDs) else { continue }
            seenMemberUUIDs.formUnion(memberUUIDs)
            for group in groups where !allGroups.contains(where: { $0.id == group.id }) {
                allGroups.append(group)
            }
        }
        return allGroups
    }

    /// Fetches `/xml/device_description.xml` and pulls the fields relevant
    /// to identifying the device — standard UPnP device description.
    static func fetchDeviceDescription(_ device: SonosDevice) async -> SonosDeviceDescription? {
        guard let url = URL(string: "http://\(device.host):1400/xml/device_description.xml") else { return nil }
        guard let (data, _) = try? await URLSession.shared.data(from: url),
              let xml = String(data: data, encoding: .utf8) else { return nil }
        return parseDeviceDescription(xml)
    }

    /// Models that expose the `AudioIn` service without having a line-in
    /// jack: the first-generation Move (S17) uses it for Bluetooth only.
    private static let audioInWithoutLineIn: Set<String> = ["S17"]

    static func parseDeviceDescription(_ xml: String) -> SonosDeviceDescription {
        let modelNumber = XMLHelpers.value(ofTag: "modelNumber", in: xml) ?? ""
        return SonosDeviceDescription(
            modelName: XMLHelpers.value(ofTag: "modelName", in: xml) ?? "",
            modelNumber: modelNumber,
            displayVersion: XMLHelpers.value(ofTag: "displayVersion", in: xml) ?? "",
            hasLineIn: xml.contains(":service:AudioIn:") && !audioInWithoutLineIn.contains(modelNumber),
            hasTVInput: xml.contains(":service:HTControl:")
        )
    }

    /// Fetches every device's description concurrently — once per full
    /// topology refresh, since it's one extra HTTP GET per speaker.
    static func describe(_ devices: [SonosDevice]) async -> [String: SonosDeviceDescription] {
        await withTaskGroup(of: (String, SonosDeviceDescription?).self) { taskGroup in
            for device in devices {
                taskGroup.addTask { (device.uuid, await fetchDeviceDescription(device)) }
            }
            var result: [String: SonosDeviceDescription] = [:]
            for await (uuid, description) in taskGroup { result[uuid] = description }
            return result
        }
    }

    static func fetchTopology(bootstrapHost: String, transport: SOAPTransport = URLSession.shared) async throws -> [SonosGroup] {
        let xml = try await SOAPClient.call(
            host: bootstrapHost,
            service: .zoneGroupTopology,
            action: "GetZoneGroupState",
            arguments: [],
            transport: transport
        )
        guard let stateXML = XMLHelpers.value(ofTag: "ZoneGroupState", in: xml) else { return [] }
        let unescaped = XMLHelpers.unescapeXML(stateXML)
        return taggedWithHousehold(parseZoneGroups(from: unescaped))
    }

    /// Stamps one household's groups with a shared `householdID`. A topology
    /// answer always describes exactly one whole household, so its lowest
    /// room UUID identifies it the same way whichever speaker answered.
    static func taggedWithHousehold(_ groups: [SonosGroup]) -> [SonosGroup] {
        guard let key = groups.flatMap(\.members).map(\.uuid).min() else { return groups }
        return groups.map { group in
            var tagged = group
            tagged.householdID = key
            return tagged
        }
    }

    static func parseZoneGroups(from xml: String) -> [SonosGroup] {
        // Split into <ZoneGroup ...> ... </ZoneGroup> blocks manually so each
        // group's members don't leak into the next group's regex match.
        var groups: [SonosGroup] = []
        let blockPattern = "<ZoneGroup\\b[^>]*Coordinator=\"([^\"]*)\"[^>]*ID=\"([^\"]*)\"[^>]*>([\\s\\S]*?)</ZoneGroup>"
        guard let regex = try? NSRegularExpression(pattern: blockPattern) else { return [] }
        let matches = regex.matches(in: xml, range: NSRange(xml.startIndex..., in: xml))

        for match in matches {
            guard let coordRange = Range(match.range(at: 1), in: xml),
                  let idRange = Range(match.range(at: 2), in: xml),
                  let bodyRange = Range(match.range(at: 3), in: xml) else { continue }

            let coordinatorUUID = String(xml[coordRange])
            let groupID = String(xml[idRange])
            let body = String(xml[bodyRange])

            let memberAttrs = XMLHelpers.attributeValues(tag: "ZoneGroupMember", attribute: "UUID", in: body)
            let members: [SonosDevice] = memberAttrs.compactMap { attrs in
                guard let uuid = attrs["UUID"],
                      let name = attrs["ZoneName"],
                      let location = attrs["Location"],
                      let host = URL(string: location)?.host else { return nil }
                // Skip satellite/bonded speakers that aren't independently addressable
                // rooms, and non-audio infrastructure like a Sonos Bridge (common in
                // older SonosNet setups, including most S1-era systems) — it appears
                // in topology but has no transport/rendering services to control.
                if attrs["Invisible"] == "1" { return nil }
                if attrs["IsZoneBridge"] == "1" { return nil }
                return SonosDevice(uuid: uuid, name: name, host: host)
            }
            guard !members.isEmpty else { continue }
            groups.append(SonosGroup(id: groupID, coordinatorUUID: coordinatorUUID, members: members))
        }
        return groups
    }

    // MARK: - Transport

    static func play(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "Play",
                                       arguments: [("InstanceID", "0"), ("Speed", "1")], transport: transport)
    }

    static func pause(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "Pause", transport: transport)
    }

    static func stop(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "Stop", transport: transport)
    }

    static func next(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "Next", transport: transport)
    }

    static func previous(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "Previous", transport: transport)
    }

    static func transportState(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws -> TransportState {
        let xml = try await SOAPClient.call(host: device.host, service: .avTransport, action: "GetTransportInfo", transport: transport)
        let raw = XMLHelpers.value(ofTag: "CurrentTransportState", in: xml) ?? ""
        return TransportState(rawValue: raw) ?? .unknown
    }

    static func trackInfo(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws -> TrackInfo {
        async let positionXML = SOAPClient.call(host: device.host, service: .avTransport, action: "GetPositionInfo", transport: transport)
        async let stateXML = SOAPClient.call(host: device.host, service: .avTransport, action: "GetTransportInfo", transport: transport)

        let posXML = try await positionXML
        let transportRaw = try? await stateXML

        var info = TrackInfo()
        info.durationSeconds = XMLHelpers.seconds(fromSonosTime: XMLHelpers.value(ofTag: "TrackDuration", in: posXML) ?? "0:00:00")
        info.positionSeconds = XMLHelpers.seconds(fromSonosTime: XMLHelpers.value(ofTag: "RelTime", in: posXML) ?? "0:00:00")
        info.sourceURI = XMLHelpers.unescapeXML(XMLHelpers.value(ofTag: "TrackURI", in: posXML) ?? "")

        if let metaEscaped = XMLHelpers.value(ofTag: "TrackMetaData", in: posXML), !metaEscaped.isEmpty {
            let meta = XMLHelpers.unescapeXML(metaEscaped)
            info.title = XMLHelpers.unescapeXML(XMLHelpers.value(ofTag: "dc:title", in: meta) ?? "")
            info.artist = XMLHelpers.unescapeXML(XMLHelpers.value(ofTag: "dc:creator", in: meta) ?? "")
            info.album = XMLHelpers.unescapeXML(XMLHelpers.value(ofTag: "upnp:album", in: meta) ?? "")
            if let art = XMLHelpers.value(ofTag: "upnp:albumArtURI", in: meta) {
                info.albumArtURL = absoluteURL(art, relativeToHost: device.host)
            }
        }
        if let transportRaw, let state = XMLHelpers.value(ofTag: "CurrentTransportState", in: transportRaw) {
            info.isStream = state == TransportState.playing.rawValue && info.durationSeconds == 0
        }
        if RadioStation.isRadioTrackURI(info.sourceURI) {
            let mediaXML = try? await SOAPClient.call(host: device.host, service: .avTransport, action: "GetMediaInfo", transport: transport)
            applyRadioNames(to: &info, positionXML: posXML, mediaXML: mediaXML ?? "")
        }
        return info
    }

    /// A radio stream's track metadata names the server ("icecast",
    /// "playlist.m3u8"), not the station. The station is the title of the
    /// transport's own metadata (GetMediaInfo); the song, when the stream
    /// sends one, is `r:streamContent`. Shown as song — station, or just the
    /// station.
    static func applyRadioNames(to info: inout TrackInfo, positionXML: String, mediaXML: String) {
        var station = ""
        if let escaped = XMLHelpers.value(ofTag: "CurrentURIMetaData", in: mediaXML), !escaped.isEmpty {
            let meta = XMLHelpers.unescapeXML(escaped)
            station = XMLHelpers.unescapeXML(XMLHelpers.value(ofTag: "dc:title", in: meta) ?? "")
        }
        var content = ""
        if let escaped = XMLHelpers.value(ofTag: "TrackMetaData", in: positionXML), !escaped.isEmpty {
            let meta = XMLHelpers.unescapeXML(escaped)
            content = XMLHelpers.unescapeXML(XMLHelpers.value(ofTag: "r:streamContent", in: meta) ?? "")
        }
        var song = radioSong(from: content)
        // Between songs some stations announce just themselves.
        if let title = song?.title, title.caseInsensitiveCompare(station) == .orderedSame { song = nil }
        guard !station.isEmpty || song != nil else { return }
        if let song {
            info.title = song.title
            info.artist = song.artist.isEmpty ? station : song.artist
        } else {
            info.title = station
            info.artist = ""
        }
        info.album = station
        info.isStream = true
    }

    /// The song a radio stream announces, in the shapes Italian stations
    /// use: "ARTIST - TITLE" (Shoutcast), "ARTIST~TITLE~ALBUM~…" (United
    /// Radio: 105, Virgin, RMC…) and "TYPE=SNG|TITLE x|ARTIST y|…" (HLS).
    /// Nil for jingles, ads and Sonos' own "ZPSTR_" status strings.
    static func radioSong(from content: String) -> (title: String, artist: String)? {
        let text = content.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, !text.hasPrefix("ZPSTR_") else { return nil }
        if text.hasPrefix("TYPE=") {
            var fields: [String: String] = [:]
            for part in text.split(separator: "|") {
                let pieces = part.split(separator: " ", maxSplits: 1).map(String.init)
                if let key = pieces.first { fields[key] = pieces.count > 1 ? pieces[1].trimmingCharacters(in: .whitespaces) : "" }
                if part.hasPrefix("TYPE=") { fields["TYPE"] = String(part.dropFirst(5)) }
            }
            guard fields["TYPE"] == "SNG", let title = fields["TITLE"], !title.isEmpty, !title.contains(" * ") else { return nil }
            return (title, fields["ARTIST"] ?? "")
        }
        if text.contains("~") {
            let fields = text.split(separator: "~", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 2, !fields[1].isEmpty else { return nil }
            return (fields[1], fields[0])
        }
        if let dash = text.range(of: " - ") {
            let artist = text[..<dash.lowerBound].trimmingCharacters(in: .whitespaces)
            let title = text[dash.upperBound...].trimmingCharacters(in: .whitespaces)
            if !title.isEmpty { return (title, artist) }
        }
        return (text, "")
    }

    /// Jumps to `seconds` into the current track.
    static func seek(_ device: SonosDevice, toSeconds seconds: Int, transport: SOAPTransport = URLSession.shared) async throws {
        let clamped = max(0, seconds)
        let target = String(format: "%d:%02d:%02d", clamped / 3600, (clamped % 3600) / 60, clamped % 60)
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "Seek",
                                       arguments: [("InstanceID", "0"), ("Unit", "REL_TIME"), ("Target", target)],
                                       transport: transport)
    }

    static func playMode(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws -> PlayMode {
        let xml = try await SOAPClient.call(host: device.host, service: .avTransport, action: "GetTransportSettings", transport: transport)
        return PlayMode(sonosValue: XMLHelpers.value(ofTag: "PlayMode", in: xml) ?? "")
    }

    static func setPlayMode(_ device: SonosDevice, to mode: PlayMode, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "SetPlayMode",
                                       arguments: [("InstanceID", "0"), ("NewPlayMode", mode.sonosValue)], transport: transport)
    }

    // MARK: - Inputs (TV / line-in)

    /// Plays the TV input of a home-theater speaker (Beam, Arc, Ray, …).
    static func switchToTV(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "SetAVTransportURI",
                                       arguments: [("InstanceID", "0"),
                                                   ("CurrentURI", "x-sonos-htastream:\(device.uuid):spdif"),
                                                   ("CurrentURIMetaData", "")], transport: transport)
    }

    /// Plays `source`'s line-in on `device` (its own line-in by default).
    static func switchToLineIn(_ device: SonosDevice, from source: SonosDevice? = nil, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "SetAVTransportURI",
                                       arguments: [("InstanceID", "0"),
                                                   ("CurrentURI", "x-rincon-stream:\((source ?? device).uuid)"),
                                                   ("CurrentURIMetaData", "")], transport: transport)
        try await play(device, transport: transport)
    }

    private static func absoluteURL(_ path: String, relativeToHost host: String) -> URL? {
        let unescaped = XMLHelpers.unescapeXML(path)
        if unescaped.hasPrefix("http") { return URL(string: unescaped) }
        return URL(string: "http://\(host):1400\(unescaped)")
    }

    // MARK: - Volume

    static func volume(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws -> Int {
        let xml = try await SOAPClient.call(host: device.host, service: .renderingControl, action: "GetVolume",
                                             arguments: [("InstanceID", "0"), ("Channel", "Master")], transport: transport)
        return Int(XMLHelpers.value(ofTag: "CurrentVolume", in: xml) ?? "0") ?? 0
    }

    static func setVolume(_ device: SonosDevice, to value: Int, transport: SOAPTransport = URLSession.shared) async throws {
        let clamped = max(0, min(100, value))
        _ = try await SOAPClient.call(host: device.host, service: .renderingControl, action: "SetVolume",
                                       arguments: [("InstanceID", "0"), ("Channel", "Master"), ("DesiredVolume", "\(clamped)")],
                                       transport: transport)
    }

    static func groupVolume(_ group: SonosGroup, transport: SOAPTransport = URLSession.shared) async throws -> Int {
        guard let coordinator = group.coordinator else { return 0 }
        let xml = try await SOAPClient.call(host: coordinator.host, service: .groupRenderingControl, action: "GetGroupVolume", transport: transport)
        return Int(XMLHelpers.value(ofTag: "CurrentVolume", in: xml) ?? "0") ?? 0
    }

    static func setGroupVolume(_ group: SonosGroup, to value: Int, transport: SOAPTransport = URLSession.shared) async throws {
        guard let coordinator = group.coordinator else { return }
        let clamped = max(0, min(100, value))
        // Sonos scales each member from the room-to-room ratios captured by
        // the last SnapshotGroupVolume, not from the rooms' current volumes.
        // Without a fresh snapshot, a room adjusted on its own since then is
        // dragged back toward its old ratio (it can go *down* while the group
        // goes up).
        _ = try await SOAPClient.call(host: coordinator.host, service: .groupRenderingControl, action: "SnapshotGroupVolume",
                                       transport: transport)
        _ = try await SOAPClient.call(host: coordinator.host, service: .groupRenderingControl, action: "SetGroupVolume",
                                       arguments: [("InstanceID", "0"), ("DesiredVolume", "\(clamped)")], transport: transport)
    }

    static func isMuted(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws -> Bool {
        let xml = try await SOAPClient.call(host: device.host, service: .renderingControl, action: "GetMute",
                                             arguments: [("InstanceID", "0"), ("Channel", "Master")], transport: transport)
        return XMLHelpers.value(ofTag: "CurrentMute", in: xml) == "1"
    }

    static func setMute(_ device: SonosDevice, muted: Bool, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .renderingControl, action: "SetMute",
                                       arguments: [("InstanceID", "0"), ("Channel", "Master"), ("DesiredMute", muted ? "1" : "0")],
                                       transport: transport)
    }

    static func isGroupMuted(_ group: SonosGroup, transport: SOAPTransport = URLSession.shared) async throws -> Bool {
        guard let coordinator = group.coordinator else { return false }
        let xml = try await SOAPClient.call(host: coordinator.host, service: .groupRenderingControl, action: "GetGroupMute", transport: transport)
        return XMLHelpers.value(ofTag: "CurrentMute", in: xml) == "1"
    }

    static func setGroupMute(_ group: SonosGroup, muted: Bool, transport: SOAPTransport = URLSession.shared) async throws {
        guard let coordinator = group.coordinator else { return }
        _ = try await SOAPClient.call(host: coordinator.host, service: .groupRenderingControl, action: "SetGroupMute",
                                       arguments: [("InstanceID", "0"), ("DesiredMute", muted ? "1" : "0")], transport: transport)
    }

    // MARK: - Grouping / party mode

    /// Joins `device` into the group led by `coordinator`.
    static func join(_ device: SonosDevice, toCoordinator coordinator: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "SetAVTransportURI",
                                       arguments: [("InstanceID", "0"),
                                                   ("CurrentURI", "x-rincon:\(coordinator.uuid)"),
                                                   ("CurrentURIMetaData", "")], transport: transport)
    }

    /// Removes `device` from whatever group it's in, making it standalone again.
    static func unjoin(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "BecomeCoordinatorOfStandaloneGroup", transport: transport)
    }

    /// Groups every device in `allDevices` under `coordinator` — "Party Mode".
    static func partyMode(allDevices: [SonosDevice], coordinator: SonosDevice, transport: SOAPTransport = URLSession.shared) async {
        await withTaskGroup(of: Void.self) { taskGroup in
            for device in allDevices where device.uuid != coordinator.uuid {
                taskGroup.addTask { try? await join(device, toCoordinator: coordinator, transport: transport) }
            }
        }
    }

    /// Splits every group back into standalone rooms.
    static func ungroupAll(_ groups: [SonosGroup], transport: SOAPTransport = URLSession.shared) async {
        await withTaskGroup(of: Void.self) { taskGroup in
            for group in groups {
                for member in group.members where member.uuid != group.coordinatorUUID {
                    taskGroup.addTask { try? await unjoin(member, transport: transport) }
                }
            }
        }
    }

    // MARK: - Intercom (snapshot / play / restore)

    static func snapshot(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws -> TransportSnapshot {
        async let mediaXML = SOAPClient.call(host: device.host, service: .avTransport, action: "GetMediaInfo", transport: transport)
        async let posXML = SOAPClient.call(host: device.host, service: .avTransport, action: "GetPositionInfo", transport: transport)
        let media = try await mediaXML
        let pos = try await posXML
        let state = try await transportState(device, transport: transport)
        // The values below arrive already XML-escaped as text content inside the
        // SOAP response; unescape once here so they can pass through the normal
        // (escape-once-at-send-time) argument pipeline unchanged when restored.
        return TransportSnapshot(
            currentURI: XMLHelpers.unescapeXML(XMLHelpers.value(ofTag: "CurrentURI", in: media) ?? ""),
            currentMetadata: XMLHelpers.unescapeXML(XMLHelpers.value(ofTag: "CurrentURIMetaData", in: media) ?? ""),
            relTime: XMLHelpers.value(ofTag: "RelTime", in: pos) ?? "0:00:00",
            wasPlaying: state == .playing
        )
    }

    /// Raw (unescaped) DIDL-Lite metadata — `SOAPClient.call` escapes argument
    /// values exactly once when it builds the envelope, so callers must always
    /// pass metadata unescaped, never pre-escaped.
    private static func didlMetadata(title: String) -> String {
        """
        <DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" xmlns:dc="http://purl.org/dc/elements/1.1/"><item id="intercom" parentID="-1" restricted="1"><dc:title>\(title)</dc:title><upnp:class>object.item.audioItem.musicTrack</upnp:class></item></DIDL-Lite>
        """
    }

    static func playAnnouncement(on device: SonosDevice, uri: String, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "SetAVTransportURI",
                                       arguments: [("InstanceID", "0"), ("CurrentURI", uri),
                                                   ("CurrentURIMetaData", didlMetadata(title: "Intercom"))], transport: transport)
        try await play(device, transport: transport)
    }

    static func restore(_ device: SonosDevice, from snapshot: TransportSnapshot, transport: SOAPTransport = URLSession.shared) async {
        guard !snapshot.currentURI.isEmpty else { return }
        _ = try? await SOAPClient.call(host: device.host, service: .avTransport, action: "SetAVTransportURI",
                                        arguments: [("InstanceID", "0"),
                                                    ("CurrentURI", snapshot.currentURI),
                                                    ("CurrentURIMetaData", snapshot.currentMetadata)], transport: transport)
        if !snapshot.relTime.isEmpty && snapshot.relTime != "NOT_IMPLEMENTED" {
            _ = try? await SOAPClient.call(host: device.host, service: .avTransport, action: "Seek",
                                            arguments: [("InstanceID", "0"), ("Unit", "REL_TIME"), ("Target", snapshot.relTime)],
                                            transport: transport)
        }
        if snapshot.wasPlaying {
            try? await play(device, transport: transport)
        }
    }

    /// Polls until the device stops playing (the announcement finished) or `timeout` elapses.
    static func waitUntilStopped(_ device: SonosDevice, timeout: TimeInterval, transport: SOAPTransport = URLSession.shared) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let state = try? await transportState(device, transport: transport), state == .stopped { return }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
    }

    // MARK: - Browse (Favorites / Playlists / Local Library / Queue)

    /// Raw `ContentDirectory.Browse` call. `objectID` is a Sonos-defined root
    /// like `FV:2` (Favorites), `SQ:` (Playlists), `A:ALBUM` (local library),
    /// or `Q:0` (the current queue) — or any container `id` returned by a
    /// previous browse, to drill in further.
    static func browse(
        _ device: SonosDevice, objectID: String,
        startingIndex: Int = 0, requestedCount: Int = 200,
        transport: SOAPTransport = URLSession.shared
    ) async throws -> [BrowseItem] {
        let xml = try await SOAPClient.call(
            host: device.host, service: .contentDirectory, action: "Browse",
            arguments: [
                ("ObjectID", objectID),
                ("BrowseFlag", "BrowseDirectChildren"),
                ("Filter", "*"),
                ("StartingIndex", "\(startingIndex)"),
                ("RequestedCount", "\(requestedCount)"),
                ("SortCriteria", "")
            ],
            transport: transport
        )
        guard let resultEscaped = XMLHelpers.value(ofTag: "Result", in: xml) else { return [] }
        let didl = XMLHelpers.unescapeXML(resultEscaped)
        return DIDLParser.parseItems(from: didl, host: device.host)
    }

    static func browseFavorites(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws -> [BrowseItem] {
        try await browse(device, objectID: BrowseRoot.favorites, transport: transport)
    }

    static func browsePlaylists(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws -> [BrowseItem] {
        try await browse(device, objectID: BrowseRoot.playlists, transport: transport)
    }

    static func getQueue(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws -> [BrowseItem] {
        try await browse(device, objectID: BrowseRoot.queue, transport: transport)
    }

    /// Plays a Favorite, Playlist, local-library album/track, or any other
    /// browse result. Favorites already carry a self-contained, directly
    /// playable URI+metadata; containers (playlists/albums/folders) are
    /// played by replacing the queue and pointing the transport at it — the
    /// same mechanism Sonos' own apps use.
    static func play(_ item: BrowseItem, on device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws {
        if item.isContainer {
            _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "RemoveAllTracksFromQueue", transport: transport)
            _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "AddURIToQueue",
                                           arguments: [("InstanceID", "0"), ("EnqueuedURI", item.uri),
                                                       ("EnqueuedURIMetaData", item.metadata),
                                                       ("DesiredFirstTrackNumberEnqueued", "0"), ("EnqueueAsNext", "1")],
                                           transport: transport)
            _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "SetAVTransportURI",
                                           arguments: [("InstanceID", "0"), ("CurrentURI", "x-rincon-queue:\(device.uuid)#0"),
                                                       ("CurrentURIMetaData", "")], transport: transport)
        } else {
            _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "SetAVTransportURI",
                                           arguments: [("InstanceID", "0"), ("CurrentURI", item.uri),
                                                       ("CurrentURIMetaData", item.metadata)], transport: transport)
        }
        try await play(device, transport: transport)
    }

    /// Replaces the queue with `items` in order and starts playback — used
    /// for "play all" on a locally-scanned folder (`LocalLibraryService`),
    /// where each file is its own plain HTTP URI rather than a single
    /// Sonos-recognized container object `play(_:on:)` can enqueue whole.
    static func playQueue(_ items: [BrowseItem], on device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws {
        guard !items.isEmpty else { return }
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "RemoveAllTracksFromQueue", transport: transport)
        for item in items {
            _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "AddURIToQueue",
                                           arguments: [("InstanceID", "0"), ("EnqueuedURI", item.uri),
                                                       ("EnqueuedURIMetaData", item.metadata),
                                                       ("DesiredFirstTrackNumberEnqueued", "0"), ("EnqueueAsNext", "0")],
                                           transport: transport)
        }
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "SetAVTransportURI",
                                       arguments: [("InstanceID", "0"), ("CurrentURI", "x-rincon-queue:\(device.uuid)#0"),
                                                   ("CurrentURIMetaData", "")], transport: transport)
        try await play(device, transport: transport)
    }

    /// Adds `item` to the queue without touching what's playing — at the
    /// end, or right after the current track with `playNext`.
    static func addToQueue(_ item: BrowseItem, on device: SonosDevice, playNext: Bool = false,
                           transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "AddURIToQueue",
                                       arguments: [("InstanceID", "0"), ("EnqueuedURI", item.uri),
                                                   ("EnqueuedURIMetaData", item.metadata),
                                                   ("DesiredFirstTrackNumberEnqueued", "0"),
                                                   ("EnqueueAsNext", playNext ? "1" : "0")],
                                       transport: transport)
    }

    // MARK: - Queue management

    static func playFromQueue(_ device: SonosDevice, trackNumber: Int, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "Seek",
                                       arguments: [("InstanceID", "0"), ("Unit", "TRACK_NR"), ("Target", "\(trackNumber)")],
                                       transport: transport)
        try await play(device, transport: transport)
    }

    static func removeFromQueue(_ device: SonosDevice, trackNumber: Int, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "RemoveTrackFromQueue",
                                       arguments: [("InstanceID", "0"), ("ObjectID", "Q:0/\(trackNumber)"), ("UpdateID", "0")],
                                       transport: transport)
    }

    static func clearQueue(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "RemoveAllTracksFromQueue", transport: transport)
    }

    /// Moves the track at `fromNumber` (1-based, as returned by the queue
    /// browse) to just before `toNumber`.
    static func reorderQueue(_ device: SonosDevice, fromTrackNumber: Int, toTrackNumber: Int, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "ReorderTracksInQueue",
                                       arguments: [("InstanceID", "0"), ("StartingIndex", "\(fromTrackNumber)"),
                                                   ("NumberOfTracks", "1"), ("InsertBefore", "\(toTrackNumber)"),
                                                   ("UpdateID", "0")], transport: transport)
    }

    // MARK: - Sleep timer

    static func setSleepTimer(_ device: SonosDevice, seconds: Int?, transport: SOAPTransport = URLSession.shared) async throws {
        let duration: String
        if let seconds, seconds > 0 {
            duration = String(format: "%02d:%02d:%02d", seconds / 3600, (seconds % 3600) / 60, seconds % 60)
        } else {
            duration = ""
        }
        _ = try await SOAPClient.call(host: device.host, service: .avTransport, action: "ConfigureSleepTimer",
                                       arguments: [("InstanceID", "0"), ("NewSleepTimerDuration", duration)], transport: transport)
    }

    /// Remaining seconds, or nil if no sleep timer is set.
    static func getSleepTimer(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws -> Int? {
        let xml = try await SOAPClient.call(host: device.host, service: .avTransport, action: "GetRemainingSleepTimerDuration", transport: transport)
        guard let remaining = XMLHelpers.value(ofTag: "RemainingSleepTimerDuration", in: xml), !remaining.isEmpty else { return nil }
        return XMLHelpers.seconds(fromSonosTime: remaining)
    }

    // MARK: - EQ (bass / treble / loudness)

    static func getBass(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws -> Int {
        let xml = try await SOAPClient.call(host: device.host, service: .renderingControl, action: "GetBass", transport: transport)
        return Int(XMLHelpers.value(ofTag: "CurrentBass", in: xml) ?? "0") ?? 0
    }

    static func setBass(_ device: SonosDevice, to value: Int, transport: SOAPTransport = URLSession.shared) async throws {
        let clamped = max(-10, min(10, value))
        _ = try await SOAPClient.call(host: device.host, service: .renderingControl, action: "SetBass",
                                       arguments: [("InstanceID", "0"), ("DesiredBass", "\(clamped)")], transport: transport)
    }

    static func getTreble(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws -> Int {
        let xml = try await SOAPClient.call(host: device.host, service: .renderingControl, action: "GetTreble", transport: transport)
        return Int(XMLHelpers.value(ofTag: "CurrentTreble", in: xml) ?? "0") ?? 0
    }

    static func setTreble(_ device: SonosDevice, to value: Int, transport: SOAPTransport = URLSession.shared) async throws {
        let clamped = max(-10, min(10, value))
        _ = try await SOAPClient.call(host: device.host, service: .renderingControl, action: "SetTreble",
                                       arguments: [("InstanceID", "0"), ("DesiredTreble", "\(clamped)")], transport: transport)
    }

    static func getLoudness(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws -> Bool {
        let xml = try await SOAPClient.call(host: device.host, service: .renderingControl, action: "GetLoudness",
                                             arguments: [("InstanceID", "0"), ("Channel", "Master")], transport: transport)
        return XMLHelpers.value(ofTag: "CurrentLoudness", in: xml) == "1"
    }

    static func setLoudness(_ device: SonosDevice, enabled: Bool, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .renderingControl, action: "SetLoudness",
                                       arguments: [("InstanceID", "0"), ("Channel", "Master"), ("DesiredLoudness", enabled ? "1" : "0")],
                                       transport: transport)
    }

    // MARK: - Alarms

    static func listAlarms(_ device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws -> [SonosAlarm] {
        let xml = try await SOAPClient.call(host: device.host, service: .alarmClock, action: "ListAlarms", transport: transport)
        guard let listEscaped = XMLHelpers.value(ofTag: "CurrentAlarmList", in: xml) else { return [] }
        let list = XMLHelpers.unescapeXML(listEscaped)
        let alarmAttrs = XMLHelpers.attributeValues(tag: "Alarm", attribute: "ID", in: list)
        return alarmAttrs.compactMap { attrs in
            guard let id = attrs["ID"] else { return nil }
            return SonosAlarm(
                id: id,
                startTime: attrs["StartTime"] ?? "07:00:00",
                duration: attrs["Duration"] ?? "01:00:00",
                recurrence: attrs["Recurrence"] ?? "DAILY",
                enabled: attrs["Enabled"] == "1",
                roomUUID: attrs["RoomUUID"] ?? device.uuid,
                programURI: attrs["ProgramURI"] ?? "x-rincon-buzzer:0",
                programMetaData: attrs["ProgramMetaData"] ?? "",
                playMode: attrs["PlayMode"] ?? "NORMAL",
                volume: Int(attrs["Volume"] ?? "30") ?? 30,
                includeLinkedZones: attrs["IncludeLinkedZones"] == "1"
            )
        }
    }

    /// Creates a new alarm. Defaults to the built-in Sonos chime
    /// (`x-rincon-buzzer:0`) so it works without picking a music source.
    static func createAlarm(
        device: SonosDevice, startTime: String, duration: String = "00:30:00",
        recurrence: String = "DAILY", volume: Int = 30, transport: SOAPTransport = URLSession.shared
    ) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .alarmClock, action: "CreateAlarm",
                                       arguments: [
                                           ("StartLocalTime", startTime), ("Duration", duration),
                                           ("Recurrence", recurrence), ("Enabled", "1"),
                                           ("RoomUUID", device.uuid), ("ProgramURI", "x-rincon-buzzer:0"),
                                           ("ProgramMetaData", ""), ("PlayMode", "NORMAL"),
                                           ("Volume", "\(volume)"), ("IncludeLinkedZones", "0")
                                       ], transport: transport)
    }

    static func updateAlarm(_ alarm: SonosAlarm, on device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .alarmClock, action: "UpdateAlarm",
                                       arguments: [
                                           ("ID", alarm.id), ("StartLocalTime", alarm.startTime),
                                           ("Duration", alarm.duration), ("Recurrence", alarm.recurrence),
                                           ("Enabled", alarm.enabled ? "1" : "0"), ("RoomUUID", alarm.roomUUID),
                                           ("ProgramURI", alarm.programURI), ("ProgramMetaData", alarm.programMetaData),
                                           ("PlayMode", alarm.playMode), ("Volume", "\(alarm.volume)"),
                                           ("IncludeLinkedZones", alarm.includeLinkedZones ? "1" : "0")
                                       ], transport: transport)
    }

    static func setAlarmEnabled(_ alarm: SonosAlarm, enabled: Bool, on device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws {
        var updated = alarm
        updated.enabled = enabled
        try await updateAlarm(updated, on: device, transport: transport)
    }

    static func deleteAlarm(_ alarm: SonosAlarm, on device: SonosDevice, transport: SOAPTransport = URLSession.shared) async throws {
        _ = try await SOAPClient.call(host: device.host, service: .alarmClock, action: "DestroyAlarm",
                                       arguments: [("ID", alarm.id)], transport: transport)
    }
}
