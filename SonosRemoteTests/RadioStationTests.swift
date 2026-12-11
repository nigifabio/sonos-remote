import XCTest
@testable import SonosRemote

final class RadioStationTests: XCTestCase {
    private let device = SonosDevice(uuid: "RINCON_A01400", name: "Kitchen", host: "10.0.0.50")

    func testBuiltInListMatchesHomeAssistant() {
        XCTAssertEqual(RadioStation.italian.count, 20)
        XCTAssertEqual(Set(RadioStation.italian.map(\.id)).count, 20, "stream URLs must be unique")
        XCTAssertEqual(RadioStation.italian.first?.name, "Rai Radio 1")
        XCTAssertEqual(RadioStation.italian.last?.name, "Radio Zeta")
    }

    func testHTTPStreamBecomesMp3RadioURI() {
        let station = RadioStation("Rai Radio 1", "http://icestreaming.rai.it/1.mp3")
        XCTAssertEqual(station.sonosURI, "x-rincon-mp3radio://icestreaming.rai.it/1.mp3")
    }

    func testHTTPSStreamDropsSchemeLikeTheSonosFavourites() {
        let station = RadioStation("RDS", "https://stream.rds.radio/audio/rds.stream_aac/playlist.m3u8")
        XCTAssertEqual(station.sonosURI, "x-rincon-mp3radio://stream.rds.radio/audio/rds.stream_aac/playlist.m3u8")
    }

    func testPortAndSemicolonPathAreKept() {
        let station = RadioStation("Radio 24", "http://shoutcast2.radio24.it:8000/;")
        XCTAssertEqual(station.sonosURI, "x-rincon-mp3radio://shoutcast2.radio24.it:8000/;")
    }

    func testMetadataIsABroadcastWithTheEscapedName() {
        let metadata = RadioStation("R&B <Live>", "http://example.com/s").didlMetadata
        XCTAssertTrue(metadata.contains("object.item.audioItem.audioBroadcast"))
        XCTAssertTrue(metadata.contains("SA_RINCON65031_"))
        XCTAssertTrue(metadata.contains("<dc:title>R&amp;B &lt;Live&gt;</dc:title>"))
    }

    func testBrowseItemIsAPlayableRadioLeaf() {
        let item = RadioStation.italian[0].browseItem
        XCTAssertFalse(item.isContainer)
        XCTAssertTrue(RadioStation.isRadioURI(item.uri))
        XCTAssertEqual(item.title, "Rai Radio 1")
    }

    // MARK: - Now playing names

    private func positionXML(streamContent: String?) -> String {
        let content = streamContent.map { "<r:streamContent>\($0)</r:streamContent>" } ?? ""
        let didl = "<DIDL-Lite><item><dc:title>icecast</dc:title>\(content)</item></DIDL-Lite>"
        return "<TrackURI>x-rincon-mp3radio://icecast.unitedradio.it/Radio105.mp3</TrackURI><TrackMetaData>\(XMLHelpers.escapeXML(didl))</TrackMetaData>"
    }

    private var mediaXML: String {
        "<CurrentURIMetaData>\(XMLHelpers.escapeXML(RadioStation("Radio 105", "http://x").didlMetadata))</CurrentURIMetaData>"
    }

    func testRadioWithoutSongShowsTheStationName() {
        var info = TrackInfo(title: "icecast")
        SonosController.applyRadioNames(to: &info, positionXML: positionXML(streamContent: nil), mediaXML: mediaXML)
        XCTAssertEqual(info.title, "Radio 105")
        XCTAssertEqual(info.artist, "")
        XCTAssertTrue(info.isStream)
    }

    func testRadioWithSongShowsSongThenStation() {
        var info = TrackInfo(title: "icecast")
        SonosController.applyRadioNames(to: &info, positionXML: positionXML(streamContent: "VASCO ROSSI - ALBACHIARA"), mediaXML: mediaXML)
        XCTAssertEqual(info.title, "ALBACHIARA")
        XCTAssertEqual(info.artist, "VASCO ROSSI")
        XCTAssertEqual(info.album, "Radio 105")
    }

