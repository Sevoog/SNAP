// HTTPProbeView.swift
// SNAP — HTTP/HTTPS Probe
// Created by Sevag Bardakjian
// Copyright © 2025-2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import SwiftUI

struct HTTPHeader: Identifiable, Hashable {
    let id = UUID()
    static func == (lhs: HTTPHeader, rhs: HTTPHeader) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
    let key: String
    let value: String
}

struct HTTPProbeView: View {
    @State private var url = "https://"
    @State private var method = "GET"
    @State private var customHeaders = ""
    @State private var requestBody = ""
    @State private var followRedirects = true
    @State private var statusCode = 0
    @State private var responseHeaders: [HTTPHeader] = []
    @State private var responseBody = ""
    @State private var responseTime = 0.0
    @State private var isRunning = false
    @State private var error = ""
    @State private var redirectChain: [String] = []
    /// Follow Redirects as it was when the request was sent
    @State private var redirectsFollowed = true
    /// The method and URL the shown response came from (the fields may have
    /// been edited since), for the Copy and Export header
    @State private var probedMethod = ""
    @State private var probedURL = ""
    /// The request in flight, so Stop can cancel it
    @State private var currentTask: URLSessionDataTask?
    /// Identifies the current request; Stop and a new Send change it, so an
    /// older request's answer is dropped
    @State private var runID = UUID()

    let methods = ["GET", "POST", "PUT", "DELETE", "HEAD", "OPTIONS", "PATCH"]

