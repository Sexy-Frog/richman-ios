import SwiftUI
import MapLibre
import CoreLocation
import UIKit

/// Map used to pick a privacy-zone centre. The map stays still under a fixed
/// marker; panning moves the bound coordinate. The zone is a soft halo with a
/// crisp ring so the map stays readable through it.
struct ZonePickerMap: UIViewRepresentable {
    @Binding var center: CLLocationCoordinate2D
    @Binding var radius: Double
    let styleURL: URL?
    var recenter: Int = 0
    /// Bumped when the radius changes on purpose (preset or slider end) so the
    /// camera reframes to keep the whole circle visible.
    var fit: Int = 0
    /// Bumped when a search result is chosen: zoom in far enough that the
    /// building itself is recognisable, even if the map was zoomed out.
    var focus: Int = 0
    var focusZoom: Double = 17.3
    /// Space kept clear at the top (search bar) and bottom (sheet) so the
    /// camera centre lands in the visible part of the screen.
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0

    func makeUIView(context: Context) -> MLNMapView {
        let map = MLNMapView(frame: .zero, styleURL: styleURL)
        map.delegate = context.coordinator
        map.showsLogoView = false
        map.showsAttributionButton = false
        map.logoView.isHidden = true
        map.attributionButton.isHidden = true
        // Matches the map's own background so the first frame does not flash
        // a different colour while the style loads.
        map.backgroundColor = UIColor(
            red: 0.968, green: 0.972, blue: 0.980, alpha: 1
        )
        map.tintColor = UIColor(
            red: 0.227, green: 0.463, blue: 0.941, alpha: 1
        )
        map.maximumZoomLevel = 18
        map.contentInset = UIEdgeInsets(
            top: topInset, left: 0, bottom: bottomInset, right: 0
        )
        map.setCenter(center, zoomLevel: 16.4, animated: false)
        // A gentle tilt: buildings extrude into the Zenly/whoo reading of a
        // city block while the ring stays fully visible.
        map.setCamera(
            MLNMapCamera(
                lookingAtCenter: center,
                altitude: map.camera.altitude,
                pitch: 28,
                heading: 0
            ),
            animated: false
        )
        context.coordinator.lastRecenter = recenter
        context.coordinator.lastFit = fit
        context.coordinator.lastFocus = focus
        context.coordinator.lastStyleURL = styleURL
        context.coordinator.lastRadius = radius
        context.coordinator.installCircle(
            on: map, center: center, radius: radius
        )
        applyTilt(on: map, animated: false)
        return map
    }


    /// MapLibre resets pitch when the camera is recentred, so re-apply the tilt
    /// after every camera move. Keeps the altitude (zoom) unchanged.
    private func applyTilt(on map: MLNMapView, animated: Bool) {
        guard abs(map.camera.pitch - 28) > 0.5 else { return }
        map.setCamera(
            MLNMapCamera(
                lookingAtCenter: map.centerCoordinate,
                altitude: map.camera.altitude,
                pitch: 28,
                heading: map.camera.heading
            ),
            animated: animated
        )
    }

