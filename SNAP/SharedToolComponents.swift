// SharedToolComponents.swift
// SNAP v1.1 — Reusable Copy + Export buttons for every tool view
// Created by Sevag Bardakjian
// Copyright © 2025-2026 Sevag Bardakjian
// SPDX-License-Identifier: GPL-3.0-only
// Additional attribution term (GPL-3.0 section 7(b)): see NOTICE.md

import SwiftUI
import AppKit

// MARK: - Copy Result Button

struct CopyButton: View {
    let getText: () -> String
    @State private var copied = false

    var body: some View {
        Button {
            let text = getText()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            withAnimation { copied = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                withAnimation { copied = false }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11))
                Text(copied ? "Copied!" : "Copy")
                    .font(.system(size: 11))
            }
            .foregroundStyle(copied ? .green : .secondary)
        }
        .buttonStyle(.bordered)
        .animation(.easeInOut(duration: 0.2), value: copied)
    }
}

// MARK: - Export Button (Save panel for txt/csv/json)

struct ExportButton: View {
    let toolName: String
    let getText:  () -> String
    let getCSV:   (() -> String)?
    let getJSON:  (() -> String)?

    init(toolName: String,
         getText: @escaping () -> String,
         getCSV:  (() -> String)? = nil,
         getJSON: (() -> String)? = nil) {
        self.toolName = toolName
        self.getText  = getText
        self.getCSV   = getCSV
        self.getJSON  = getJSON
    }

    var body: some View {
        Menu {
            Button("Export as Text (.txt)") { save(getText(), ext: "txt") }
            if let csv = getCSV {
                Button("Export as CSV (.csv)")  { save(csv(), ext: "csv") }
            }
            if let json = getJSON {
                Button("Export as JSON (.json)") { save(json(), ext: "json") }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 11))
                Text("Export")
                    .font(.system(size: 11))
            }
        }
        .buttonStyle(.bordered)
    }

    private func save(_ content: String, ext: String) {
        let panel = NSSavePanel()
        panel.title = "Export \(toolName) Results"
        panel.canCreateDirectories = true
        let stamp = DateFormatter().apply {
            $0.dateFormat = "yyyyMMdd_HHmmss"
        }.string(from: Date())
        panel.nameFieldStringValue = "SNAP_\(toolName.replacingOccurrences(of: " ", with: "_"))_\(stamp).\(ext)"
        panel.begin { resp in
            guard resp == .OK, let url = panel.url else { return }
            // A failed write (disk full, no permission) used to be ignored,
            // so the panel closed as if the file had been saved
            if let problem = Self.write(content, to: url) {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "The export couldn't be saved."
                alert.informativeText = problem
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }
    }

    /// Writes `content` to `url`. Returns a message for the user when the
    /// write fails, or nil when the file was saved.
    static func write(_ content: String, to url: URL) -> String? {
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            return nil
        } catch {
            return "SNAP couldn't write \"\(url.lastPathComponent)\". \(error.localizedDescription) Try saving it to another folder."
        }
    }
}

private extension DateFormatter {
    func apply(_ configure: (DateFormatter) -> Void) -> DateFormatter {
        configure(self); return self
    }
}

// MARK: - Tool Toolbar modifier
// Adds Copy + Export to any tool's top toolbar in one line:
//   .toolToolbar(name: "Ping", text: { output })

struct ToolActionBar: View {
    let toolName: String
    let getText:  () -> String
    let getCSV:   (() -> String)?
    let getJSON:  (() -> String)?

    init(_ toolName: String,
         text: @escaping () -> String,
         csv:  (() -> String)? = nil,
         json: (() -> String)? = nil) {
        self.toolName = toolName
        self.getText  = text
        self.getCSV   = csv
        self.getJSON  = json
    }

    var body: some View {
        HStack(spacing: 6) {
            CopyButton(getText: getText)
            ExportButton(toolName: toolName, getText: getText, getCSV: getCSV, getJSON: getJSON)
        }
    }
}

// MARK: - Error banner

/// A one-line problem shown under a tool's controls bar (Ping, Traceroute, Visual Trace).
struct ToolErrorBanner: View {
    let message: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(NS.red)
            Text(message).font(.callout).foregroundStyle(NS.text1)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(NS.red.opacity(0.08))
    }
}

// MARK: - Note card (verdicts, errors, how-to)

/// A headline, a plain-language explanation, optional bullet points, and
/// optional buttons. Used for iPerf3 verdicts and for SNMP's how-to and
/// "why didn't it answer?" cards.
struct ToolNoteCard<Actions: View>: View {
    let icon: String
    let tint: Color
    let headline: String
    let detail: String
    let notes: [String]
    var footnote: String? = nil      // small print under the notes, e.g. the raw error
    let actions: Actions

    init(icon: String, tint: Color, headline: String, detail: String,
         notes: [String] = [], footnote: String? = nil,
         @ViewBuilder actions: () -> Actions) {
        self.icon = icon
        self.tint = tint
        self.headline = headline
        self.detail = detail
        self.notes = notes
        self.footnote = footnote
        self.actions = actions()
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon).foregroundStyle(tint).font(.title3)
            VStack(alignment: .leading, spacing: 6) {
                Text(headline).font(.subheadline.bold()).foregroundStyle(NS.text1)
                Text(detail).font(.callout).foregroundStyle(NS.text2)
                    .fixedSize(horizontal: false, vertical: true)
                ForEach(notes, id: \.self) { note in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\u{2022}").foregroundStyle(NS.text3)
                        Text(note).font(.callout).foregroundStyle(NS.text2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if let footnote {
                    Text(footnote).font(.caption).foregroundStyle(NS.text2)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                actions
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(tint.opacity(0.07))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(tint.opacity(0.25)))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }
}

extension ToolNoteCard where Actions == EmptyView {
    init(icon: String, tint: Color, headline: String, detail: String,
         notes: [String] = [], footnote: String? = nil) {
        self.init(icon: icon, tint: tint, headline: headline, detail: detail,
                  notes: notes, footnote: footnote) { EmptyView() }
    }
}

// MARK: - Chart axis text

/// Axis labels and titles in the theme's secondary text color. Swift Charts
/// draws its default axis text in the system color and doesn't restyle it
/// when the theme switches, so a chart kept the old theme's axis colors
/// (dark on dark, or white on paper) until its data changed. Read it in the
/// view's body so the chart redraws on a theme switch.
enum ChartAxis {
    static var text: Color { NS.text2 }
}


// MARK: - App logo

/// The app icon, for the logo spots in the sidebar, About sheet, menu bar
/// popover, and Quick Tour, so they match the Dock and Finder. `size` is the
/// visible tile: the icon art keeps a transparent margin around its rounded
/// tile (824 of 1024 points on Apple's grid), so the image is drawn larger
/// than the frame and that margin overhangs it instead of shrinking the tile.
struct AppLogo: View {
    let size: CGFloat

    var body: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .interpolation(.high)
            .frame(width: size * 1024 / 824, height: size * 1024 / 824)
            .frame(width: size, height: size)
            .accessibilityLabel("SNAP")
    }
}
