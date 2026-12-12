import Foundation
import ImageIO
import UIKit

/// Reads the position a photo already carries.
///
/// Two callers: the PhotosPicker path (the user picked an image, so the file is
/// already reachable) and the DCIM walk (the library is read directly when the
/// sandbox reach is available). Neither needs a location grant.
enum ImageLocation {
    static func coordinate(from data: Data) -> (lat: Double, lon: Double, ts: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return nil
        }
        return coordinate(source: source)
    }

    static func coordinate(from url: URL) -> (lat: Double, lon: Double, ts: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        return coordinate(source: source)
    }

    private static func coordinate(
        source: CGImageSource
    ) -> (lat: Double, lon: Double, ts: Int)? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any],
              let gps = props[kCGImagePropertyGPSDictionary]
                as? [CFString: Any],
              let rawLat = value(gps[kCGImagePropertyGPSLatitude]),
              let rawLon = value(gps[kCGImagePropertyGPSLongitude])
        else { return nil }
        let latRef = (gps[kCGImagePropertyGPSLatitudeRef] as? String ?? "N")
            .uppercased()
        let lonRef = (gps[kCGImagePropertyGPSLongitudeRef] as? String ?? "E")
            .uppercased()
        let latitude = latRef == "S" ? -rawLat : rawLat
        let longitude = lonRef == "W" ? -rawLon : rawLon
        guard abs(latitude) <= 90, abs(longitude) <= 180,
              !(latitude == 0 && longitude == 0) else { return nil }
        var stamp = Int(Date().timeIntervalSince1970)
        if let exif = props[kCGImagePropertyExifDictionary]
            as? [CFString: Any],
           let text = exif[kCGImagePropertyExifDateTimeOriginal] as? String,
           let date = formatter.date(from: text) {
            stamp = Int(date.timeIntervalSince1970)
        }
        return (latitude, longitude, stamp)
    }

    private static func value(_ raw: Any?) -> Double? {
        if let number = raw as? NSNumber { return number.doubleValue }
        if let parts = raw as? [Double], parts.count == 3 {
            return parts[0] + parts[1] / 60 + parts[2] / 3600
        }
        if let parts = raw as? [NSNumber], parts.count == 3 {
            return parts[0].doubleValue + parts[1].doubleValue / 60
                + parts[2].doubleValue / 3600
        }
        return nil
    }

    private static let formatter: DateFormatter = {
        let format = DateFormatter()
        format.dateFormat = "yyyy:MM:dd HH:mm:ss"
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        return format
    }()
}
