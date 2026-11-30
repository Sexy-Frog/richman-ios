import SwiftUI
import CoreLocation
import RichManCore

/// Full-screen privacy-zone editor. The map fills the screen, a crosshair
/// marks the centre, and a floating card carries radius/action/save. New
/// zones start at the current location as soon as CoreLocation delivers a fix.
struct ZoneEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var tor: TorSession
    @EnvironmentObject private var location: LocationProvider

    @State private var center: CLLocationCoordinate2D
    @State private var radius: Double
    @State private var action: SecurityZone.Action
    @State private var recenterToken = 0
    @State private var showLocationPrimer = false
    @State private var waitingForInitialFix = false
    @State private var insideNow: Bool?
    @State private var query = ""
    @State private var results: [GeocodeResult] = []
    @State private var searching = false
    @State private var searchError: String?
    @FocusState private var searchFocused: Bool

    private let startsNew: Bool

    private var zoneAccent: Color { Color(hex: 0x2EC4A6) }
    private var zoneDeep: Color { Color(hex: 0x0E8F7E) }
    private var zoneInk: Color { Color(hex: 0x123A34) }

    init(zone: SecurityZone?) {
        let base = zone ?? SecurityZone(
            latitude: 35.6812,
            longitude: 139.7671,
            radius: 300,
            action: .lock
        )
        startsNew = zone == nil
        _center = State(initialValue: base.center)
        _radius = State(initialValue: base.radius)
        _action = State(initialValue: base.action)
    }

    var body: some View {
        ZStack {
            ZonePickerMap(
                center: $center,
                radius: $radius,
                styleURL: tor.mapStyleURL ?? MapConfig.styleURL,
                recenter: recenterToken
            )
            .ignoresSafeArea()

            VStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.35))
                        .frame(width: 64, height: 64)
                    Circle()
                        .fill(Color.white)
                        .frame(width: 48, height: 48)
                        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                    Text("🏡")
                        .font(.system(size: 24))
                }
                Text("\(Int(radius))m")
                    .font(.system(size: 12, weight: .heavy, design: .rounded))
                    .foregroundStyle(zoneInk)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.white, in: Capsule())
                    .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
            }

            Text("© OpenStreetMap contributors")
                .font(.system(size: 8))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(.ultraThinMaterial, in: Capsule())
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.top, 60)
                .padding(.leading, 12)

            VStack(spacing: 10) {
                topBar
                searchBar
                if !results.isEmpty {
                    resultsCard
                }
                if let searchError {
                    Text(searchError)
                        .font(.caption)
                        .foregroundStyle(RM.error)
                        .padding(.horizontal, 16)
                }
                Spacer()
                bottomCard
            }
        }
        .onAppear {
            prepareInitialCenter()
            MapProxy.shared.prefetch(
                latitude: center.latitude,
                longitude: center.longitude,
                zoom: 16
            )
        }
        .onChange(of: recenterToken) { _, _ in
            MapProxy.shared.prefetch(
                latitude: center.latitude,
                longitude: center.longitude,
                zoom: 16
            )
        }
        .onChange(of: tor.mapStyleURL) { _, _ in
            MapProxy.shared.prefetch(
                latitude: center.latitude,
                longitude: center.longitude,
                zoom: 16
            )
        }
        .onChange(of: location.location?.timestamp) { _, _ in
            guard waitingForInitialFix, let fix = location.location else { return }
            waitingForInitialFix = false
            center = fix.coordinate
            recenterToken += 1
        }
        .sheet(isPresented: $showLocationPrimer) {
            LocationPrimer().environmentObject(location)
        }
    }

    private var topBar: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(RM.onSurface)
                    .frame(width: 40, height: 40)
                    .background(Color.white, in: Circle())
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            }
            .buttonStyle(.plain)
            Spacer()
            HStack(spacing: 6) {
                Text("🛡️")
                    .font(.system(size: 15))
                Text("プライバシーゾーン")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(zoneInk)
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            .background(Color.white, in: Capsule())
            .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            Spacer()
            Color.clear.frame(width: 40, height: 40)
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(zoneDeep)
            TextField("住所・駅名・施設名を検索", text: $query)
                .font(.subheadline)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
                .onSubmit { search() }
            if searching {
                ProgressView().scaleEffect(0.75)
            } else if !query.isEmpty {
                Button {
                    query = ""
                    results = []
                    searchError = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(RM.onSurfaceVariant)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 15)
        .frame(height: 48)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .padding(.horizontal, 14)
    }

    private var resultsCard: some View {
        VStack(spacing: 0) {
            ForEach(Array(results.prefix(4))) { result in
                Button { apply(result) } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(result.name)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(RM.onSurface)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(distanceLabel(result))
                            .font(.caption2)
                            .foregroundStyle(RM.primary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                }
                .buttonStyle(.plain)
                if result.id != results.prefix(4).last?.id {
                    Divider().padding(.leading, 14)
                }
            }
        }
        .background(
            Color.white,
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .padding(.horizontal, 14)
    }

    private var bottomCard: some View {
        VStack(spacing: 16) {
            Capsule()
                .fill(RM.onSurfaceVariant.opacity(0.22))
                .frame(width: 38, height: 5)
                .padding(.top, 2)

            HStack(alignment: .lastTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("ゾーンの半径")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(RM.onSurfaceVariant)
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text("\(Int(radius))")
                            .font(.system(size: 36, weight: .heavy, design: .rounded))
                            .foregroundStyle(zoneInk)
                        Text("m")
                            .font(.headline.weight(.bold))
                            .foregroundStyle(zoneDeep)
                    }
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("入室すると")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(RM.onSurfaceVariant)
                    Text(action.label)
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(zoneDeep)
                }
            }

            Slider(value: $radius, in: 50...3000, step: 50)
                .tint(zoneAccent)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(SecurityZone.Action.allCases) { item in
                        Button {
                            withAnimation(.easeOut(duration: 0.15)) {
                                action = item
                            }
                        } label: {
                            Text(item.label)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(
                                    action == item ? .white : RM.onSurface
                                )
                                .padding(.horizontal, 13)
                                .frame(height: 34)
                                .background(
                                    action == item
                                        ? zoneDeep
                                        : RM.surfaceVariant,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Button { save() } label: {
                Text("この範囲に設定")
                    .font(.headline.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(
                        LinearGradient(
                            colors: [zoneAccent, zoneDeep],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous)
                    )
                    .shadow(color: zoneDeep.opacity(0.35), radius: 10, y: 5)
            }
            .buttonStyle(.plain)

            HStack(spacing: 10) {
                Button { centerOnCurrentLocation() } label: {
                    Label("現在地を中心に", systemImage: "location.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(zoneDeep)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background(
                            zoneAccent.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                }
                .buttonStyle(.plain)

                Button { checkCurrentLocation() } label: {
                    Label("範囲内か確認", systemImage: "scope")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(zoneDeep)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background(
                            zoneAccent.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
            }

            if let insideNow {
                Label(
                    insideNow ? "現在地はこのゾーンの内側です" : "現在地はこのゾーンの外側です",
                    systemImage: insideNow ? "checkmark.circle.fill" : "circle"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(insideNow ? zoneDeep : RM.onSurfaceVariant)
            }

            Text("地図を動かすと円の中心が動きます。円の内側に入ると「\(action.label)」を実行します。位置情報は端末内の判定だけに使い、サーバーには送信しません。")
                .font(.caption2)
                .foregroundStyle(RM.onSurfaceVariant)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 16)
        .background(
            RM.surface,
            in: RoundedRectangle(cornerRadius: 30, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 30, style: .continuous)
                .stroke(Color.white.opacity(0.65), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.14), radius: 24, y: 8)
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func prepareInitialCenter() {
        guard startsNew else { return }
        if let fix = location.location {
            center = fix.coordinate
            recenterToken += 1
            return
        }
        waitingForInitialFix = true
        if location.hasPermission {
            location.startIfAuthorized()
        } else if location.authorization == .notDetermined {
            location.requestPermission()
        }
    }

    private func centerOnCurrentLocation() {
        guard location.hasPermission else {
            showLocationPrimer = true
            return
        }
        if let fix = location.location {
            waitingForInitialFix = false
            center = fix.coordinate
            recenterToken += 1
        } else {
            waitingForInitialFix = true
            location.startIfAuthorized()
        }
    }

    private func distanceLabel(_ result: GeocodeResult) -> String {
        let origin = CLLocation(
            latitude: center.latitude, longitude: center.longitude
        )
        let target = CLLocation(latitude: result.lat, longitude: result.lon)
        let meters = origin.distance(from: target)
        if meters < 1000 {
            return "\(Int(meters))m・この場所を中心にする"
        }
        return String(
            format: "%.1fkm・この場所を中心にする", meters / 1000
        )
    }

    private func search() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        searchFocused = false
        searching = true
        searchError = nil
        Task {
            defer { searching = false }
            guard let transport = tor.readyTransport else {
                searchError = "ネットワークに接続できません"
                return
            }
            do {
                let client = RelayClient(transport: transport)
                let found = try await client.geocode(
                    query: text,
                    lat: center.latitude,
                    lon: center.longitude
                )
                let origin = CLLocation(
                    latitude: center.latitude, longitude: center.longitude
                )
                results = found.sorted {
                    origin.distance(
                        from: CLLocation(latitude: $0.lat, longitude: $0.lon)
                    ) < origin.distance(
                        from: CLLocation(latitude: $1.lat, longitude: $1.lon)
                    )
                }
                results = Array(results.prefix(5))
                if results.isEmpty { searchError = "見つかりませんでした" }
            } catch {
                searchError = "検索できませんでした。時間をおいてお試しください。"
            }
        }
    }

    private func apply(_ result: GeocodeResult) {
        center = CLLocationCoordinate2D(
            latitude: result.lat, longitude: result.lon
        )
        recenterToken += 1
        results = []
        query = ""
        searchError = nil
        searchFocused = false
        MapProxy.shared.prefetch(
            latitude: result.lat, longitude: result.lon, zoom: 16
        )
    }

    private func checkCurrentLocation() {
        guard location.hasPermission else {
            showLocationPrimer = true
            return
        }
        guard let fix = location.location else {
            waitingForInitialFix = true
            location.startIfAuthorized()
            return
        }
        let zone = CLLocation(latitude: center.latitude, longitude: center.longitude)
        insideNow = fix.distance(from: zone) <= radius
    }

    private func save() {
        SecurityZoneStore.current = SecurityZone(
            latitude: center.latitude,
            longitude: center.longitude,
            radius: radius,
            action: action
        )
        dismiss()
    }
}
