// VisualTraceRouteView.swift
// SNAP — Visual Trace Route with Map
// Created by Sevag Bardakjian
// Copyright © 2025-2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import SwiftUI
import MapKit

struct GeoHop: Identifiable, Hashable {
    static func == (lhs: GeoHop, rhs: GeoHop) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    let id = UUID()
    var hop: Int
    var ip: String
    var hostname: String
    var rtt: String
    var coordinate: CLLocationCoordinate2D?
    var city: String = ""
    var country: String = ""
    var countryCode: String = ""  // ISO 3166-1 alpha-2, used for the flag emoji
    var org: String = ""
}

final class VisualTraceViewModel: ObservableObject {
    @Published var hops: [GeoHop] = []
    @Published var isRunning = false
    @Published var process: Process?
    // Published as simple values so macOS 13 can observe without MapCameraPosition
    @Published var cameraLat: Double = 30
    @Published var cameraLon: Double = -40
    @Published var cameraLatDelta: Double = 80
    @Published var cameraLonDelta: Double = 120
    /// Hops the location service didn't answer for (not private addresses,
    /// which have no location by design).
    @Published var geoFailures = 0
    /// A bad host caught before the run, or traceroute's own error
    @Published var errorMessage: String?
    /// The host this run traced, for Copy/Export (the field may change later)
    @Published private(set) var target = ""

    // Identifies the current run. Without it a previous run's onFinish could
    // end a new run, and its late lookups appended old hops to the new list.
    private var runID = UUID()
    // Set by Stop, so the stopped traceroute's last lines start no lookups
    private var stopped = false
    private var lookups: [Task<Void, Never>] = []
    // Hop lines read in this run, so a run that found none can say so
    private var hopLines = 0

