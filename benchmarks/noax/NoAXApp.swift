import Cocoa

// Minimal no-AX canvas app: one NSWindow, one custom NSView that draws
// shapes as raw pixels. AX tree exposes only the window — no elements,
// no text. Correct click sets the window title (AX-visible) for grading.

struct Shape {
    let id: String
    let kind: String   // circle | rect | tri | star
    let color: NSColor
    let cx: CGFloat, cy: CGFloat
    let size: CGFloat
    func contains(_ p: NSPoint) -> Bool {
        switch kind {
        case "circle", "star":
            let dx = p.x - cx, dy = p.y - cy
            return dx*dx + dy*dy <= size*size
        case "rect":
            return abs(p.x - cx) <= size && abs(p.y - cy) <= size
        case "tri":
            return abs(p.x - cx) <= size*0.9 && p.y > cy - size && p.y < cy + size*0.8
        default: return false
        }
    }
    func path(in rect: NSRect) -> NSBezierPath {
        let p = NSBezierPath()
        switch kind {
        case "circle":
            p.appendArc(withCenter: NSPoint(x: cx, y: cy), radius: size,
                        startAngle: 0, endAngle: .pi * 2)
        case "rect":
            p.appendRect(NSRect(x: cx - size, y: cy - size,
                                width: size*2, height: size*2))
        case "tri":
            let top = NSPoint(x: cx, y: cy - size)
            let bl = NSPoint(x: cx - size*0.9, y: cy + size*0.7)
            let br = NSPoint(x: cx + size*0.9, y: cy + size*0.7)
            p.move(to: top); p.line(to: bl); p.line(to: br); p.close()
        case "star":
            for i in 0..<10 {
                let a = Double(i) * .pi / 5 - .pi/2
                let r = (i % 2 == 0) ? size : size * 0.45
                let pt = NSPoint(x: cx + CGFloat(cos(a)) * CGFloat(r),
                                 y: cy + CGFloat(sin(a)) * CGFloat(r))
                i == 0 ? p.move(to: pt) : p.line(to: pt)
            }
            p.close()
        default: break
        }
        return p
    }
}

final class ShapeView: NSView {
    let shapes: [Shape]
    let target: String
    var result: String?
    init(shapes: [Shape], target: String) {
        self.shapes = shapes; self.target = target
        super.init(frame: NSRect(x: 0, y: 0, width: 900, height: 640))
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }   // top-left origin, matches browser canvas
    override func draw(_ dirty: NSRect) {
        NSColor(calibratedRed: 0.10, green: 0.10, blue: 0.18, alpha: 1).setFill()
        bounds.fill()
        NSColor.white.setStroke()
        for s in shapes {
            s.color.setFill()
            let path = s.path(in: bounds)
            path.lineWidth = 3
            path.fill()
            path.stroke()
        }
        if let result {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.boldSystemFont(ofSize: 56),
                .foregroundColor: NSColor.white,
            ]
            let str = NSAttributedString(string: result, attributes: attrs)
            let sz = str.size()
            str.draw(at: NSPoint(x: (bounds.width - sz.width)/2, y: bounds.height - 90))
        }
    }
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        for s in shapes where s.contains(p) {
            result = (s.id == target) ? "CORRECT" : "WRONG"
            window?.title = "NOAX:\(result!)"
            needsDisplay = true
            return
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)

let target = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "green_square"
let shapes = [
    Shape(id: "red_circle",    kind: "circle", color: NSColor(calibratedRed: 0.90, green: 0.22, blue: 0.27, alpha: 1), cx: 180, cy: 160, size: 55),
    Shape(id: "green_square",  kind: "rect",   color: NSColor(calibratedRed: 0.16, green: 0.62, blue: 0.56, alpha: 1), cx: 430, cy: 160, size: 55),
    Shape(id: "blue_triangle", kind: "tri",    color: NSColor(calibratedRed: 0.26, green: 0.38, blue: 0.93, alpha: 1), cx: 700, cy: 160, size: 70),
    Shape(id: "yellow_star",   kind: "star",   color: NSColor(calibratedRed: 0.96, green: 0.64, blue: 0.38, alpha: 1), cx: 455, cy: 430, size: 60),
]
let win = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 900, height: 640),
                   styleMask: [.titled, .closable, .miniaturizable, .resizable],
                   backing: .buffered, defer: false)
win.title = "NOAX-GROUND"
win.contentView = ShapeView(shapes: shapes, target: target)
win.makeKeyAndOrderFront(nil)
app.activate()
app.run()
