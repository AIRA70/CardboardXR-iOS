import Foundation
import UIKit
import SceneKit
import WebKit

/// Something drawn under a floating window's toolbar that you can tap and scroll (a web page).
protocol WindowSurface: AnyObject {
    var node: SCNNode { get }
    /// Size in metres.
    var size: SIMD2<Float> { get }
    /// uv: 0...1, origin top-left.
    func tap(at uv: SIMD2<Float>)
    func scroll(by duv: SIMD2<Float>)
    func tick(now: TimeInterval)
}

/// A floating web browser. The page runs in a real WKWebView kept (covered) behind the XR view;
/// its picture is copied onto a glass slab in the room ~12 times a second, and your pinches, pokes
/// and drags are turned into taps and scrolls on the page.
final class BrowserWindow: NSObject, WindowSurface, WKNavigationDelegate {
    let window: FloatingWindow
    let node = SCNNode()
    private unowned let core: XRCore
    private let webView: WKWebView
    private let pagePoints = CGSize(width: 400, height: 720)    // a phone-shaped page
    private var lastSnap: TimeInterval = 0
    private var snapping = false
    private var pendingScroll = SIMD2<Float>.zero
    private var lastScrollSend: TimeInterval = 0
    private var loadingProgress: Double = 0
    private static var count = 0
    /// Live video picture (iOS leaves videos out of page snapshots, so frames come from the page itself).
    private let videoNode = SCNNode()
    private var videoFrameAt: TimeInterval = 0
    private var lastAudioPos: TimeInterval = 0
    private let decodeQueue = DispatchQueue(label: "cardboardxr.webvideo", qos: .userInitiated)
    private var decoding = false

    var size: SIMD2<Float> {
        let k = 0.0008 * max(0.6, min(1.6, core.settings.hudScale))
        return SIMD2<Float>(Float(pagePoints.width) * k, Float(pagePoints.height) * k)
    }

    init(core: XRCore, url: URL) {
        self.core = core
        BrowserWindow.count += 1
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.websiteDataStore = .default()          // stay signed in between launches
        let ucc = WKUserContentController()
        ucc.addUserScript(WKUserScript(source: BrowserWindow.pageScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        let relay = MessageRelay()
        ucc.add(relay, name: "xrVideo")
        cfg.userContentController = ucc
        webView = WKWebView(frame: CGRect(origin: .zero, size: pagePoints), configuration: cfg)
        webView.customUserAgent = nil
        webView.isOpaque = true
        webView.backgroundColor = .white
        window = FloatingWindow(id: "web\(BrowserWindow.count)", rows: { [] })
        super.init()
        relay.target = self
        webView.navigationDelegate = self
        window.rows = { [weak self] in self?.rows() ?? [] }
        window.surface = self
        window.owner = self
        window.onClose = { [weak self] in
            self?.webView.configuration.userContentController.removeScriptMessageHandler(forName: "xrVideo")
            self?.webView.removeFromSuperview()
        }

        let vp = SCNPlane(width: 0.1, height: 0.1)
        let vm = SCNMaterial()
        vm.lightingModel = .constant
        vm.isDoubleSided = true
        vm.diffuse.contents = UIColor.black
        vp.firstMaterial = vm
        videoNode.geometry = vp
        videoNode.castsShadow = false
        videoNode.isHidden = true
        node.addChildNode(videoNode)

        let plane = SCNPlane(width: CGFloat(size.x), height: CGFloat(size.y))
        plane.cornerRadius = CGFloat(size.x) * 0.03
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = UIColor(white: 0.95, alpha: 1)
        m.isDoubleSided = true
        plane.firstMaterial = m
        node.geometry = plane
        node.castsShadow = false
        node.name = "webSurface"

        // WebKit only keeps a page running and painting while it's in a window, so it lives
        // behind everything else on screen.
        if let host = BrowserWindow.hostWindow() {
            webView.frame = CGRect(x: 0, y: 0, width: pagePoints.width, height: pagePoints.height)
            host.insertSubview(webView, at: 0)
        }
        webView.load(URLRequest(url: url))
    }

    static func hostWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow } ??
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.windows.first
    }

    // MARK: Toolbar

