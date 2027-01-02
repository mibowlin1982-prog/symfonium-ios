import Core
import CoreFoundation
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Portable JSON backup value for UserDefaults preferences (no credentials ever included).
public enum BackupSettingValue: Sendable, Codable, Equatable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case dataBase64(String)

    public init?(any value: Any) {
        if let n = value as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                self = .bool(n.boolValue)
            } else {
                let d = n.doubleValue
                if d.rounded() == d && abs(d) < Double(Int.max / 2) {
                    self = .int(n.intValue)
                } else {
                    self = .double(d)
                }
            }
        } else if let s = value as? String {
            self = .string(s)
        } else if let d = value as? Data {
            self = .dataBase64(d.base64EncodedString())
        } else {
            return nil
        }
    }

    public func apply(to defaults: UserDefaults, forKey key: String) {
        switch self {
        case .bool(let v): defaults.set(v, forKey: key)
        case .int(let v): defaults.set(v, forKey: key)
        case .double(let v): defaults.set(v, forKey: key)
        case .string(let v): defaults.set(v, forKey: key)
        case .dataBase64(let b64):
            if let data = Data(base64Encoded: b64) {
                defaults.set(data, forKey: key)
            }
        }
    }
}

/// JSON document structure exported/imported by `BackupRestoreView`.
/// Passwords and TLS pins are intentionally excluded for security.
public struct OleinBackupPayload: Sendable, Codable {
    public let version: Int
    public let appName: String
    public let exportedAt: Date
    public let servers: [ServerProfile]
    public let settings: [String: BackupSettingValue]

    public init(
        version: Int = 1,
        appName: String = "Olein Player",
        exportedAt: Date = Date(),
        servers: [ServerProfile],
        settings: [String: BackupSettingValue]
    ) {
        self.version = version
        self.appName = appName
        self.exportedAt = exportedAt
        self.servers = servers
        self.settings = settings
    }
}

/// SwiftUI `FileDocument` wrapper for exporting/importing JSON backups.
public struct OleinBackupDocument: FileDocument {
    public static var readableContentTypes: [UTType] { [.json] }
    public var data: Data

    public init(data: Data = Data()) {
        self.data = data
    }

    public init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    public func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// 備份 & 還原 view supporting JSON export (ShareLink + fileExporter) and import (fileImporter).
public struct BackupRestoreView: View {
    @Environment(AppEnvironment.self) private var env

    @State private var exportDocument: OleinBackupDocument?
    @State private var exportFileURL: URL?
    @State private var showExporter = false
    @State private var showImporter = false

    @State private var pendingImport: OleinBackupPayload?
    @State private var showImportConfirm = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var isWorking = false

