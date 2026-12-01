import Foundation

/// Style source for the privacy-zone map. Production loads the vector style
/// from the loopback proxy so every tile, glyph and sprite goes through the
/// relay; the simulator build can point straight at the CDN for screenshots.
enum MapConfig {
    static var styleURL: URL? {
        #if DEBUG
        let direct = UserDefaults.standard.bool(forKey: "rm.mapDirect")
        if direct {
            return Bundle.main.url(
                forResource: "map_style_zone_direct", withExtension: "json"
            )
        }
        return nil
        #else
        return nil
        #endif
    }
}