    private func rows() -> [UIRow] {
        let id = window.id
        let host = webView.url?.host?.replacingOccurrences(of: "www.", with: "") ?? "Loading…"
        let title = webView.isLoading ? "⟳ " + host : host
        return [
            [.button("\(id).back", symbol: "chevron.backward") { [weak self] in self?.webView.goBack() },
             .button("\(id).fwd", symbol: "chevron.forward") { [weak self] in self?.webView.goForward() },
             .button("\(id).reload", symbol: "arrow.clockwise") { [weak self] in self?.webView.reload() },
             .label("\(id).host", String(title.prefix(28)), size: 14, width: 170, bold: true),
             .button("\(id).url", symbol: "magnifyingglass") { [weak self] in self?.askAddress() },
             .button("\(id).close", symbol: "xmark") { [weak self] in self?.close() }],
            [.button("\(id).ig", "Instagram") { [weak self] in self?.open("https://www.instagram.com/") },
             .button("\(id).yt", "YouTube") { [weak self] in self?.open("https://m.youtube.com/") },
             .button("\(id).g", "Google") { [weak self] in self?.open("https://www.google.com/") },
             .button("\(id).kb", symbol: "keyboard") { [weak self] in self?.typeIntoPage() }],
        ]
    }

    func open(_ s: String) {
        var text = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let looksLikeURL = !text.contains(" ") && text.contains(".")
        if looksLikeURL {
            if !text.lowercased().hasPrefix("http") { text = "https://" + text }
        } else {
            let q = text.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? text
            text = "https://www.google.com/search?q=" + q
        }
        if let u = URL(string: text) { webView.load(URLRequest(url: u)) }
    }

    private func askAddress() {
        core.textEntry = TextEntry(title: "Website or search", text: webView.url?.absoluteString ?? "", isAddress: true,
                                   onChange: { _ in }, onSubmit: { [weak self] s in self?.open(s) })
    }

    /// Keyboard for whatever text box on the page has focus.
    private func typeIntoPage() {
        webView.evaluateJavaScript("(function(){var e=document.activeElement;if(!e)return '';return e.isContentEditable?e.textContent:(e.value||'');})()") { [weak self] v, _ in
            self?.startTyping(initial: v as? String ?? "")
        }
    }

    private func startTyping(initial: String) {
        core.textEntry = TextEntry(title: "Type on the page", text: initial, isAddress: false,
                                   onChange: { [weak self] s in self?.setFocusedText(s) },
                                   onSubmit: { [weak self] s in self?.setFocusedText(s); self?.submitFocused() })
    }

    private func close() {
        if core.textEntry != nil { core.textEntry = nil }
        core.ui.close(window)
    }

    // MARK: Input

