import Foundation
import CoreGraphics
import WebKit

/// 读取题目时模型按题干画的图：模型写 SVG，这里在本机转成图片，和截下来的图一样存、一样显示。
/// 只在没有原图可截（内容是文字）时用。
enum FigureDraw {
    /// 一张图的 SVG 最长这么多字；再长多半是写坏了（重复输出）
    static let maxLength = 60_000

    /// 从模型写的内容里取出一段能用的 SVG：去掉代码块记号，补上 xmlns，
    /// 文字里没转义的 & 和 < 补上转义（拆题时整段输出已经把 &lt; 还原过一次）。写得不成样子时返回 nil
    static func clean(_ raw: String) -> String? {
        guard let start = raw.range(of: "<svg", options: .caseInsensitive),
              let end = raw.range(of: "</svg>", options: [.caseInsensitive, .backwards]),
              start.lowerBound < end.lowerBound else { return nil }
        var svg = String(raw[start.lowerBound..<end.upperBound])
        guard svg.count <= maxLength else { return nil }
        // 不是实体开头的 &
        svg = svg.replacingOccurrences(of: #"&(?!#?[a-zA-Z0-9]{1,8};)"#, with: "&amp;", options: .regularExpression)
        // 后面不是标签名的 <（“x < 3”“a<0”）
        svg = svg.replacingOccurrences(of: #"<(?![a-zA-Z/!?])"#, with: "&lt;", options: .regularExpression)
        if let open = svg.range(of: ">"), !svg[..<open.lowerBound].contains("xmlns=") {
            svg.insert(contentsOf: " xmlns=\"http://www.w3.org/2000/svg\"", at: svg.index(svg.startIndex, offsetBy: 4))
        }
        return svg
    }

    /// 画成 JPEG（白底）。SVG 写坏了、画出来是空白、或者几秒内画不出来，返回 nil
    @MainActor static func render(_ raw: String, side: Int = 1100) async -> Data? {
        guard let svg = clean(raw) else { return nil }
        let renderer = Renderer()
        guard let dataURL = await renderer.run(svg: svg, side: side),
              let comma = dataURL.firstIndex(of: ","),
              let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])),
              let image = ImageUtil.cgImage(from: data), image.width >= 40, image.height >= 40 else { return nil }
        // 什么都没画出来（全白）的不要
        guard let map = InkMap(image), map.ink.contains(true) else { return nil }
        // 模型留的空白有多有少：收到图形本身，四周留一圈白边
        let bounds = map.components(dilatedBy: map.dilation).reduce(CGRect.null) { $0.union($1) }
        let toImage = Double(image.width) / Double(map.width)
        let pad = Double(side) * 0.04
        let rect = CGRect(x: bounds.minX * toImage, y: bounds.minY * toImage,
                          width: bounds.width * toImage, height: bounds.height * toImage)
            .insetBy(dx: -pad, dy: -pad).integral
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let trimmed = (!rect.isNull && rect.width >= 40 && rect.height >= 40 ? image.cropping(to: rect) : nil) ?? image
        return ImageUtil.jpeg(trimmed, quality: 0.9)
    }

    /// 用一个不显示的网页画：SVG 当成图片（<img>）载入，里面的脚本不会执行、外部资源不会加载，再画到 canvas 上取出来
    @MainActor private final class Renderer: NSObject, WKNavigationDelegate {
        private let web: WKWebView
        private var loaded: CheckedContinuation<Bool, Never>?

        override init() {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            web = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 240), configuration: config)
            super.init()
            web.navigationDelegate = self
        }

        func run(svg: String, side: Int) async -> String? {
            let ready = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                loaded = c
                web.loadHTMLString("<!doctype html><html><body></body></html>", baseURL: nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.finishLoad(false) }
            }
            guard ready else { return nil }
            let result = try? await web.callAsyncJavaScript(Self.script, arguments: ["svg": svg, "side": side],
                                                            in: nil, contentWorld: .defaultClient)
            return result as? String
        }

        private func finishLoad(_ ok: Bool) {
            loaded?.resume(returning: ok)
            loaded = nil
        }

        nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor in self.finishLoad(true) }
        }
        nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor in self.finishLoad(false) }
        }
        nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            Task { @MainActor in self.finishLoad(false) }
        }

        private static let script = """
        const doc = new DOMParser().parseFromString(svg, "image/svg+xml");
        const root = doc.documentElement;
        if (!root || root.nodeName.toLowerCase() !== "svg" || doc.querySelector("parsererror")) return null;
        doc.querySelectorAll("script,foreignObject,iframe,image,animate,animateTransform,animateMotion,set").forEach(n => n.remove());
        let w = 0, h = 0;
        const vb = (root.getAttribute("viewBox") || "").trim().split(/[\\s,]+/).map(Number);
        if (vb.length === 4 && vb[2] > 0 && vb[3] > 0) { w = vb[2]; h = vb[3]; }
        else {
          w = parseFloat(root.getAttribute("width")) || 400;
          h = parseFloat(root.getAttribute("height")) || 300;
          root.setAttribute("viewBox", "0 0 " + w + " " + h);
        }
        // 特别扁、特别长的按 4:1 封顶，不然缩出来只剩一条线
        const k = side / Math.max(w, h);
        const W = Math.max(Math.round(w * k), Math.round(side / 4)), H = Math.max(Math.round(h * k), Math.round(side / 4));
        root.setAttribute("width", W);
        root.setAttribute("height", H);
        if (!root.getAttribute("preserveAspectRatio")) root.setAttribute("preserveAspectRatio", "xMidYMid meet");
        const url = "data:image/svg+xml;charset=utf-8," + encodeURIComponent(new XMLSerializer().serializeToString(root));
        const img = new Image();
        const ok = await new Promise(resolve => {
          img.onload = () => resolve(true);
          img.onerror = () => resolve(false);
          setTimeout(() => resolve(false), 5000);
          img.src = url;
        });
        if (!ok) return null;
        const m = Math.round(side * 0.03);
        const canvas = document.createElement("canvas");
        canvas.width = W + 2 * m;
        canvas.height = H + 2 * m;
        const g = canvas.getContext("2d");
        g.fillStyle = "#fff";
        g.fillRect(0, 0, canvas.width, canvas.height);
        g.drawImage(img, m, m, W, H);
        return canvas.toDataURL("image/png");
        """
    }
}
