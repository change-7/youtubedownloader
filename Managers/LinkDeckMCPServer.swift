import Foundation
import Combine

/// Jobs belong to this stdio session; keep the connection open until they finish.
final class LinkDeckMCPServer {
    private var initialized = false
    private var ready = false
    private var jobs: [String: DownloadManager] = [:]
    private var pending: Set<String> = []
    private var errors: [String: String] = [:]
    private var canceled: Set<String> = []
    private var observers: [String: AnyCancellable] = [:]
    private var finalizing: Set<String> = []
    private var savedOutputs: [String: URL] = [:]
    private var settled: Set<String> = []
    private var closing = false

    func run() {
        DispatchQueue.global(qos: .userInitiated).async {
            while let line = readLine() {
                DispatchQueue.main.async { self.receive(line) }
            }
            DispatchQueue.main.async {
                self.closing = true
                self.canceled.formUnion(self.jobs.keys.filter { !self.settled.contains($0) })
                for manager in self.jobs.values { manager.cancel() }
                self.exitWhenSettled()
            }
        }
        RunLoop.main.run()
    }

    private func exitWhenSettled() {
        guard closing else { return }
        if pending.isEmpty && finalizing.isEmpty && jobs.keys.allSatisfy({ settled.contains($0) }) {
            exit(0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.exitWhenSettled() }
    }

    private func send(_ object: [String: Any]) {
        do {
            var data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            data.append(10)
            FileHandle.standardOutput.write(data)
        } catch {
            FileHandle.standardError.write(Data("MCP response encoding failed\n".utf8))
        }
    }

    private func receive(_ line: String) {
        guard let data = line.data(using: .utf8),
              let request = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
            return
        }
        let id = request["id"] ?? NSNull()
        func failure(_ code: Int, _ message: String) {
            send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
        }
        guard request["jsonrpc"] as? String == "2.0", let method = request["method"] as? String,
              request["params"] == nil || request["params"] is [String: Any] else {
            failure(-32600, "Invalid request")
            return
        }
        if let requestID = request["id"], !(requestID is String), !(requestID is NSNull) {
            guard let number = requestID as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID() else {
                send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32600, "message": "Invalid request ID"]])
                return
            }
        }
        if request["id"] == nil {
            if method == "notifications/initialized", initialized { ready = true }
            return
        }
        let params = request["params"] as? [String: Any] ?? [:]
        let result: [String: Any]
        switch method {
        case "initialize":
            guard !initialized, let version = params["protocolVersion"] as? String,
                  params["capabilities"] is [String: Any], params["clientInfo"] is [String: Any] else {
                failure(-32602, "Invalid initialize parameters or already initialized")
                return
            }
            let supported = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"]
            initialized = true
            result = ["protocolVersion": supported.contains(version) ? version : "2025-11-25",
                      "capabilities": ["tools": ["listChanged": false]],
                      "serverInfo": ["name": "Video Simple Toolkit", "version": "1.0.0"],
                      "instructions": "Download jobs exist only in this connection. Keep it open and poll get_download_status until completion. Closing it cancels active jobs."]
        case "ping": result = [:]
        case "tools/list":
            guard ready else { failure(-32600, "Initialize the connection first"); return }
            guard params["cursor"] == nil else { failure(-32602, "Invalid cursor; all tools fit in one page"); return }
            result = ["tools": toolDefinitions]
        case "tools/call":
            guard ready else { failure(-32600, "Initialize the connection first"); return }
            guard let name = params["name"] as? String,
                  params["arguments"] == nil || params["arguments"] is [String: Any] else {
                failure(-32602, "Invalid tool call"); return
            }
            guard ["start_download", "get_download_status", "cancel_download"].contains(name) else {
                failure(-32602, "Unknown tool"); return
            }
            result = call(name, arguments: params["arguments"] as? [String: Any] ?? [:])
        default: failure(-32601, "Method not found"); return
        }
        send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private var toolDefinitions: [[String: Any]] {
        func tool(_ name: String, _ description: String, _ properties: [String: Any], _ required: [String], readOnly: Bool, destructive: Bool, idempotent: Bool, openWorld: Bool) -> [String: Any] {
            ["name": name, "description": description,
             "inputSchema": ["type": "object", "properties": properties, "required": required, "additionalProperties": false],
             "annotations": ["readOnlyHint": readOnly, "destructiveHint": destructive, "idempotentHint": idempotent, "openWorldHint": openWorld]]
        }
        let job = ["job_id": ["type": "string", "description": "Job ID returned by start_download in this connection."]]
        return [
            tool("start_download", "Start a YouTube/direct URL download or HLS/RTSP recording using the app's configured tools and saved output folder (Downloads if unset). Returns a job_id immediately. Each job uses its own temporary folder; after validation, saves the result without overwriting existing files. Deletes the job's temporary folder and incomplete files on success, failure or cancellation. Poll status; jobs are canceled and cleaned on disconnect. Maximum 32 jobs per connection and one active job.", [
                "url": ["type": "string", "description": "HTTP, HTTPS, RTSP or RTMP media URL."],
                "preset": ["type": "string", "enum": ["best_quality_mp4", "audio_only_m4a"], "description": "Defaults to best_quality_mp4."]
            ], ["url"], readOnly: false, destructive: false, idempotent: false, openWorld: true),
            tool("get_download_status", "Read a session job's phase, progress (0–1), status, output path and error. Completed means the app's file validation succeeded. Poll until completed, failed or canceled.", job, ["job_id"], readOnly: true, destructive: false, idempotent: true, openWorld: false),
            tool("cancel_download", "Request cancellation of a session job. May remove its incomplete output files. For recordings this requests a graceful stop. Poll status for the final outcome.", job, ["job_id"], readOnly: false, destructive: true, idempotent: true, openWorld: false)
        ]
    }

    private func content(_ value: [String: Any], error: Bool = false) -> [String: Any] {
        let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data()
        return ["content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]], "isError": error]
    }

    private func call(_ name: String, arguments: [String: Any]) -> [String: Any] {
        func failed(_ message: String) -> [String: Any] { content(["error": message], error: true) }
        switch name {
        case "start_download":
            guard Set(arguments.keys).isSubset(of: ["url", "preset"]),
                  let rawURL = arguments["url"] as? String,
                  let url = URL(string: rawURL), ["http", "https", "rtsp", "rtmp", "rtmps"].contains(url.scheme?.lowercased() ?? ""),
                  url.host != nil, url.user == nil, url.password == nil else {
                return failed("Provide a network URL without embedded credentials. Output is saved to the app's configured folder; output_directory is not accepted.")
            }
            let presetName = arguments["preset"] as? String ?? "best_quality_mp4"
            guard arguments["preset"] == nil || arguments["preset"] is String,
                  ["best_quality_mp4", "audio_only_m4a"].contains(presetName),
                  let preset = DownloadPreset(rawValue: presetName) else { return failed("Invalid preset") }
            guard jobs.count < 32 else { return failed("Session job limit reached; reconnect after active jobs finish.") }
            guard jobs.keys.allSatisfy({ settled.contains($0) }) else { return failed("Another download is active") }
            let id = UUID().uuidString.lowercased()
            let manager = DownloadManager()
            jobs[id] = manager
            pending.insert(id)
            let defaults = UserDefaults.standard
            let savedDirectory = defaults.string(forKey: SettingsKeys.defaultOutputDirectory) ?? ""
            let directory = savedDirectory.isEmpty
                ? FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path ?? ""
                : savedDirectory
            guard directory.hasPrefix("/") else {
                pending.remove(id)
                errors[id] = "Configure an absolute download folder in the app first."
                settled.insert(id)
                return content(["job_id": id, "phase": "failed"])
            }
            let destination = URL(fileURLWithPath: directory)
            let workspace = destination.appendingPathComponent(".linkdeck-\(id)", isDirectory: true)
            observers[id] = manager.$phase
                .receive(on: DispatchQueue.main)
                .sink { [weak self, weak manager] phase in
                    guard [.completed, .failed, .canceled].contains(phase), let self, let manager,
                          !manager.isDownloading, !self.pending.contains(id),
                          !self.settled.contains(id), self.finalizing.insert(id).inserted else { return }
                    self.finish(id: id, source: manager.outputFilePath, workspace: workspace, destination: destination, saveResult: phase == .completed && !self.canceled.contains(id))
                }
            let ytDlp = defaults.string(forKey: SettingsKeys.ytDlpPath) ?? "/opt/homebrew/bin/yt-dlp"
            let ffmpeg = defaults.string(forKey: SettingsKeys.ffmpegPath) ?? "/opt/homebrew/bin/ffmpeg"
            DispatchQueue.global(qos: .userInitiated).async {
                let fm = FileManager.default
                var isDirectory: ObjCBool = false
                let validDirectory = fm.fileExists(atPath: directory, isDirectory: &isDirectory) && isDirectory.boolValue && fm.isWritableFile(atPath: directory)
                let validTools = fm.isExecutableFile(atPath: ytDlp) && fm.isExecutableFile(atPath: ffmpeg)
                let probe = URL(fileURLWithPath: ffmpeg).deletingLastPathComponent().appendingPathComponent("ffprobe")
                let probePath = fm.isExecutableFile(atPath: probe.path) ? probe : nil
                var preparationError: String?
                if validDirectory && validTools {
                    do { try fm.createDirectory(at: workspace, withIntermediateDirectories: false) }
                    catch { preparationError = "Cannot create job temporary folder: \(error.localizedDescription)" }
                }
                DispatchQueue.main.async {
                    self.pending.remove(id)
                    if self.canceled.contains(id) {
                        self.finalizing.insert(id)
                        self.finish(id: id, source: nil, workspace: workspace, destination: destination, saveResult: false)
                        return
                    }
                    guard validDirectory && validTools && preparationError == nil else {
                        self.errors[id] = preparationError ?? (validDirectory ? "Install/configure yt-dlp and ffmpeg in the app first." : "Configured output directory does not exist or is not writable. Choose a folder in the app.")
                        self.finalizing.insert(id)
                        self.finish(id: id, source: nil, workspace: workspace, destination: destination, saveResult: false)
                        return
                    }
                    manager.startDownload(url: rawURL, outputDir: workspace,
                        toolPaths: ToolPaths(ytDlpPath: URL(fileURLWithPath: ytDlp), ffmpegPath: URL(fileURLWithPath: ffmpeg), ffprobePath: probePath),
                        options: DownloadOptions(preset: preset, conflictPolicy: .autoRename, filenameTemplate: "%(title)s.%(ext)s", forceDirectStreamCapture: false, hlsAutoReconnectEnabled: true, hlsReconnectFailTimeoutSeconds: 90),
                        initialOutputSnapshot: [])
                    if !manager.isDownloading {
                        self.errors[id] = manager.userMessage ?? "Unable to start download"
                        self.finalizing.insert(id)
                        self.finish(id: id, source: nil, workspace: workspace, destination: destination, saveResult: false)
                    }
                }
            }
            return content(["job_id": id, "phase": "preparing"])
        case "get_download_status", "cancel_download":
            guard Set(arguments.keys) == ["job_id"], let id = arguments["job_id"] as? String, let manager = jobs[id] else { return failed("Unknown job_id or invalid arguments") }
            if name == "cancel_download" {
                if !settled.contains(id) { canceled.insert(id) }
                manager.cancel()
                return content(["job_id": id, "cancel_requested": true])
            }
            let terminal = [.completed, .failed, .canceled].contains(manager.phase) || canceled.contains(id) || errors[id] != nil
            return content(["job_id": id,
                "phase": terminal && !settled.contains(id) ? "verifying" : (errors[id] != nil ? "failed" : (canceled.contains(id) ? "canceled" : (pending.contains(id) ? "preparing" : manager.phase.rawValue))),
                "progress": manager.progress,
                "status": savedOutputs[id].map { "저장됨: \($0.path)" } ?? (finalizing.contains(id) ? "저장 및 임시 파일 정리 중" : manager.statusText),
                "output_path": savedOutputs[id]?.path as Any? ?? NSNull(),
                "error": (errors[id] ?? (manager.phase == .failed ? manager.userMessage : nil)) as Any? ?? NSNull()])
        default: return failed("Unknown tool")
        }
    }

    private func finish(id: String, source: URL?, workspace: URL, destination: URL, saveResult: Bool) {
        DispatchQueue.global(qos: .utility).async {
            var saved: URL?
            var failure: String?
            do {
                if saveResult {
                    guard let source,
                          source.resolvingSymlinksInPath().deletingLastPathComponent() == workspace.resolvingSymlinksInPath() else {
                        throw CocoaError(.fileReadInvalidFileName)
                    }
                    let fm = FileManager.default
                    var suffix = 0
                    while saved == nil {
                        let filename = suffix == 0 ? source.lastPathComponent
                            : "\(source.deletingPathExtension().lastPathComponent) (\(suffix)).\(source.pathExtension)"
                        let target = destination.appendingPathComponent(filename)
                        do {
                            try fm.moveItem(at: source, to: target)
                            saved = target
                        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
                            suffix += 1
                        }
                    }
                }
            } catch {
                failure = "Could not save the result: \(error.localizedDescription)"
            }
            do {
                let fm = FileManager.default
                if fm.fileExists(atPath: workspace.path) { try fm.removeItem(at: workspace) }
            } catch {
                failure = [failure, "Temporary folder cleanup failed at \(workspace.path): \(error.localizedDescription)"].compactMap { $0 }.joined(separator: "; ")
            }
            DispatchQueue.main.async {
                self.savedOutputs[id] = saved
                if let failure { self.errors[id] = failure }
                self.finalizing.remove(id)
                self.settled.insert(id)
                self.observers[id] = nil
            }
        }
    }
}
