import SwiftUI
import WebKit

struct WebVideoDiscoveryRequest: Identifiable {
    let id = UUID()
    let url: URL
}

struct WebVideoCandidate: Identifiable {
    let url: String
    let refererURL: String
    var status = "확인 중"
    var isAvailable = false

    var id: String { url }

    var kind: String {
        let path = URLComponents(string: url)?.path.lowercased() ?? ""
        if path.hasSuffix(".m3u8") { return "HLS" }
        if path.hasSuffix(".mpd") { return "DASH" }
        return "영상"
    }

    static func normalizedURL(_ rawValue: String) -> String? {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.contains("\r"), !value.contains("\n"),
              let parts = URLComponents(string: value),
              let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(),
              host.contains("."), !host.contains(":"),
              !host.hasSuffix(".local"), !host.hasSuffix(".localhost"),
              host != "localhost", host != "0.0.0.0",
              host.range(of: "^[0-9.]+$", options: .regularExpression) == nil else {
            return nil
        }
        return value
    }
}

@MainActor
private final class WebVideoDiscoveryModel: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    @Published var candidates: [WebVideoCandidate] = []
    @Published var pageTitle: String?
    @Published var statusText = "페이지를 여는 중"

    weak var webView: WKWebView?
    private let ffprobeURL: URL?
    private let ffmpegURL: URL?
    private let probeQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private var seenURLs = Set<String>()

    init(ffprobeURL: URL?, ffmpegURL: URL?) {
        self.ffprobeURL = ffprobeURL
        self.ffmpegURL = ffmpegURL
    }

    func scan() {
        guard let webView else { return }
        candidates.removeAll()
        seenURLs.removeAll()
        statusText = "재생 중인 영상 주소를 찾는 중"
        webView.evaluateJavaScript("window.postMessage('VST_SCAN_MEDIA', '*')") { [weak self] _, error in
            if error != nil { self?.statusText = "페이지에서 영상 정보를 읽지 못했습니다." }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.candidates.isEmpty,
                  self.statusText == "재생 중인 영상 주소를 찾는 중" else { return }
            self.statusText = "영상 주소를 찾지 못했습니다. 재생한 뒤 다시 시도해 주세요."
        }
    }

    func close() {
        probeQueue.cancelAllOperations()
        webView?.stopLoading()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "vstMedia")
        webView = nil
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        candidates.removeAll()
        seenURLs.removeAll()
        statusText = "페이지를 여는 중"
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageTitle = webView.title
        statusText = "페이지의 영상 리소스를 자동으로 찾는 중입니다. 찾지 못하면 재생 후 ‘영상 찾기’를 눌러보세요."
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        statusText = "페이지를 열지 못했습니다: \(error.localizedDescription)"
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let payload = message.body as? [String: Any],
              let rawCandidates = payload["candidates"] as? [[String: Any]],
              let pageURL = payload["pageURL"] as? String,
              let refererURL = WebVideoCandidate.normalizedURL(pageURL)
                ?? webView?.url?.absoluteString else { return }

        for rawCandidate in rawCandidates {
            guard candidates.count < 20,
                  let rawURL = rawCandidate["url"] as? String,
                  let url = WebVideoCandidate.normalizedURL(rawURL),
                  WebVideoResourceHeuristics.isLikelyMediaResource(
                    url: url,
                    contentType: rawCandidate["contentType"] as? String,
                    isMediaElement: rawCandidate["isMediaElement"] as? Bool ?? false
                  ),
                  seenURLs.insert(url).inserted else { continue }
            candidates.append(WebVideoCandidate(url: url, refererURL: refererURL))
            validate(url: url, refererURL: refererURL)
        }
        if !candidates.isEmpty {
            statusText = "발견한 영상 후보 \(candidates.count)개를 확인 중"
        }
    }

    private func validate(url: String, refererURL: String) {
        let ffprobeURL = self.ffprobeURL
        let ffmpegURL = self.ffmpegURL
        probeQueue.addOperation { [weak self] in
            let origin = URLComponents(string: refererURL).flatMap { parts -> String? in
                guard let scheme = parts.scheme, let host = parts.host else { return nil }
                return "\(scheme)://\(host)\(parts.port.map { ":\($0)" } ?? "")"
            }
            var inputOptions = ["-user_agent", "Mozilla/5.0"]
            var headers = "Referer: \(refererURL)\r\n"
            if let origin { headers += "Origin: \(origin)\r\n" }
            inputOptions += ["-headers", headers]

            let valid: Bool
            if let ffprobeURL {
                let result = ProcessRunner.runAndCapture(
                    executableURL: ffprobeURL,
                    arguments: inputOptions + ["-v", "error", "-rw_timeout", "5000000",
                                               "-show_entries", "stream=codec_type", "-of", "csv=p=0", url]
                )
                let kinds = result?.stdout.split(whereSeparator: \.isNewline).map(String.init) ?? []
                valid = result?.terminationStatus == 0 && kinds.contains(where: { ["video", "audio"].contains($0.trimmingCharacters(in: .whitespacesAndNewlines)) })
            } else if let ffmpegURL {
                let result = ProcessRunner.runAndCapture(
                    executableURL: ffmpegURL,
                    arguments: inputOptions + ["-v", "error", "-rw_timeout", "5000000", "-i", url,
                                               "-t", "0.2", "-f", "null", "-"]
                )
                valid = result?.terminationStatus == 0
            } else {
                valid = false
            }

            DispatchQueue.main.async { [weak self] in
                guard let self, let index = self.candidates.firstIndex(where: { $0.url == url }) else { return }
                self.candidates[index].isAvailable = valid
                self.candidates[index].status = valid ? "재생 가능" : "확인 실패"
                if !self.candidates.contains(where: { $0.status == "확인 중" }) {
                    self.statusText = "확인된 영상 \(self.candidates.filter(\.isAvailable).count)개"
                }
            }
        }
    }
}