    func testRadioAdMarkerIsIgnored() {
        var info = TrackInfo(title: "icecast")
        SonosController.applyRadioNames(to: &info, positionXML: positionXML(streamContent: "ZPSTR_CONNECTING"), mediaXML: mediaXML)
        XCTAssertEqual(info.title, "Radio 105")
    }

    func testStationAnnouncingItselfIsNotASong() {
        var info = TrackInfo(title: "icecast")
        SonosController.applyRadioNames(to: &info, positionXML: positionXML(streamContent: "~Radio 105~~"), mediaXML: mediaXML)
        XCTAssertEqual(info.title, "Radio 105")
        XCTAssertEqual(info.artist, "")
    }

    func testSongFormats() {
        XCTAssertEqual(SonosController.radioSong(from: "CURE~FRIDAY I'M LOVE~Wish~1992~~209~x~y~Radio 105")?.title, "FRIDAY I'M LOVE")
        XCTAssertEqual(SonosController.radioSong(from: "CURE~FRIDAY I'M LOVE~Wish")?.artist, "CURE")
        XCTAssertEqual(SonosController.radioSong(from: "TYPE=SNG|TITLE Albachiara|ARTIST Vasco Rossi|ALBUM ")?.title, "Albachiara")
        XCTAssertEqual(SonosController.radioSong(from: "TYPE=SNG|TITLE Albachiara|ARTIST Vasco Rossi|ALBUM ")?.artist, "Vasco Rossi")
        XCTAssertNil(SonosController.radioSong(from: "TYPE=SNG|TITLE LINK * 1002264|ARTIST |ALBUM "))
        XCTAssertNil(SonosController.radioSong(from: "TYPE=SPOT|TITLE Pubblicità|ARTIST "))
        XCTAssertNil(SonosController.radioSong(from: "ZPSTR_CONNECTING"))
        XCTAssertEqual(SonosController.radioSong(from: "Giornale Radio")?.title, "Giornale Radio")
    }

    func testHLSTrackURICountsAsRadio() {
        XCTAssertTrue(RadioStation.isRadioTrackURI("hls-radio://http://stream.rds.radio/audio/rds.stream_aac/playlist.m3u8"))
        XCTAssertTrue(RadioStation.isRadioTrackURI("aac://http://streamingv2.shoutcast.com/radio-zeta_48.aac"))
        XCTAssertFalse(RadioStation.isRadioTrackURI("x-sonos-spotify:spotify%3atrack%3a123"))
        XCTAssertFalse(RadioStation.isRadioTrackURI("http://10.0.0.5:57123/music/song.mp3"))
        XCTAssertFalse(RadioStation.isRadioTrackURI("x-file-cifs://nas/music/song.flac"))
    }

    func testTrackInfoAsksForTheStationOnlyForRadio() async throws {
        let fake = FakeSOAPTransport()
        fake.responsesByAction["GetPositionInfo"] = (200, positionXML(streamContent: nil))
        fake.responsesByAction["GetTransportInfo"] = (200, "<CurrentTransportState>PLAYING</CurrentTransportState>")
        fake.responsesByAction["GetMediaInfo"] = (200, mediaXML)
        let info = try await SonosController.trackInfo(device, transport: fake)
        XCTAssertEqual(info.title, "Radio 105")
        XCTAssertTrue(fake.recordedRequests.contains { $0.soapAction?.contains("GetMediaInfo") == true })
    }

    func testPlayingAStationSetsTheRadioURIThenPlays() async throws {
        let fake = FakeSOAPTransport()
        let station = RadioStation.italian.first { $0.name == "Radio 105" }!
        try await SonosController.play(station.browseItem, on: device, transport: fake)
        XCTAssertEqual(fake.recordedRequests.count, 2)
        XCTAssertEqual(fake.recordedRequests[0].soapAction, "\"urn:schemas-upnp-org:service:AVTransport:1#SetAVTransportURI\"")
        XCTAssertEqual(fake.recordedRequests[0].argument("CurrentURI"), "x-rincon-mp3radio://icecast.unitedradio.it/Radio105.mp3")
        XCTAssertTrue(fake.recordedRequests[0].argument("CurrentURIMetaData")?.contains("audioBroadcast") ?? false)
        XCTAssertEqual(fake.recordedRequests[1].soapAction, "\"urn:schemas-upnp-org:service:AVTransport:1#Play\"")
    }
}