    var currentRegion: MKCoordinateRegion {
        MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: cameraLat, longitude: cameraLon),
            span: MKCoordinateSpan(latitudeDelta: cameraLatDelta, longitudeDelta: cameraLonDelta)
        )
    }

    func start(host: String) {
        stop()
        hops = []
        geoFailures = 0
        errorMessage = nil
        hopLines = 0
        let host = SystemToolInput.cleanHost(host)
        guard !host.isEmpty else { return }
        if let problem = SystemToolInput.hostProblem(host, tool: "traceroute") {
            errorMessage = problem
            return
        }
        target = host
        isRunning = true
        stopped = false
        let id = UUID()
        runID = id
        // Reset camera to world view
        cameraLat = 30; cameraLon = -40; cameraLatDelta = 80; cameraLonDelta = 120

        process = Shell.stream("/usr/sbin/traceroute", args: ["-m", "20", "-q", "1", "-w", "3", host],
            onLine: { [weak self] line in
                guard let self, self.runID == id, !self.stopped else { return }
                // traceroute's own errors ("unknown host") go to the banner
                if let err = SystemToolInput.tracerouteError(line) {
                    if self.errorMessage == nil || self.errorMessage == Self.noHopsMessage { self.errorMessage = err }
                    return
                }
                if let hop = parseTracerouteLine(line) {
                    hopLines += 1
                    lookups.append(Task { await self.geolocate(hop: hop, runID: id) })
                }
            },
            onFinish: { [weak self] in
                guard let self, self.runID == id else { return }
                self.isRunning = false
                // The last lines can land just after the finish, so look a
                // moment later before saying nothing came back
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self, self.runID == id, !self.stopped else { return }
                    if self.hopLines == 0 && self.errorMessage == nil { self.errorMessage = Self.noHopsMessage }
                }
            }
        )
    }

    /// Shown when traceroute ended without printing a hop or an error.
    static let noHopsMessage = "Traceroute ended without finding any hops. Check the host name and your connection."

    /// The note under the toolbar when some hops couldn't be placed.
    static func failureMessage(_ count: Int) -> String? {
        guard count > 0 else { return nil }
        return "Couldn't place \(count) hop\(count == 1 ? "" : "s") on the map. The location service didn't answer. Try again in a minute."
    }

    /// What an ipwho.is reply says about one hop.
    enum GeoReply: Equatable {
        case located(lat: Double?, lon: Double?, city: String, country: String, countryCode: String, org: String)
        /// Private or reserved address: no location, and that's expected
        case noLocation
        /// No usable answer (an error reply, a rate limit, not JSON)
        case failed
    }

    static func parseGeoReply(_ data: Data) -> GeoReply {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .failed }
        guard json["success"] as? Bool == true else {
            let message = (json["message"] as? String ?? "").lowercased()
            return message.contains("reserved") ? .noLocation : .failed
        }
        // Cast via NSNumber so integer lat/lon (39 vs 39.0) parse too.
        let lat = (json["latitude"] as? NSNumber)?.doubleValue
        let lon = (json["longitude"] as? NSNumber)?.doubleValue
        var org = ""
        if let conn = json["connection"] as? [String: Any] {
            let asn = conn["asn"].map { "AS\($0)" } ?? ""
            let name = (conn["org"] as? String) ?? (conn["isp"] as? String) ?? ""
            org = [asn, name].filter { !$0.isEmpty }.joined(separator: " ")
        }
        return .located(lat: lat, lon: lon,
                        city: json["city"] as? String ?? "",
                        country: json["country"] as? String ?? "",
                        countryCode: json["country_code"] as? String ?? "",
                        org: org)
    }

    private func parseTracerouteLine(_ line: String) -> GeoHop? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let hopNum = trimmed.split(separator: " ").first.flatMap({ Int($0) }) else { return nil }
        let parts = trimmed.components(separatedBy: " ").filter { !$0.isEmpty }
        var ip = "", hostname = ""
        var rttMs: Double?

        for (idx, tok) in parts.enumerated() {
            if tok.hasPrefix("(") {
                ip = tok.trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            } else if tok == "ms", idx > 0, let ms = Double(parts[idx - 1]) {
                if rttMs == nil { rttMs = ms }
            } else if let ms = Double(tok.replacingOccurrences(of: "ms", with: "")), ms > 0, !tok.hasPrefix("(") {
                if rttMs == nil { rttMs = ms }
            } else if idx > 0 && (tok.contains(".") || tok.contains(":")) && !tok.hasPrefix("(") {
                if hostname.isEmpty { hostname = tok }
            }
        }

        if parts.dropFirst().allSatisfy({ $0 == "*" }) {
            return GeoHop(hop: hopNum, ip: "", hostname: "No response", rtt: "* ms")
        }
        let rttStr = rttMs.map { String(format: "%.2f ms", $0) } ?? "* ms"
        return GeoHop(hop: hopNum, ip: ip, hostname: hostname.isEmpty ? ip : hostname, rtt: rttStr)
    }

    func stop() {
        stopped = true
        if process?.isRunning == true { process?.terminate() }
        // Cancelled lookups still list their hop, just without a location
        lookups.forEach { $0.cancel() }
        lookups.removeAll()
        isRunning = false
    }

    private func isPrivateIP(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 127 { return true }
        return false
    }

    @MainActor
    private func geolocate(hop: GeoHop, runID id: UUID) async {
        var h = hop
        guard !hop.ip.isEmpty && hop.ip != "*" && !isPrivateIP(hop.ip) else {
            guard runID == id else { return }
            hops.append(h)
            hops.sort { $0.hop < $1.hop }
            return
        }
        // ipwho.is — HTTPS, same service the GeoIP Lookup tab uses reliably.
        // (Earlier ip-api.com attempt hit unclear failures on some hops;
        // ipwho.is has been consistent for our other geolocation code path.)
        guard let url = URL(string: "https://ipwho.is/\(hop.ip)") else {
            guard runID == id else { return }
            hops.append(h)
            hops.sort { $0.hop < $1.hop }
            return
        }
        var failed = false
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            switch Self.parseGeoReply(data) {
            case .located(let lat, let lon, let city, let country, let code, let org):
                if let lat, let lon {
                    h.coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lon)
                }
                h.city = city
                h.country = country
                h.countryCode = code
                h.org = org
            case .noLocation:
                break
            case .failed:
                failed = true
            }
        } catch {
            // Stop cancels pending lookups; that isn't the service failing
            failed = !Task.isCancelled
            NSLog("VisualTrace geolocate failed for \(hop.ip): \(error.localizedDescription)")
        }
        // A newer run has started: this hop belongs to the old one
        guard runID == id else { return }
        if failed { geoFailures += 1 }
        hops.append(h)
        hops.sort { $0.hop < $1.hop }
        updateCamera()
    }

    private func updateCamera() {
        let coords = hops.compactMap { $0.coordinate }
        guard !coords.isEmpty else { return }
        if coords.count == 1 {
            cameraLat = coords[0].latitude
            cameraLon = coords[0].longitude
            cameraLatDelta = 8
            cameraLonDelta = 8
            return
        }
        let lats = coords.map { $0.latitude }
        let lons = coords.map { $0.longitude }
        cameraLat = (lats.min()! + lats.max()!) / 2
        cameraLon = (lons.min()! + lons.max()!) / 2
        cameraLatDelta = max(5, (lats.max()! - lats.min()!) * 1.5)
        cameraLonDelta = max(10, (lons.max()! - lons.min()!) * 1.5)
    }
}

