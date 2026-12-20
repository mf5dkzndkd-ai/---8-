import UIKit
import WebKit

class WebVC: UIViewController, WKScriptMessageHandler, WKNavigationDelegate {
    static weak var shared: WebVC?
    static var pending: String?
    var web: WKWebView!
    var loaded = false

    static func requestRing(_ id: String) {
        if let vc = shared, vc.loaded {
            vc.ring(id)
        } else {
            pending = id
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        WebVC.shared = self
        view.backgroundColor = UIColor.systemBackground
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.add(self, name: "native")
        cfg.mediaTypesRequiringUserActionForPlayback = []
        web = WKWebView(frame: .zero, configuration: cfg)
        web.navigationDelegate = self
        web.isOpaque = false
        web.backgroundColor = UIColor.clear
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(web)
        NSLayoutConstraint.activate([
            web.topAnchor.constraint(equalTo: view.topAnchor),
            web.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])
        if let dir = Bundle.main.url(forResource: "www", withExtension: nil) {
            web.loadFileURL(dir.appendingPathComponent("index.html"), allowingReadAccessTo: dir)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        if let id = WebVC.pending {
            WebVC.pending = nil
            ring(id)
        }
    }

    func ring(_ id: String) {
        web.evaluateJavaScript("window.nativeRing && window.nativeRing('\(id)')", completionHandler: nil)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let s = message.body as? String,
              let data = s.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else { return }
        if type == "sync", let list = obj["alarms"] as? [[String: Any]] {
            Scheduler.store(list)
            Scheduler.reschedule()
        } else if type == "dismiss", let id = obj["id"] as? String {
            Scheduler.dismiss(id)
        }
    }
}
