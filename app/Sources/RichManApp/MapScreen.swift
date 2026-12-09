import Foundation

/// Style source for the privacy-zone map. Production loads the vector style
/// from the loopback proxy so every tile, glyph and sprite goes through the
/// relay; the simulator build can point straight at the CDN for screenshots.
enum MapConfig {
    /// Bundled style. Map data now comes straight from the CDN: the relay host
    /// is refused by the upstream (Cloudflare 1010), and the app talks to the
    /// relay directly since Tor was removed, so proxying tiles bought nothing.
    static var styleURL: URL? {
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "rm.mapDirect") {
            return Bundle.main.url(
                forResource: "map_style_zone_direct", withExtension: "json"
            )
        }
        #endif
        return Bundle.main.url(
            forResource: "map_style_zone_cdn", withExtension: "json"
        )
    }
}
