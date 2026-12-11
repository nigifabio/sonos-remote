import Foundation

/// An internet radio station the app can play on any room without it being a
/// Sonos favourite first. The built-in list is the 20 Italian stations also
/// set up in Home Assistant (`script.radio_italiana`) and as Sonos favourites
/// in both households; every stream was checked on real Sonos speakers.
struct RadioStation: Identifiable, Hashable {
    let name: String
    let streamURL: String
    let logoURL: URL?

    var id: String { streamURL }

    init(_ name: String, _ streamURL: String, logo: String? = nil) {
        self.name = name
        self.streamURL = streamURL
        self.logoURL = logo.flatMap(URL.init(string:))
    }

    /// Sonos plays a plain stream as radio (no seek, station name shown, HLS
    /// accepted) when its URL is given as `x-rincon-mp3radio://host/path`.
    /// The scheme is dropped, https included: that is what the Sonos apps
    /// store and what the favourites in both households use.
    var sonosURI: String {
        let withoutScheme = streamURL.range(of: "://").map { String(streamURL[$0.upperBound...]) } ?? streamURL
        return "x-rincon-mp3radio://" + withoutScheme
    }

    /// Raw (unescaped) DIDL-Lite in the shape Sonos uses for its own radio
    /// favourites; `SOAPClient.call` escapes it for the envelope.
    var didlMetadata: String {
        """
        <DIDL-Lite xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/" xmlns:r="urn:schemas-rinconnetworks-com:metadata-1-0/" xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/"><item id="R:0/0/0" parentID="R:0/0" restricted="true"><dc:title>\(XMLHelpers.escapeXML(name))</dc:title><upnp:class>object.item.audioItem.audioBroadcast</upnp:class><desc id="cdudn" nameSpace="urn:schemas-rinconnetworks-com:metadata-1-0/">SA_RINCON65031_</desc></item></DIDL-Lite>
        """
    }

    /// As a library row, so it plays through the same path as a favourite.
    var browseItem: BrowseItem {
        BrowseItem(id: "radio:\(streamURL)", parentID: "radio", title: name, subtitle: "Radio italiana",
                   uri: sonosURI, metadata: didlMetadata, albumArtURL: logoURL, isContainer: false)
    }

    static func isRadioURI(_ uri: String) -> Bool {
        uri.hasPrefix("x-rincon-mp3radio:")
    }

    /// While a station plays, Sonos reports its track URI by codec: the
    /// transport URI itself for MP3, `aac://http://…` for AAC and
    /// `hls-radio://http://…` for HLS. Any `<codec>://http(s)://` wrapper
    /// is a stream Sonos opened as radio.
    static func isRadioTrackURI(_ uri: String) -> Bool {
        if isRadioURI(uri) { return true }
        guard let schemeEnd = uri.range(of: "://") else { return false }
        let rest = uri[schemeEnd.upperBound...]
        return rest.hasPrefix("http://") || rest.hasPrefix("https://")
    }

    /// Same order and names as the Home Assistant list (wiki: services/home-assistant).
    static let italian: [RadioStation] = [
        RadioStation("Rai Radio 1", "http://icestreaming.rai.it/1.mp3"),
        RadioStation("Rai Radio 2", "http://icestreaming.rai.it/2.mp3", logo: "https://i.imgur.com/gWbnr2R.jpg"),
        RadioStation("Rai Radio 3", "http://icestreaming.rai.it/3.mp3",
                     logo: "https://www.raicom.rai.it/wp-content/uploads/2021/12/RADIO3-1024x1024.jpg"),
        RadioStation("Rai Radio Classica", "http://icestreaming.rai.it/5.mp3"),
        RadioStation("Isoradio", "http://icestreaming.rai.it/6.mp3"),
        RadioStation("Radio 24", "http://shoutcast2.radio24.it:8000/;"),
        RadioStation("RTL 102.5", "https://streamingv2.shoutcast.com/rtl-1025",
                     logo: "https://cloud.rtl.it/assets/play.rtl.it/2.1.5/img/logo/favicon-96x96.png"),
        RadioStation("Radio Deejay", "http://streamcdnb1-4c4b867c89244861ac216426883d1ad0.msvdn.net/radiodeejay/radiodeejay/play1.m3u8"),
        RadioStation("Radio Capital", "https://4c4b867c89244861ac216426883d1ad0.msvdn.net/radiocapital/radiocapital/play1.m3u8",
                     logo: "https://cdn.gelestatic.it/capital/sites/2/2016/11/webradio-funkytown2-320x320.jpg"),
        RadioStation("m2o", "https://4c4b867c89244861ac216426883d1ad0.msvdn.net/radiom2o/radiom2o/master_ma.m3u8"),
        RadioStation("Radio 105", "http://icecast.unitedradio.it/Radio105.mp3",
                     logo: "https://upload.wikimedia.org/wikipedia/it/0/01/105.png"),
        RadioStation("Virgin Radio", "http://icecast.unitedradio.it/Virgin.mp3"),
        RadioStation("R101", "http://icecast.unitedradio.it/r101"),
        RadioStation("Radio Monte Carlo", "http://icecast.unitedradio.it/RMC.mp3"),
        RadioStation("Radio Italia", "https://radioitaliasmi.akamaized.net/hls/live/2093120/RISMI/stream01/streamPlaylist.m3u8"),
        RadioStation("RDS", "https://stream.rds.radio/audio/rds.stream_aac/playlist.m3u8"),
        RadioStation("Radio Kiss Kiss", "http://wma06.fluidstream.net:3614/;listen.pls",
                     logo: "https://kisskissitalia.it/wp-content/uploads/2021/07/cropped-favicon-kisskissitalia-180x180.png"),
        RadioStation("Radiofreccia", "https://streamingv2.shoutcast.com/radiofreccia"),
        RadioStation("Radio Subasio", "http://icy.unitedradio.it/Subasio.mp3"),
        RadioStation("Radio Zeta", "https://streamingv2.shoutcast.com/radio-zeta_48.aac",
                     logo: "https://radiozeta.rtl.it/favicon-96x96.png"),
    ]
}
