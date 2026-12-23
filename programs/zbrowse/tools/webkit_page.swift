// Draws a page with macOS's own WebKit, offscreen, for comparison with zbrowse: a PNG of the whole
// page, every element's box, and how wide the page scrolls. Page scripts are off and nothing is stored.
// usage: webkit_page URL WIDTH HEIGHT OUT.png OUT.json
import AppKit
import WebKit

let a = CommandLine.arguments
NSApplication.shared.setActivationPolicy(.prohibited)
let c = WKWebViewConfiguration()
c.websiteDataStore = .nonPersistent()
c.defaultWebpagePreferences.allowsContentJavaScript = false
let v = WKWebView(frame: NSRect(x: 0, y: 0, width: Double(a[2])!, height: Double(a[3])!), configuration: c)
// The same light scheme whatever this Mac is set to.
v.appearance = NSAppearance(named: .aqua)
let boxes = """
JSON.stringify([...document.querySelectorAll('body *')].map(e=>{let r=e.getBoundingClientRect();
let p=[];for(let n=e;n&&n!==document.body;n=n.parentElement)p.unshift([...n.parentElement.children].indexOf(n));
return [p.join('/'),r.x,r.y+scrollY,r.width,r.height]}).concat([['scroll',0,0,document.documentElement.scrollWidth,0],['page',0,0,innerWidth,document.documentElement.scrollHeight]]))
"""
class D: NSObject, WKNavigationDelegate {
  func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
      w.evaluateJavaScript(boxes) { r, _ in
        let s = r as! String
        try! s.write(toFile: a[5], atomically: true, encoding: .utf8)
        let all = try! JSONSerialization.jsonObject(with: s.data(using: .utf8)!) as! [[Any]]
        let h = (all.last![4] as! NSNumber).doubleValue
        w.frame = NSRect(x: 0, y: 0, width: Double(a[2])!, height: h)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
          let k = WKSnapshotConfiguration(); k.rect = NSRect(x: 0, y: 0, width: Double(a[2])!, height: h)
          w.takeSnapshot(with: k) { i, _ in
            let b = NSBitmapImageRep(data: i!.tiffRepresentation!)!
            try! b.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: a[4])); exit(0)
          }
        }
      }
    }
  }
}
let d = D(); v.navigationDelegate = d
v.load(URLRequest(url: URL(string: a[1])!))
NSApplication.shared.run()