// MARK: - macOS 14+ Map subview with its own @State MapCameraPosition
@available(macOS 14.0, *)
struct TraceMapView: View {
    let geoHops: [GeoHop]
    let polylineCoords: [CLLocationCoordinate2D]
    let region: MKCoordinateRegion

    @State private var position: MapCameraPosition = .automatic

    var body: some View {
        Map(position: $position) {
            ForEach(geoHops) { hop in
                if let coord = hop.coordinate {
                    Annotation("\(hop.hop)", coordinate: coord) {
                        ZStack {
                            Circle()
                                .fill(hop.hop == geoHops.last?.hop ? Color.green : Color.blue)
                                .frame(width: 28, height: 28)
                            Text("\(hop.hop)")
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                        }
                        .shadow(radius: 3)
                    }
                }
            }
            if polylineCoords.count > 1 {
                MapPolyline(coordinates: polylineCoords)
                    .stroke(.blue.opacity(0.7), lineWidth: 2.5)
            }
        }
        .mapStyle(.standard)
        .onChange(of: region.center.latitude, { _, _ in
            withAnimation(.easeInOut(duration: 0.6)) {
                position = .region(region)
            }
        })
        .onChange(of: region.center.longitude, { _, _ in
            withAnimation(.easeInOut(duration: 0.6)) {
                position = .region(region)
            }
        })
    }
}

// MARK: - Main View
struct VisualTraceRouteView: View {
    @State private var host = ""
    @StateObject private var model = VisualTraceViewModel()
    @State private var selectedHop: GeoHop?