private struct WebVideoBrowser: NSViewRepresentable {
    let pageURL: URL
    @ObservedObject var model: WebVideoDiscoveryModel

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.add(model, name: "vstMedia")
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.discoveryScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        ))
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = model
        model.webView = webView
        webView.load(URLRequest(url: pageURL))
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) { }

    private static let discoveryScript = """
    (() => {
      if (window.__vstMediaScanner) return;
      window.__vstMediaScanner = true;
      const mediaExtensions = /\\.(m3u8|mpd|mp4|m4v|mov|webm|mkv|avi|flv|3gp|ogv)(?:$|[?#])/i;
      const mediaRoutes = /\\/(m3|hls|dash|manifest|playlist|master|stream)(?:\\/|$)/i;
      const fragmentRoutes = /\\/(segment|segments|chunk|chunks|fragment|fragments|init|part|parts)(?:\\/|$)/i;
      const playlistTypes = new Set([
        'application/vnd.apple.mpegurl', 'application/x-mpegurl',
        'application/mpegurl', 'application/dash+xml'
      ]);
      const seen = new Set();
      const pending = new Map();
      let publishScheduled = false;

      const isLikelyMedia = (url, contentType = '') => {
        const mime = contentType.split(';', 1)[0].trim().toLowerCase();
        const pathname = new URL(url).pathname;
        if (fragmentRoutes.test(pathname)) return false;
        return mediaExtensions.test(url) || mediaRoutes.test(pathname) || playlistTypes.has(mime) ||
          (mime.startsWith('video/') && mime !== 'video/mp2t' && mime !== 'video/iso.segment');
      };

      const publish = () => {
        if (publishScheduled) return;
        publishScheduled = true;
        Promise.resolve().then(() => {
          publishScheduled = false;
          if (!pending.size) return;
          const candidates = [...pending.values()];
          pending.clear();
          window.webkit?.messageHandlers?.vstMedia?.postMessage({candidates, pageURL: location.href});
        });
      };

      const add = (value, contentType = '', isMediaElement = false, force = false) => {
        if (!value) return;
        let url;
        try { url = new URL(value, location.href); } catch (_) { return; }
        if (!['http:', 'https:'].includes(url.protocol)) return;
        if (!isMediaElement && !isLikelyMedia(url.href, contentType)) return;
        if (!force && seen.has(url.href)) return;
        seen.add(url.href);
        pending.set(url.href, {url: url.href, contentType, isMediaElement});
        publish();
      };

      const scanPage = (force = false) => {
        document.querySelectorAll('video, audio, source').forEach(node => {
          add(node.currentSrc, node.type || '', true, force);
          add(node.src, node.type || '', true, force);
          add(node.getAttribute('data-src'), node.type || '', true, force);
        });
        document.querySelectorAll('meta[property="og:video"],meta[property="og:video:url"]').forEach(node => {
          add(node.content, '', true, force);
        });
        performance.getEntriesByType('resource').forEach(entry => {
          const mediaElement = entry.initiatorType === 'video' || entry.initiatorType === 'audio';
          add(entry.name, '', mediaElement, force);
        });
      };

      window.addEventListener('message', event => {
        if (event.data !== 'VST_SCAN_MEDIA') return;
        scanPage(true);
        document.querySelectorAll('iframe').forEach(frame => {
          try { frame.contentWindow?.postMessage('VST_SCAN_MEDIA', '*'); } catch (_) {}
        });
      });

      const originalFetch = window.fetch;
      if (typeof originalFetch === 'function') {
        window.fetch = function(input, ...options) {
          const requestedURL = typeof input === 'string' ? input : input?.url;
          const responsePromise = Reflect.apply(originalFetch, this, [input, ...options]);
          responsePromise.then(response => {
            let contentType = '';
            try { contentType = response.headers.get('content-type') || ''; } catch (_) {}
            add(response.url || requestedURL, contentType);
          }).catch(() => {});
          return responsePromise;
        };
      }

      const xhrURLs = new WeakMap();
      const originalXHROpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function(method, url, ...options) {
        xhrURLs.set(this, String(url));
        return Reflect.apply(originalXHROpen, this, [method, url, ...options]);
      };
      const originalXHRSend = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.send = function(...body) {
        this.addEventListener('loadend', () => {
          if (this.status < 200 || this.status >= 300) return;
          let contentType = '';
          try { contentType = this.getResponseHeader('content-type') || ''; } catch (_) {}
          add(this.responseURL || xhrURLs.get(this), contentType);
        }, {once: true});
        return Reflect.apply(originalXHRSend, this, body);
      };

      if (typeof PerformanceObserver === 'function') {
        try {
          const observer = new PerformanceObserver(list => {
            list.getEntries().forEach(entry => {
              const mediaElement = entry.initiatorType === 'video' || entry.initiatorType === 'audio';
              add(entry.name, '', mediaElement);
            });
          });
          observer.observe({type: 'resource', buffered: true});
        } catch (_) {}
      }

      scanPage();
    })();
    """
}