    var statusColor: Color {
        switch statusCode {
        case 200...299: return .green
        case 300...399: return .yellow
        case 400...499: return .orange
        case 500...599: return .red
        default:        return .gray
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // URL bar
            HStack(spacing: 8) {
                Picker("", selection: $method) {
                    ForEach(methods, id: \.self) { m in Text(m).tag(m) }
                }
                .frame(width: 90)

                TextField("https://example.com", text: $url)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { if !trimmedURL.isEmpty && !isRunning { probe() } }
                HistoryMenuButton(key: .http) { url = $0 }

                Toggle("Follow Redirects", isOn: $followRedirects)
                    .toggleStyle(.checkbox)
                    .font(.caption)

                if statusCode != 0 {
                    ToolActionBar("HTTP-Probe", text: {
                        var s = "\(probedMethod) \(probedURL)\nStatus: \(statusCode) · \(String(format: "%.0f ms", responseTime * 1000))\n"
                        if !redirectChain.isEmpty { s += "Redirects:\n" + redirectChain.map { "  → \($0)" }.joined(separator: "\n") + "\n" }
                        s += "\nResponse headers:\n" + responseHeaders.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
                        s += "\n\nBody:\n" + responseBody
                        return s
                    })
                }
                if isRunning {
                    ProgressView().controlSize(.small)
                    Button("Stop") { stopProbe() }
                } else {
                    Button("Send") { probe() }
                        .buttonStyle(.borderedProminent)
                        .disabled(trimmedURL.isEmpty)
                        .keyboardShortcut(.return)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(NS.bg0)

            Divider()

            HSplitView {
                // Request config
                VStack(alignment: .leading, spacing: 0) {
                    GroupBox("Request Headers") {
                        TextEditor(text: $customHeaders)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(height: 80)
                    }
                    .padding(10)

                    if Self.methodSendsBody(method) {
                        GroupBox("Request Body") {
                            TextEditor(text: $requestBody)
                                .font(.system(size: 11, design: .monospaced))
                                .frame(height: 80)
                        }
                        .padding([.horizontal, .bottom], 10)
                    }

                    if !redirectChain.isEmpty {
                        GroupBox("Redirect Chain") {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(Array(redirectChain.enumerated()), id: \.offset) { i, url in
                                    // The check marks where the response came from, so
                                    // not when redirects weren't followed
                                    let isFinal = i == redirectChain.count - 1 && redirectsFollowed
                                    HStack {
                                        Image(systemName: isFinal ? "checkmark.circle.fill" : "arrow.turn.down.right")
                                            .foregroundStyle(isFinal ? .green : .blue)
                                            .font(.caption)
                                        Text(url).font(.caption.monospaced()).lineLimit(1)
                                    }
                                }
                            }
                        }
                        .padding([.horizontal, .bottom], 10)
                    }
                    Spacer()
                }
                .frame(minWidth: 240, maxWidth: 300)

                // Response
                VStack(spacing: 0) {
                    // Status bar
                    if statusCode > 0 {
                        HStack(spacing: 12) {
                            Text("\(statusCode)")
                                .font(.title2.bold())
                                .foregroundStyle(statusColor)
                            Text(HTTPURLResponse.localizedString(forStatusCode: statusCode))
                                .foregroundStyle(statusColor)
                            Spacer()
                            Text(String(format: "%.0fms", responseTime * 1000))
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        .background(statusColor.opacity(0.1))
                        Divider()
                    }

                    if !error.isEmpty {
                        HStack {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                            Text(error).foregroundStyle(.red).textSelection(.enabled)
                            Spacer()
                        }
                        .padding(12)
                    }

                    // Response headers
                    if !responseHeaders.isEmpty {
                        GroupBox("Response Headers") {
                            Table(responseHeaders) {
                                TableColumn("Header") { h in
                                    Text(h.key).font(.caption.monospaced()).bold()
                                }.width(min: 150, ideal: 200)
                                TableColumn("Value") { h in
                                    Text(h.value).font(.caption.monospaced()).textSelection(.enabled)
                                }
                            }
                            .frame(height: min(CGFloat(responseHeaders.count * 22 + 30), 200))
                        }
                        .padding(10)
                    }

                    // Response body
                    GroupBox("Response Body") {
                        ScrollView {
                            Text(responseBody.isEmpty ? "No body" : responseBody)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(minHeight: 150)
                    }
                    .padding(10)
                }
            }
        }
        .tabNavigationTitle(.http)
        .consumeHandoff(for: .http) { url = Self.handoffURL($0) }
    }

    /// The URL without surrounding spaces or line breaks.
    private var trimmedURL: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func probe() {
        let v = trimmedURL
        guard !v.isEmpty else { return }
        ToolHistory.shared.add(.http, v)
        statusCode = 0
        responseHeaders = []
        responseBody = ""
        error = ""
        redirectChain = []
        redirectsFollowed = followRedirects
        probedMethod = method
        probedURL = v
        isRunning = true
        let run = UUID()
        runID = run

        guard let reqURL = URL(string: v) else {
            error = "Invalid URL"
            isRunning = false
            return
        }

        var request = URLRequest(url: reqURL)
        request.httpMethod = method
        request.timeoutInterval = 30

        // Parse custom headers
        for line in customHeaders.components(separatedBy: "\n") {
            let parts = line.components(separatedBy: ":").map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count >= 2 {
                request.setValue(parts[1...].joined(separator: ":"), forHTTPHeaderField: parts[0])
            }
        }

        // Only methods that show the Body box send it: a body typed while
        // the method was POST used to go out with GET, HEAD and DELETE too
        if Self.methodSendsBody(method), !requestBody.isEmpty, let bodyData = requestBody.data(using: .utf8) {
            request.httpBody = bodyData
        }

        let start = Date()
        let delegate = HTTPProbeDelegate(chain: { url in
            DispatchQueue.main.async {
                guard self.runID == run else { return }
                self.redirectChain.append(url)
            }
        }, follow: followRedirects, byteLimit: Self.bodyByteLimit) { data, response, err, cutOff in
            DispatchQueue.main.async {
                guard self.runID == run else { return }
                self.responseTime = Date().timeIntervalSince(start)
                if let e = err {
                    self.error = e.localizedDescription
                } else if let httpResp = response as? HTTPURLResponse {
                    self.statusCode = httpResp.statusCode
                    self.responseHeaders = httpResp.allHeaderFields.compactMap { (k, v) in
                        HTTPHeader(key: "\(k)", value: "\(v)")
                    }.sorted { $0.key < $1.key }
                    self.responseBody = Self.bodyPreview(data, cutOff: cutOff)
                }
                self.isRunning = false
                self.currentTask = nil
            }
        }
        let session = URLSession(configuration: Self.probeSessionConfiguration(), delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)
        currentTask = task
        task.resume()
        // Throwaway session: released once this probe's request finishes
        session.finishTasksAndInvalidate()
    }

    /// Cancels the request in flight. Its answer, if one still arrives, is dropped.
    private func stopProbe() {
        runID = UUID()
        currentTask?.cancel()
        currentTask = nil
        isRunning = false
        error = "Stopped."
    }

    /// Only these methods show the Body box, so only they send a body.
    static func methodSendsBody(_ method: String) -> Bool {
        ["POST", "PUT", "PATCH"].contains(method)
    }

    /// A value handed over from elsewhere in SNAP (like "http example.com"
    /// in the command palette) is often a bare host. Without a scheme the
    /// request fails with "unsupported URL", so add https://.
    static func handoffURL(_ value: String) -> String {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !v.isEmpty, !v.contains("://") else { return v }
        return "https://" + v
    }

    /// Only the first 10,000 characters of a body are shown, so the download
    /// stops after this many bytes instead of keeping the whole response in
    /// memory. Enough for 10,000 characters even if each takes 4 bytes.
    static let bodyByteLimit = 40_000
    static let bodyCharacterLimit = 10_000

    /// The body text to show. A body cut off at the byte limit can end partway
    /// through a character; those last bytes are dropped rather than making
    /// the whole body fail to read as UTF-8.
    static func bodyPreview(_ data: Data, cutOff: Bool) -> String {
        var text = String(data: data, encoding: .utf8)
        if text == nil && cutOff {
            for drop in 1...3 where data.count > drop {
                if let t = String(data: data.dropLast(drop), encoding: .utf8) { text = t; break }
            }
        }
        let preview = text ?? String(data: data, encoding: .isoLatin1) ?? ""
        return String(preview.prefix(bodyCharacterLimit))
    }

    /// Every probe goes to the server: no cached responses, and no cookies
    /// sent or kept, so one probe can't change the next one's answer and
    /// HTTP Probe shares nothing with SNAP's other web requests. Cookies
    /// you add yourself in Headers are still sent.
    static func probeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        // The request limit above only counts idle time, so a server that
        // trickles bytes could keep a probe going for ever. This caps the
        // whole request, redirects included.
        config.timeoutIntervalForResource = 60
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        return config
    }
}

class RedirectDelegate: NSObject, URLSessionTaskDelegate {
    let chain: (String) -> Void
    let follow: Bool
    init(chain: @escaping (String) -> Void, follow: Bool) {
        self.chain = chain; self.follow = follow
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        if let url = request.url?.absoluteString { chain(url) }
        completionHandler(follow ? request : nil)
    }
}

/// HTTP Probe's session delegate: follows (or stops at) redirects like
/// RedirectDelegate, and keeps only the first `byteLimit` bytes of the body,
/// cancelling the download once it has them. `done` is called once, with
/// `cutOff` true when the body was longer than the limit.
final class HTTPProbeDelegate: RedirectDelegate, URLSessionDataDelegate {
    let byteLimit: Int
    let done: (Data, URLResponse?, Error?, Bool) -> Void
    // Touched only on the session's serial delegate queue
    private var received = Data()
    private var response: URLResponse?
    private var cutOff = false

    init(chain: @escaping (String) -> Void, follow: Bool, byteLimit: Int,
         done: @escaping (Data, URLResponse?, Error?, Bool) -> Void) {
        self.byteLimit = byteLimit
        self.done = done
        super.init(chain: chain, follow: follow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        self.response = response
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !cutOff else { return }
        let room = byteLimit - received.count
        if data.count < room {
            received.append(data)
        } else {
            received.append(data.prefix(room))
            cutOff = true
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // The cancel above is ours, not a failure
        let err = cutOff ? nil : error
        done(received, response ?? task.response, err, cutOff)
    }
}