    private var geoHops: [GeoHop] { model.hops.filter { $0.coordinate != nil } }
    private var polylineCoords: [CLLocationCoordinate2D] { geoHops.compactMap { $0.coordinate } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "map").foregroundStyle(.blue)
                TextField("Hostname or IP", text: $host)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 280)
                    .onSubmit { if !SystemToolInput.cleanHost(host).isEmpty && !model.isRunning { model.start(host: host) } }
                Spacer()
                if !model.hops.isEmpty {
                    ToolActionBar("Visual-Trace",
                                  text: { "Visual trace to \(model.target)\n\nhop\tip\thostname\trtt\tcity\tcountry\torg\n" + model.hops.map { "\($0.hop)\t\($0.ip)\t\($0.hostname)\t\($0.rtt)\t\($0.city)\t\($0.country)\t\($0.org)" }.joined(separator: "\n") },
                                  csv: { "hop,ip,hostname,rtt,city,country,org\n" + model.hops.map { "\($0.hop),\($0.ip),\(csvEscape($0.hostname)),\($0.rtt),\(csvEscape($0.city)),\(csvEscape($0.country)),\(csvEscape($0.org))" }.joined(separator: "\n") })
                }
                if model.isRunning {
                    Button("Stop") { model.stop() }
                        .buttonStyle(.bordered).tint(.red)
                    ProgressView().controlSize(.small)
                    Text("\(model.hops.count) hops...")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Button("Trace Route") { model.start(host: host) }
                        .buttonStyle(.borderedProminent)
                        .disabled(SystemToolInput.cleanHost(host).isEmpty)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(NS.bg0)

            Divider()

            if let errorMessage = model.errorMessage { ToolErrorBanner(message: errorMessage) }

            if let note = VisualTraceViewModel.failureMessage(model.geoFailures) {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(NS.amber)
                    Text(note).font(.caption).foregroundStyle(NS.text1)
                    Spacer()
                }
                .padding(.horizontal, 16).padding(.vertical, 6)
                .background(NS.bg3)
                Divider()
            }

            HSplitView {
                // Map pane
                Group {
                    if #available(macOS 14, *) {
                        TraceMapView(
                            geoHops: geoHops,
                            polylineCoords: polylineCoords,
                            region: model.currentRegion
                        )
                    } else {
                        // macOS 13 fallback
                        List(geoHops) { hop in
                            if let c = hop.coordinate {
                                Text("\(hop.hop). \(hop.city), \(hop.country) (\(String(format: "%.2f", c.latitude)), \(String(format: "%.2f", c.longitude)))")
                                    .font(.caption.monospaced())
                            }
                        }
                    }
                }
                .frame(minWidth: 450)

                // Hop list pane
                VStack(spacing: 0) {
                    HStack {
                        Text("Route Hops").font(.headline)
                        Spacer()
                        if !geoHops.isEmpty {
                            Text("\(geoHops.count)/\(model.hops.count) geolocated")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                    Divider()
                    if model.hops.isEmpty {
                        Spacer()
                        VStack(spacing: 8) {
                            Image(systemName: "map").font(.system(size: 32)).foregroundStyle(.tertiary)
                            Text("Enter a host and tap Trace Route").font(.caption).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        Spacer()
                    } else {
                        List(model.hops, selection: $selectedHop) { hop in
                            hopRow(hop).tag(hop as GeoHop?)
                        }
                    }
                }
                .frame(minWidth: 240, maxWidth: 320)
            }
        }
        .tabNavigationTitle(.visualTrace)
        // Runs when the window closes (tabs now stay alive across switches) — terminate the traceroute
        // process instead of orphaning it
        .onDisappear { model.stop() }
    }

    /// Converts a 2-letter ISO country code to its flag emoji
    /// Works by mapping each letter to its Regional Indicator Symbol (U+1F1E6..U+1F1FF)
    private func flagEmoji(for countryCode: String) -> String {
        let base: UInt32 = 0x1F1E6 - 65  // 'A' is 65, Regional Indicator A is 0x1F1E6
        let code = countryCode.uppercased()
        guard code.count == 2,
              let first  = code.unicodeScalars.first?.value,
              let second = code.unicodeScalars.last?.value,
              first  >= 65 && first  <= 90,
              second >= 65 && second <= 90
        else { return "" }
        let s1 = Unicode.Scalar(base + first)!
        let s2 = Unicode.Scalar(base + second)!
        return String(s1) + String(s2)
    }

    private func hopRow(_ hop: GeoHop) -> some View {
        HStack(spacing: 8) {
            // Hop number badge
            ZStack {
                Circle()
                    .fill(hop.coordinate != nil ? Color.blue : Color.gray.opacity(0.4))
                    .frame(width: 24, height: 24)
                Text("\(hop.hop)")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
            }

            // IP + location info
            VStack(alignment: .leading, spacing: 2) {
                Group {
                    if hop.ip.isEmpty || hop.ip == "*" {
                        Text(hop.ip.isEmpty ? "*" : hop.ip)
                    } else {
                        Text(hop.ip).hostMenu(hop.ip)
                    }
                }
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.primary)
                if !hop.city.isEmpty || !hop.country.isEmpty {
                    HStack(spacing: 4) {
                        let flag = flagEmoji(for: hop.countryCode)
                        if !flag.isEmpty {
                            Text(flag).font(.system(size: 12))
                        }
                        Text([hop.city, hop.country].filter { !$0.isEmpty }.joined(separator: ", "))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                if !hop.org.isEmpty {
                    Text(hop.org)
                        .font(.system(size: 9))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer()

            // RTT with colour coding
            Text(hop.rtt)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(rttColor(hop.rtt))
        }
        .padding(.vertical, 3)
    }

    private func rttColor(_ rtt: String) -> Color {
        guard rtt != "* ms", rtt.contains("ms") else { return Color.secondary }
        let ms = Double(rtt.replacingOccurrences(of: " ms", with: "")) ?? 999
        if ms < 50  { return Color.green }
        if ms < 150 { return Color.orange }
        return Color.red
    }
}