    func tap(at uv: SIMD2<Float>) {
        let x = Double(uv.x) * Double(pagePoints.width), y = Double(uv.y) * Double(pagePoints.height)
        let js = """
        (function(x,y){var e=document.elementFromPoint(x,y);if(!e)return 'none';
        var o={bubbles:true,cancelable:true,composed:true,clientX:x,clientY:y,view:window,pointerType:'touch',isPrimary:true};
        try{e.dispatchEvent(new PointerEvent('pointerdown',o));}catch(_){}
        e.dispatchEvent(new MouseEvent('mousedown',o));
        try{e.dispatchEvent(new PointerEvent('pointerup',o));}catch(_){}
        e.dispatchEvent(new MouseEvent('mouseup',o));
        var ed=e.closest('input,textarea,[contenteditable=""],[contenteditable="true"]');
        if(ed){var t=(ed.type||'').toLowerCase();
          if(['checkbox','radio','button','submit','range','file','reset','image'].indexOf(t)<0){ed.focus();ed.click();return 'edit:'+(ed.isContentEditable?ed.textContent:(ed.value||''));}}
        e.click();return 'ok';})(\(x),\(y))
        """
        webView.evaluateJavaScript(js) { [weak self] r, _ in
            if let s = r as? String, s.hasPrefix("edit:") {
                self?.startTyping(initial: String(s.dropFirst(5)))
            }
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func scroll(by duv: SIMD2<Float>) {
        pendingScroll += duv
    }

    private func flushScroll(now: TimeInterval) {
        guard simd_length(pendingScroll) > 0.0005, now - lastScrollSend > 0.03 else { return }
        lastScrollSend = now
        let dx = Double(pendingScroll.x) * Double(pagePoints.width)
        let dy = Double(pendingScroll.y) * Double(pagePoints.height)
        pendingScroll = .zero
        // Scroll whatever is scrollable under the middle of the page (feeds, carousels) or the page.
        let js = """
        (function(dx,dy){var cx=innerWidth/2,cy=innerHeight/2;var e=document.elementFromPoint(cx,cy);
        while(e&&e!==document.body&&e!==document.documentElement){var s=getComputedStyle(e);
          if((s.overflowY=='auto'||s.overflowY=='scroll')&&e.scrollHeight>e.clientHeight+2&&Math.abs(dy)>=Math.abs(dx)){e.scrollTop+=dy;return 1;}
          if((s.overflowX=='auto'||s.overflowX=='scroll')&&e.scrollWidth>e.clientWidth+2&&Math.abs(dx)>Math.abs(dy)){e.scrollLeft+=dx;return 1;}
          e=e.parentElement;}
        window.scrollBy(dx,dy);return 0;})(\(dx),\(dy))
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    private func setFocusedText(_ s: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: [s]), let arr = String(data: data, encoding: .utf8) else { return }
        let js = """
        (function(v){var e=document.activeElement;if(!e||e===document.body)return;
        if(e.isContentEditable){e.textContent=v;}
        else{var p=e.tagName==='TEXTAREA'?HTMLTextAreaElement.prototype:HTMLInputElement.prototype;
          var d=Object.getOwnPropertyDescriptor(p,'value');if(d&&d.set){d.set.call(e,v);}else{e.value=v;}}
        e.dispatchEvent(new Event('input',{bubbles:true}));})(\(arr)[0])
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    private func submitFocused() {
        let js = """
        (function(){var e=document.activeElement;if(!e)return;
        var o={key:'Enter',code:'Enter',keyCode:13,which:13,bubbles:true,cancelable:true};
        var ok=e.dispatchEvent(new KeyboardEvent('keydown',o));e.dispatchEvent(new KeyboardEvent('keypress',o));e.dispatchEvent(new KeyboardEvent('keyup',o));
        e.dispatchEvent(new Event('change',{bubbles:true}));
        if(ok&&e.form){if(e.form.requestSubmit)e.form.requestSubmit();else e.form.submit();}})()
        """
        webView.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: Picture

    func tick(now: TimeInterval) {
        flushScroll(now: now)
        if now - videoFrameAt > 1.0 { videoNode.isHidden = true }
        // 3D audio: tell the page where this window is relative to your head (≈20×/s).
        if now - lastAudioPos > 0.05 {
            lastAudioPos = now
            let p = core.headTransform.inverse * SIMD4<Float>(node.simdWorldPosition, 1)
            webView.evaluateJavaScript(String(format: "window.__xrSetPos&&__xrSetPos(%.3f,%.3f,%.3f)", p.x, p.y, p.z), completionHandler: nil)
        }
        if let plane = node.geometry as? SCNPlane, abs(Float(plane.width) - size.x) > 0.001 {
            plane.width = CGFloat(size.x)
            plane.height = CGFloat(size.y)
            plane.cornerRadius = CGFloat(size.x) * 0.03
        }
        // More windows open → each one refreshes a bit less often.
        let interval = 0.08 * Double(max(1, core.ui.windows.count - 1))
        guard !snapping, now - lastSnap > interval, !window.panel.node.isHidden else { return }
        snapping = true
        lastSnap = now
        let cfg = WKSnapshotConfiguration()
        cfg.afterScreenUpdates = false
        cfg.snapshotWidth = NSNumber(value: 300)
        webView.takeSnapshot(with: cfg) { [weak self] img, _ in
            guard let self else { return }
            self.snapping = false
            if let img { self.node.geometry?.firstMaterial?.diffuse.contents = img }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { window.markDirty() }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { window.markDirty() }
}

// MARK: - Video frames and 3D audio from the page

extension BrowserWindow {
    fileprivate func received(_ body: Any) {
        guard let m = body as? [String: Any] else { return }
        if m["none"] != nil || m["tainted"] != nil { videoNode.isHidden = true; return }
        guard let dataURL = m["img"] as? String, !decoding,
              let x = (m["x"] as? NSNumber)?.floatValue, let y = (m["y"] as? NSNumber)?.floatValue,
              let w = (m["w"] as? NSNumber)?.floatValue, let h = (m["h"] as? NSNumber)?.floatValue,
              let vw = (m["vw"] as? NSNumber)?.floatValue, let vh = (m["vh"] as? NSNumber)?.floatValue,
              w > 1, h > 1, vw > 0, vh > 0 else { return }
        decoding = true
        decodeQueue.async { [weak self] in
            var img: UIImage?
            if let comma = dataURL.firstIndex(of: ","), let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])) {
                img = UIImage(data: data)?.preparingForDisplay()
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.decoding = false
                guard let img else { return }
                self.showVideo(img, rect: (x, y, w, h), video: (vw, vh))
            }
        }
    }

    private func showVideo(_ img: UIImage, rect: (Float, Float, Float, Float), video: (Float, Float)) {
        let pw = Float(pagePoints.width), ph = Float(pagePoints.height)
        // The picture inside the <video> box (letterboxed, like object-fit: contain).
        var (x, y, w, h) = rect
        let ar = video.0 / video.1
        if w / h > ar { let nw = h * ar; x += (w - nw) / 2; w = nw } else { let nh = w / ar; y += (h - nh) / 2; h = nh }
        // Clip to the visible page.
        let x0 = max(0, x), y0 = max(0, y), x1 = min(pw, x + w), y1 = min(ph, y + h)
        guard x1 - x0 > 4, y1 - y0 > 4 else { videoNode.isHidden = true; return }
        let k = size.x / pw
        let plane = videoNode.geometry as! SCNPlane
        plane.width = CGFloat((x1 - x0) * k)
        plane.height = CGFloat((y1 - y0) * k)
        videoNode.simdPosition = SIMD3<Float>(((x0 + x1) / 2 - pw / 2) * k, (ph / 2 - (y0 + y1) / 2) * k, 0.0015)
        let m = plane.firstMaterial!
        m.diffuse.contents = img
        // Show only the visible part of the frame.
        let su = (x1 - x0) / w, sv = (y1 - y0) / h
        let ou = (x0 - x) / w, ov = (y0 - y) / h
        m.diffuse.contentsTransform = SCNMatrix4Mult(SCNMatrix4MakeScale(su, sv, 1), SCNMatrix4MakeTranslation(ou, ov, 0))
        m.diffuse.wrapS = .clamp
        m.diffuse.wrapT = .clamp
        videoNode.isHidden = false
        videoFrameAt = CACurrentMediaTime()
    }

    /// Runs inside every page: sends the playing video's picture ~20×/s, and routes its sound
    /// through an HRTF panner (binaural 3D audio) placed where this window floats.
    static let pageScript = """
    (function(){
      if (window.__xrInit) return; window.__xrInit = true;
      var pos=[0,0,-1], AC=window.AudioContext||window.webkitAudioContext, ctx=null, panners=[], hooked=new WeakSet();
      function sameOrigin(v){var s=v.currentSrc||v.src||'';return s.indexOf('blob:')===0||s.indexOf(location.origin)===0;}
      function apply(){panners.forEach(function(p){if(p.positionX){p.positionX.value=pos[0];p.positionY.value=pos[1];p.positionZ.value=pos[2];}else{p.setPosition(pos[0],pos[1],pos[2]);}});}
      function hook(v){
        if(hooked.has(v)||!AC||!sameOrigin(v))return;
        try{ if(!ctx){ctx=new AC();} if(ctx.state!=='running'){ctx.resume();return;}
          var src=ctx.createMediaElementSource(v), p=ctx.createPanner();
          p.panningModel='HRTF'; p.distanceModel='inverse'; p.refDistance=1; p.rolloffFactor=0.7;
          src.connect(p); p.connect(ctx.destination); panners.push(p); hooked.add(v); apply();
        }catch(e){ hooked.add(v); }
      }
      window.__xrSetPos=function(x,y,z){pos=[x,y,z];apply();};
      var cv=document.createElement('canvas'), c2=cv.getContext('2d'), lastT=-1, sentNone=false;
      function post(m){try{webkit.messageHandlers.xrVideo.postMessage(m);}catch(e){}}
      setInterval(function(){
        var best=null, ba=0;
        document.querySelectorAll('video').forEach(function(v){ if(!v.paused) hook(v);
          var r=v.getBoundingClientRect(), a=r.width*r.height; if(a>ba&&r.width>40&&r.bottom>0&&r.top<innerHeight){best=v;ba=a;} });
        if(!best||best.readyState<2||!best.videoWidth){ if(!sentNone){post({none:1});sentNone=true;} return; }
        sentNone=false;
        if(best.paused&&best.currentTime===lastT) return; lastT=best.currentTime;
        var r=best.getBoundingClientRect(), w=Math.min(512,best.videoWidth), h=Math.round(w*best.videoHeight/best.videoWidth);
        if(cv.width!==w||cv.height!==h){cv.width=w;cv.height=h;}
        try{ c2.drawImage(best,0,0,w,h);
          post({img:cv.toDataURL('image/jpeg',0.62),x:r.left,y:r.top,w:r.width,h:r.height,vw:best.videoWidth,vh:best.videoHeight});
        }catch(e){ post({tainted:1}); }
      }, 50);
    })();
    """
}

/// Forwards page messages without the web view keeping the browser window alive.
private final class MessageRelay: NSObject, WKScriptMessageHandler {
    weak var target: BrowserWindow?
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.received(message.body)
    }
}

/// What the on-screen keyboard bar is typing into.
struct TextEntry {
    var title: String
    var text: String
    var isAddress: Bool
    var onChange: (String) -> Void
    var onSubmit: (String) -> Void
}
