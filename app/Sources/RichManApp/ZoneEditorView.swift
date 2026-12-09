import SwiftUI
import CoreLocation
import RichManCore

/// Full-screen privacy-zone editor. The map fills the screen and stays the
/// hero of the layout: a compact sheet at the bottom carries the radius, the
/// action and the save button, while the marker and two round actions float on
/// the map itself.
struct ZoneEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var tor: TorSession
    @EnvironmentObject private var location: LocationProvider

    @State private var center: CLLocationCoordinate2D
    @State private var radius: Double
    @State private var action: SecurityZone.Action
    @State private var name: String
    @State private var recenterToken = 0
    @State private var fitToken = 0
    @State private var focusToken = 0
    @State private var showLocationPrimer = false
    @State private var waitingForInitialFix = false
    @State private var insideNow: Bool?
    @State private var query = ""
    @State private var results: [GeocodeResult] = []
    @State private var searching = false
    @State private var searchError: String?
    @FocusState private var searchFocused: Bool
    /// The sheet folds down to the radius row and the save button.
    @State private var compactSheet = false

    private let startsNew: Bool
    private let existingId: UUID?

    /// Kept clear at the top (bar + search) and bottom (sheet) so the marker
    /// sits in the middle of what the user can actually see.
    private let mapTopInset: CGFloat = 132
    /// Height the sheet occupies. Collapsed, the map gets the space back.
    private var mapBottomInset: CGFloat { compactSheet ? 238 : 372 }

    private var accent: Color { Color(hex: 0x3A76F0) }
    private var deep: Color { Color(hex: 0x2C62D6) }
    private var ink: Color { Color(hex: 0x111315) }
    /// Chrome drawn on white map cards: fixed so dark mode cannot make it
    /// white-on-white.
    private var chromeInk: Color { Color(hex: 0x111315) }
    private var chromeMuted: Color { Color(hex: 0x6B7280) }

    init(zone: SecurityZone?) {
        let base = zone ?? SecurityZone(
            latitude: 35.6812,
            longitude: 139.7671,
            radius: 300,
            action: .lock
        )
        startsNew = zone == nil
        existingId = zone?.id
        _center = State(initialValue: base.center)
        _radius = State(initialValue: base.radius)
        _action = State(initialValue: base.action)
        _name = State(initialValue: base.name)
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                ZonePickerMap(
                    center: $center,
                    radius: $radius,
                    styleURL: MapConfig.styleURL ?? tor.mapStyleURL,
                    recenter: recenterToken,
                    fit: fitToken,
                    focus: focusToken,
                    topInset: mapTopInset,
                    bottomInset: mapBottomInset
                )
                .ignoresSafeArea()

                // Soft scrim so the sheet and the marker always have contrast,
                // whatever the map colour underneath is.
                LinearGradient(
                    colors: [
                        .white.opacity(0.0),
                        .white.opacity(0.0),
                        .white.opacity(0.55)
                    ],
                    startPoint: .center,
                    endPoint: .bottom
                )
                .ignoresSafeArea()
                .allowsHitTesting(false)

                centerMarker
                    .position(
                        x: proxy.size.width / 2,
                        y: mapTopInset
                            + (proxy.size.height - mapTopInset - mapBottomInset) / 2
                    )

                VStack(spacing: 8) {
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
                    HStack(alignment: .bottom) {
                        attribution
                        Spacer()
                        floatingActions
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                    bottomSheet
                }
            }
        }
        .onAppear {
            prepareInitialCenter()
            MapProxy.shared.prefetch(
                latitude: center.latitude,
                longitude: center.longitude,
                zoom: 15
            )
        }
        .onChange(of: recenterToken) { _ in
            MapProxy.shared.prefetch(
                latitude: center.latitude,
                longitude: center.longitude,
                zoom: 15
            )
        }
        .onChange(of: tor.mapStyleURL) { _ in
            MapProxy.shared.prefetch(
                latitude: center.latitude,
                longitude: center.longitude,
                zoom: 15
            )
        }
        .onChange(of: location.location?.timestamp) { _ in
            guard waitingForInitialFix, let fix = location.location else { return }
            waitingForInitialFix = false
            center = fix.coordinate
            recenterToken += 1
        }
        .sheet(isPresented: $showLocationPrimer) {
            LocationPrimer().environmentObject(location)
        }
        // The map has no dark variant yet: keep the chrome light so the sheet
        // and the map read as one surface.
        .preferredColorScheme(.light)
    }

    private func setCompact(_ compact: Bool) {
        withAnimation(.easeOut(duration: 0.22)) { compactSheet = compact }
    }

    // MARK: map furniture

    private var centerMarker: some View {
        ZStack {
            Circle()
                .fill(accent.opacity(0.16))
                .frame(width: 66, height: 66)
            Circle()
                .fill(Color.white)
                .frame(width: 40, height: 40)
                .shadow(color: .black.opacity(0.2), radius: 10, y: 4)
            Circle()
                .stroke(accent.opacity(0.55), lineWidth: 2)
                .frame(width: 24, height: 24)
            Circle()
                .fill(deep)
                .frame(width: 9, height: 9)
        }
        .allowsHitTesting(false)
    }

    private var attribution: some View {
        Text("© OpenStreetMap · OpenFreeMap")
            .font(.system(size: 8, weight: .medium))
            .foregroundStyle(chromeMuted)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(.white.opacity(0.82), in: Capsule())
    }

    private var floatingActions: some View {
        VStack(spacing: 10) {
            Button { centerOnCurrentLocation() } label: {
                Image(systemName: "location.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(deep)
                    .frame(width: 46, height: 46)
                    .background(.white, in: Circle())
                    .shadow(color: .black.opacity(0.16), radius: 12, y: 4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("現在地を中心にする")

            Button { checkCurrentLocation() } label: {
                Image(systemName: "scope")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(
                        insideNow == true ? .white : deep
                    )
                    .frame(width: 46, height: 46)
                    .background(
                        insideNow == true ? deep : Color.white,
                        in: Circle()
                    )
                    .shadow(color: .black.opacity(0.16), radius: 12, y: 4)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("現在地が範囲内か確認")
        }
    }

    // MARK: top chrome

    private var topBar: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(chromeInk)
                    .frame(width: 40, height: 40)
                    .background(.white, in: Circle())
                    .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
            }
            .buttonStyle(.plain)
            Spacer()
            HStack(spacing: 7) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(accent)
                Text("プライバシーゾーン")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                    .foregroundStyle(ink)
            }
            .padding(.horizontal, 14)
            .frame(height: 40)
            .background(.white, in: Capsule())
            .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
            Spacer()
            Color.clear.frame(width: 40, height: 40)
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(deep)
            TextField(
                "", text: $query,
                prompt: Text("住所・駅名・施設名を検索")
                    .foregroundColor(chromeMuted)
            )
                .font(.subheadline)
                .foregroundStyle(chromeInk)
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
                        .foregroundStyle(chromeMuted)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 15)
        .frame(height: 46)
        .background(.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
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
                            .foregroundStyle(chromeInk)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        Text(distanceLabel(result))
                            .font(.caption2)
                            .foregroundStyle(deep)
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
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .padding(.horizontal, 14)
    }

    // MARK: bottom sheet

    private var radiusLabel: String {
        if radius >= 1000 {
            return String(format: "%.1f km", radius / 1000)
        }
        return "\(Int(radius)) m"
    }

    private var bottomSheet: some View {
        VStack(spacing: 12) {
            Button {
                setCompact(!compactSheet)
            } label: {
                HStack(spacing: 7) {
                    Capsule()
                        .fill(RM.onSurfaceVariant.opacity(0.25))
                        .frame(width: 38, height: 5)
                    Image(
                        systemName: compactSheet ? "chevron.up" : "chevron.down"
                    )
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(RM.onSurfaceVariant)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onEnded { value in
                        if value.translation.height > 24 {
                            setCompact(true)
                        } else if value.translation.height < -24 {
                            setCompact(false)
                        }
                    }
            )
            .padding(.top, 2)

            if !compactSheet {
            HStack(spacing: 8) {
                Image(systemName: "tag.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(deep.opacity(0.85))
                TextField("名前（例: 自宅・職場）", text: $name)
                    .font(.system(size: 13, weight: .semibold))
                    .submitLabel(.done)
                if !name.isEmpty {
                    Button {
                        name = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(RM.onSurfaceVariant.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(
                RM.surfaceVariant,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            }

            HStack(alignment: .lastTextBaseline) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("ゾーンの半径")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(RM.onSurfaceVariant)
                    Text(radiusLabel)
                        .font(.system(size: 32, weight: .heavy, design: .rounded))
                        .foregroundStyle(RM.onSurface)
                        .contentTransition(.numericText())
                }
                Spacer()
                HStack(spacing: 6) {
                    ForEach(Self.presets, id: \.self) { preset in
                        Button {
                            withAnimation(.easeOut(duration: 0.18)) {
                                radius = Double(preset)
                                fitToken += 1
                            }
                        } label: {
                            Text(presetLabel(preset))
                                .font(.system(size: 11, weight: .bold, design: .rounded))
                                .foregroundStyle(
                                    Int(radius) == preset ? .white : RM.onSurface
                                )
                                .padding(.horizontal, 9)
                                .frame(height: 28)
                                .background(
                                    Int(radius) == preset
                                        ? deep
                                        : RM.surfaceVariant,
                                    in: Capsule()
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !compactSheet {
            Slider(
                value: $radius,
                in: 50...3000,
                step: 50,
                onEditingChanged: { editing in
                    if !editing { fitToken += 1 }
                }
            )
            .tint(accent)

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 8),
                    GridItem(.flexible(), spacing: 8),
                ],
                spacing: 8
            ) {
                ForEach(SecurityZone.Action.allCases) { item in
                    Button {
                        withAnimation(.easeOut(duration: 0.15)) {
                            action = item
                        }
                    } label: {
                        Text(item.label)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(
                                action == item ? .white : RM.onSurface
                            )
                            .lineLimit(1)
                            .minimumScaleFactor(0.72)
                            .frame(maxWidth: .infinity)
                            .frame(height: 34)
                            .background(
                                action == item ? deep : RM.surfaceVariant,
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
                    .frame(height: 50)
                    .background(
                        LinearGradient(
                            colors: [accent, deep],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                    .shadow(color: deep.opacity(0.32), radius: 10, y: 5)
            }
            .buttonStyle(.plain)

            if !compactSheet {
            Text(
                insideNow == true
                    ? "現在地はこのゾーンの内側です"
                    : "円の内側に入ると「\(action.label)」を実行します"
            )
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(
                insideNow == true ? deep : RM.onSurfaceVariant
            )
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(
            RM.surface,
            in: RoundedRectangle(cornerRadius: 28, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .stroke(Color.white.opacity(0.7), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.16), radius: 22, y: 8)
        .padding(.horizontal, 10)
        .padding(.bottom, 4)
    }

    private static let presets: [Int] = [100, 300, 1000, 3000]

    private func presetLabel(_ value: Int) -> String {
        value >= 1000 ? "\(value / 1000)km" : "\(value)m"
    }

    // MARK: behaviour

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
        // A searched building should fill the frame, not stay a dot on a
        // city-wide map.
        focusToken += 1
        results = []
        query = ""
        searchError = nil
        searchFocused = false
        MapProxy.shared.prefetch(
            latitude: result.lat, longitude: result.lon, zoom: 15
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
        withAnimation(.easeOut(duration: 0.2)) {
            insideNow = fix.distance(from: zone) <= radius
        }
    }

    private func save() {
        SecurityZoneStore.upsert(
            SecurityZone(
                id: existingId ?? UUID(),
                name: name,
                latitude: center.latitude,
                longitude: center.longitude,
                radius: radius,
                action: action
            )
        )
        // The zone is what needs background updates, so this is where the
        // Always upgrade is requested.
        location.startBackgroundTracking()
        dismiss()
    }
}