    func updateUIView(_ map: MLNMapView, context: Context) {
        context.coordinator.parent = self
        let inset = UIEdgeInsets(
            top: topInset, left: 0, bottom: bottomInset, right: 0
        )
        if map.contentInset != inset {
            map.contentInset = inset
        }
        if let styleURL, styleURL != context.coordinator.lastStyleURL {
            context.coordinator.lastStyleURL = styleURL
            map.styleURL = styleURL
            context.coordinator.circleSource = nil
        }
        if focus != context.coordinator.lastFocus {
            context.coordinator.lastFocus = focus
            map.setCenter(center, zoomLevel: focusZoom, animated: true)
            context.coordinator.installCircle(
                on: map, center: center, radius: radius
            )
            applyTilt(on: map, animated: true)
        }
        if fit != context.coordinator.lastFit {
            context.coordinator.lastFit = fit
            map.setCenter(
                center,
                zoomLevel: context.coordinator.fitZoom(
                    on: map, center: center, radius: radius
                ),
                animated: true
            )
        }
        if radius != context.coordinator.lastRadius {
            context.coordinator.lastRadius = radius
            context.coordinator.installCircle(
                on: map, center: map.centerCoordinate, radius: radius
            )
        }
        if !context.coordinator.didInitialFit, map.bounds.width > 0 {
            context.coordinator.didInitialFit = true
            context.coordinator.lastFit = fit
            map.setCenter(
                center,
                zoomLevel: context.coordinator.fitZoom(
                    on: map, center: center, radius: radius
                ),
                animated: false
            )
        }
        applyTilt(on: map, animated: false)
        guard recenter != context.coordinator.lastRecenter else { return }
        context.coordinator.lastRecenter = recenter
        map.setCenter(center, zoomLevel: map.zoomLevel, animated: true)
        context.coordinator.installCircle(
            on: map, center: center, radius: radius
        )
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, MLNMapViewDelegate {
        var parent: ZonePickerMap
        var lastRecenter = 0
        var lastFit = 0
        var lastFocus = 0
        var didInitialFit = false
        var lastStyleURL: URL?
        var lastRadius: Double = 0
        var circleSource: MLNShapeSource?

        private let accent = UIColor(
            red: 0.227, green: 0.463, blue: 0.941, alpha: 1
        )

        init(_ parent: ZonePickerMap) {
            self.parent = parent
        }

        /// MapLibre zooms on 512 pt tiles, hence the 78 271 constant.
        func fitZoom(
            on map: MLNMapView,
            center: CLLocationCoordinate2D,
            radius: Double
        ) -> Double {
            let width = Double(map.bounds.width)
            let visibleHeight = Double(
                max(120, map.bounds.height - parent.topInset - parent.bottomInset)
            )
            let span = min(width, visibleHeight) * 0.30
            let metresPerPoint = max(0.2, max(40, radius) / max(1, span))
            let lat = center.latitude * .pi / 180
            let zoom = log2(78_271.515 * cos(lat) / metresPerPoint)
            return min(18.0, max(9.0, zoom))
        }

        func mapView(_ mapView: MLNMapView, regionDidChangeAnimated animated: Bool) {
            parent.center = mapView.centerCoordinate
            installCircle(
                on: mapView,
                center: mapView.centerCoordinate,
                radius: parent.radius
            )
        }

        func mapView(_ mapView: MLNMapView, didFinishLoading style: MLNStyle) {
            circleSource = nil
            installCircle(
                on: mapView,
                center: mapView.centerCoordinate,
                radius: parent.radius
            )
        }

        func installCircle(
            on mapView: MLNMapView,
            center: CLLocationCoordinate2D,
            radius: Double
        ) {
            guard let style = mapView.style else { return }
            let coordinates = Self.circle(
                center: center, radius: max(20, radius)
            )
            let polygon = coordinates.withUnsafeBufferPointer { buffer in
                MLNPolygon(
                    coordinates: buffer.baseAddress!,
                    count: UInt(buffer.count)
                )
            }
            if let source = circleSource, style.source(withIdentifier: "rm-zone") != nil {
                source.shape = polygon
                return
            }
            if style.source(withIdentifier: "rm-zone") == nil {
                let source = MLNShapeSource(
                    identifier: "rm-zone", shape: polygon, options: nil
                )
                circleSource = source
                style.addSource(source)

                // Wide, very light halo: the zone reads as a sticker laid on
                // the map instead of a flat overlay.
                let halo = MLNFillStyleLayer(
                    identifier: "rm-zone-halo", source: source
                )
                halo.fillColor = NSExpression(
                    forConstantValue: accent.withAlphaComponent(0.12)
                )
                halo.fillOpacity = NSExpression(forConstantValue: 1.0)
                style.addLayer(halo)

                // White casing under the ring keeps the edge legible over
                // roads, water and labels.
                let casing = MLNLineStyleLayer(
                    identifier: "rm-zone-casing", source: source
                )
                casing.lineColor = NSExpression(
                    forConstantValue: UIColor.white.withAlphaComponent(0.95)
                )
                casing.lineWidth = NSExpression(forConstantValue: 7.0)
                casing.lineJoin = NSExpression(forConstantValue: "round")
                style.addLayer(casing)

                let ring = MLNLineStyleLayer(
                    identifier: "rm-zone-ring", source: source
                )
                ring.lineColor = NSExpression(forConstantValue: accent)
                ring.lineWidth = NSExpression(forConstantValue: 2.5)
                ring.lineJoin = NSExpression(forConstantValue: "round")
                style.addLayer(ring)
            } else if let existing = style.source(withIdentifier: "rm-zone")
                as? MLNShapeSource {
                circleSource = existing
                existing.shape = polygon
            }
        }

        private static func circle(
            center: CLLocationCoordinate2D,
            radius: Double
        ) -> [CLLocationCoordinate2D] {
            // 96 points is smooth at the largest radius and cheap to rebuild
            // on every pan.
            let points = 96
            let earth = 6_371_000.0
            let lat = center.latitude * .pi / 180
            var out = [CLLocationCoordinate2D]()
            out.reserveCapacity(points + 1)
            for i in 0...points {
                let bearing = Double(i) / Double(points) * 2 * .pi
                let angular = radius / earth
                let lat2 = asin(
                    sin(lat) * cos(angular)
                        + cos(lat) * sin(angular) * cos(bearing)
                )
                let lon2 = center.longitude * .pi / 180 + atan2(
                    sin(bearing) * sin(angular) * cos(lat),
                    cos(angular) - sin(lat) * sin(lat2)
                )
                out.append(
                    CLLocationCoordinate2D(
                        latitude: lat2 * 180 / .pi,
                        longitude: lon2 * 180 / .pi
                    )
                )
            }
            return out
        }
    }
}