struct WebVideoDiscoveryView: View {
    let pageURL: URL
    let onDownload: (WebVideoCandidate, String?) -> Bool
    @StateObject private var model: WebVideoDiscoveryModel
    @Environment(\.dismiss) private var dismiss

    init(pageURL: URL, ffprobeURL: URL?, ffmpegURL: URL?, onDownload: @escaping (WebVideoCandidate, String?) -> Bool) {
        self.pageURL = pageURL
        self.onDownload = onDownload
        _model = StateObject(wrappedValue: WebVideoDiscoveryModel(ffprobeURL: ffprobeURL, ffmpegURL: ffmpegURL))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(model.pageTitle ?? pageURL.host ?? "웹페이지")
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                Button("영상 찾기") { model.scan() }
                Button("닫기") { dismiss() }
            }

            WebVideoBrowser(pageURL: pageURL, model: model)
                .frame(minHeight: 350)

            Text(model.statusText)
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(model.candidates) { candidate in
                        HStack(spacing: 8) {
                            Text(candidate.kind)
                                .font(.caption.weight(.semibold))
                                .frame(width: 44, alignment: .leading)
                            Text(candidate.url)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                            Spacer(minLength: 8)
                            Text(candidate.status)
                                .font(.caption)
                                .foregroundStyle(candidate.isAvailable ? .green : .secondary)
                            Button("다운로드") {
                                if onDownload(candidate, model.pageTitle) { dismiss() }
                            }
                            .disabled(!candidate.isAvailable)
                        }
                    }
                }
            }
            .frame(maxHeight: 220)
        }
        .padding(16)
        .frame(minWidth: 820, minHeight: 600)
        .onDisappear { model.close() }
    }
}