    public init() {}

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                SettingsLargeTitle("備份 & 還原", subtitle: "匯出與匯入媒體源清單與所有偏好設定")

                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "lock.shield.fill")
                        .font(.title3)
                        .foregroundStyle(SettingsPalette.primaryAccent)
                    Text("基於安全考量，備份檔案不會包含任何伺服器密碼或憑證。還原後請前往「管理媒體源」重新輸入各伺服器密碼。")
                        .font(.footnote)
                        .foregroundStyle(SettingsPalette.primaryText)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    SettingsPalette.softAccentFill,
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous)
                )

                SettingsCardSection("備份資料") {
                    Button {
                        prepareAndOpenExporter()
                    } label: {
                        SettingsNavRowLabel(
                            icon: "square.and.arrow.up",
                            title: "儲存備份檔案 (.json)",
                            subtitle: "目前共 \(env.servers.count) 個媒體源 • \(exportableSettingsCount) 項設定",
                            isFirst: true
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(isWorking)

                    if let shareURL = exportFileURL {
                        ShareLink(item: shareURL) {
                            SettingsNavRowLabel(
                                icon: "paperplane",
                                title: "透過系統分享傳送備份",
                                subtitle: shareURL.lastPathComponent,
                                isLast: true
                            )
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            _ = generateShareFileURL()
                        } label: {
                            SettingsNavRowLabel(
                                icon: "paperplane",
                                title: "產生並分享備份檔案",
                                subtitle: "透過 AirDrop、iCloud Drive 或訊息分享",
                                isLast: true
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                SettingsCardSection("還原資料") {
                    Button {
                        showImporter = true
                    } label: {
                        SettingsNavRowLabel(
                            icon: "square.and.arrow.down",
                            title: "從 JSON 備份檔案還原",
                            subtitle: "匯入前會先顯示內容摘要供確認",
                            isFirst: true,
                            isLast: true
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(isWorking)
                }

                if let statusMessage {
                    Label(statusMessage, systemImage: "checkmark.circle.fill")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 10)
                }

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.red)
                        .padding(.horizontal, 10)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 120)
        }
        .background(SettingsPalette.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await env.reloadServers()
            _ = generateShareFileURL()
        }
        .fileExporter(
            isPresented: $showExporter,
            document: exportDocument,
            contentType: .json,
            defaultFilename: defaultBackupFilename()
        ) { result in
            switch result {
            case .success(let url):
                statusMessage = "已成功匯出備份至 \(url.lastPathComponent)。"
                errorMessage = nil
            case .failure(let error):
                errorMessage = "匯出失敗：\(error.localizedDescription)"
            }
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.json],
            allowsMultipleSelection: false
        ) { result in
            handleImportResult(result)
        }
        .confirmationDialog(
            importDialogTitle,
            isPresented: $showImportConfirm,
            titleVisibility: .visible
        ) {
            Button("合併並還原（保留現有媒體源）") {
                if let payload = pendingImport {
                    Task { await applyImport(payload, replaceExistingServers: false) }
                }
            }
            Button("覆蓋還原（清除現有媒體源）", role: .destructive) {
                if let payload = pendingImport {
                    Task { await applyImport(payload, replaceExistingServers: true) }
                }
            }
            Button("取消", role: .cancel) {
                pendingImport = nil
            }
        } message: {
            Text(importDialogMessage)
        }
    }

    private var exportableSettingsCount: Int {
        SettingsKeys.exportableKeys.filter { UserDefaults.standard.object(forKey: $0) != nil }.count
    }

    private var importDialogTitle: String {
        guard let payload = pendingImport else { return "確認還原" }
        return "找到備份：\(payload.servers.count) 個媒體源、\(payload.settings.count) 項設定"
    }

    private var importDialogMessage: String {
        guard let payload = pendingImport else { return "" }
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return "備份時間：\(formatter.string(from: payload.exportedAt))。還原後請記得重新輸入各媒體源密碼。"
    }

    private func buildBackupData() -> Data? {
        let defaults = UserDefaults.standard
        var settingsMap: [String: BackupSettingValue] = [:]
        for key in SettingsKeys.exportableKeys {
            if let value = defaults.object(forKey: key),
               let encoded = BackupSettingValue(any: value) {
                settingsMap[key] = encoded
            }
        }

        let sanitizedServers = env.servers.map { server -> ServerProfile in
            var copy = server
            copy.updatedAt = server.updatedAt
            return copy
        }

        let payload = OleinBackupPayload(
            servers: sanitizedServers,
            settings: settingsMap
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(payload)
    }

    private func defaultBackupFilename() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return "OleinPlayer-Backup-\(formatter.string(from: Date()))"
    }

    private func prepareAndOpenExporter() {
        guard let data = buildBackupData() else {
            errorMessage = "無法產生備份 JSON。"
            return
        }
        exportDocument = OleinBackupDocument(data: data)
        showExporter = true
    }

    @discardableResult
    private func generateShareFileURL() -> URL? {
        guard let data = buildBackupData() else { return nil }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(defaultBackupFilename()).json")
        do {
            try data.write(to: url, options: [.atomic])
            exportFileURL = url
            return url
        } catch {
            return nil
        }
    }

    private func handleImportResult(_ result: Result<[URL], Error>) {
        errorMessage = nil
        statusMessage = nil
        switch result {
        case .failure(let error):
            errorMessage = "無法開啟檔案：\(error.localizedDescription)"
        case .success(let urls):
            guard let url = urls.first else { return }
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let data = try Data(contentsOf: url)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let payload = try decoder.decode(OleinBackupPayload.self, from: data)
                pendingImport = payload
                showImportConfirm = true
            } catch {
                errorMessage = "備份檔案格式無效：\(error.localizedDescription)"
            }
        }
    }

    private func applyImport(_ payload: OleinBackupPayload, replaceExistingServers: Bool) async {
        isWorking = true
        defer {
            isWorking = false
            pendingImport = nil
        }
        errorMessage = nil

        let defaults = UserDefaults.standard
        for (key, value) in payload.settings where SettingsKeys.exportableKeys.contains(key) {
            value.apply(to: defaults, forKey: key)
        }

        if replaceExistingServers {
            for existing in env.servers {
                await env.deleteServer(id: existing.id)
            }
        }

        var restoredCount = 0
        for server in payload.servers {
            do {
                try await env.saveServer(server, credentials: nil)
                restoredCount += 1
            } catch {
                errorMessage = "部分媒體源還原失敗：\(error.localizedDescription)"
            }
        }

        statusMessage = "已還原 \(restoredCount) 個媒體源與 \(payload.settings.count) 項設定。請確認各伺服器密碼。"
    }
}
