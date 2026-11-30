import AgentWatcherCore
import AppKit

/// The menu bar glyph: an agent (robot head) inside a 270° horseshoe gauge
/// that holds what is left and empties as it is used, like the panel's bars.
/// The open gap sits at 6 o'clock. While there is room it
/// is a template image and follows the menu bar's own color; once a harness
/// drops to the warning threshold it is drawn orange, reddening toward
/// critical. At critical the agent is replaced by a white bang on a solid red
/// disc in the same seat; when the allowance is gone, the bang becomes an X.
/// The horseshoe's empty track is drawn in the menu bar's own foreground
/// color, never in a faded alert color: a 30% red or orange track sinks into
/// a dark or tinted menu bar, and at critical the track is almost all there is.
enum StatusIcon {
  static let size = NSSize(width: 18, height: 18)
  /// Lower-left of the horseshoe. Clockwise 270° over the top ends at 4:30.
  static let arcStart: CGFloat = 225
  static let arcSpan: CGFloat = 270

  static func image(remaining: Double?, alert: RGB?, critical: Bool = false, exhausted: Bool = false) -> NSImage {
    let color: NSColor = alert.map(nsColor) ?? .black
    let image = NSImage(size: size, flipped: false) { rect in
      draw(in: rect, remaining: remaining, color: color, critical: critical || exhausted, exhausted: exhausted)
      return true
    }
    image.isTemplate = alert == nil && !critical && !exhausted
    // Redraw on every use so the neutral track follows the menu bar's
    // current appearance (light, dark, or tinted by the wallpaper).
    image.cacheMode = .never
    return image
  }

  static func draw(in rect: NSRect, remaining: Double?, color: NSColor, critical: Bool, exhausted: Bool) {
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    let xform = NSAffineTransform()
    xform.translateX(by: rect.minX, yBy: rect.minY)
    xform.scaleX(by: rect.width / size.width, yBy: rect.height / size.height)
    xform.concat()

    let base = NSRect(origin: .zero, size: size)
    let lineWidth: CGFloat = 2.2
    let center = NSPoint(x: base.midX, y: base.midY + 0.55)
    let radius: CGFloat = 6.9
    let alerting = critical || exhausted
    let arcColor = alerting ? nsColor(Alert.red) : color

    let track = horseshoe(center: center, radius: radius, fraction: 1)
    track.lineWidth = lineWidth
    track.lineCapStyle = .round
    // In template mode `color` is black and the system tints it; otherwise
    // the image is drawn as is, so pick the menu bar's foreground ourselves.
    let trackColor = color == .black && !alerting ? color : foreground()
    trackColor.withAlphaComponent(0.3).setStroke()
    track.stroke()

    let fillFraction: CGFloat = exhausted ? 0 : CGFloat(min(max(remaining ?? 0, 0), 1))
    if fillFraction > 0 {
      let arc = horseshoe(center: center, radius: radius, fraction: fillFraction)
      arc.lineWidth = lineWidth
      arc.lineCapStyle = .round
      arcColor.setStroke()
      arc.stroke()
    }

    if alerting {
      badge(center: center, color: arcColor)
    }
    if exhausted {
      xMark(center: center, color: .white)
    } else if critical {
      bang(center: center, color: .white)
    } else {
      agent(center: center, scale: 3.7, color: arcColor)
    }
  }

  /// Clockwise horseshoe from 7:30, spanning `fraction` of 270°.
  static func horseshoe(center: NSPoint, radius: CGFloat, fraction: CGFloat) -> NSBezierPath {
    let sweep = arcSpan * min(max(fraction, 0.0001), 1)
    let path = NSBezierPath()
    path.appendArc(
      withCenter: center,
      radius: radius,
      startAngle: arcStart,
      endAngle: arcStart - sweep,
      clockwise: true
    )
    return path
  }

  /// White or black, whichever reads on the menu bar being drawn into.
  static func foreground() -> NSColor {
    NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .white : .black
  }

  /// Solid disc behind the bang or X, so the alert keeps its weight on any
  /// menu bar even when the arc around it is all but empty.
  static func badge(center c: NSPoint, color: NSColor) {
    let r: CGFloat = 4.75
    color.setFill()
    NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r)).fill()
  }

  /// X in the agent's seat when the allowance is gone.
  static func xMark(center c: NSPoint, color: NSColor) {
    let d: CGFloat = 1.9
    let width: CGFloat = 1.6
    color.setStroke()
    for (a, b) in [
      (NSPoint(x: c.x - d, y: c.y + d), NSPoint(x: c.x + d, y: c.y - d)),
      (NSPoint(x: c.x - d, y: c.y - d), NSPoint(x: c.x + d, y: c.y + d)),
    ] {
      let path = NSBezierPath()
      path.move(to: a)
      path.line(to: b)
      path.lineWidth = width
      path.lineCapStyle = .round
      path.stroke()
    }
  }

  /// Exclamation occupying the agent's seat in the middle of the horseshoe.
  static func bang(center c: NSPoint, color: NSColor) {
    color.setFill()
    let stemW: CGFloat = 1.6
    let stemH: CGFloat = 3.6
    let gap: CGFloat = 0.75
    let dotR: CGFloat = 0.85
    let totalH = stemH + gap + dotR * 2
    let top = c.y + totalH / 2
    let stem = NSRect(x: c.x - stemW / 2, y: top - stemH, width: stemW, height: stemH)
    NSBezierPath(roundedRect: stem, xRadius: stemW / 2, yRadius: stemW / 2).fill()
    NSBezierPath(ovalIn: NSRect(
      x: c.x - dotR,
      y: top - stemH - gap - dotR * 2,
      width: dotR * 2,
      height: dotR * 2
    )).fill()
  }

  /// A robot head (rounded face, antenna, two eyes), the same shape as the
  /// app icon's. `s` is the half-width of the shape's unit square.
  static func agent(center c: NSPoint, scale s: CGFloat, color: NSColor) {
    color.setStroke()
    color.setFill()
    let face = NSRect(x: c.x - 0.82 * s, y: c.y - 0.70 * s, width: 1.64 * s, height: 1.25 * s)
    let outline = NSBezierPath(roundedRect: face, xRadius: 0.36 * s, yRadius: 0.36 * s)
    outline.lineWidth = 0.425 * s
    outline.stroke()

    let antenna = NSBezierPath()
    antenna.move(to: NSPoint(x: c.x, y: c.y + 0.55 * s))
    antenna.line(to: NSPoint(x: c.x, y: c.y + 0.88 * s))
    antenna.lineWidth = 0.375 * s
    antenna.lineCapStyle = .round
    antenna.stroke()

    for (x, y, r) in [(0, 0.98, 0.13), (-0.34, -0.08, 0.17), (0.34, -0.08, 0.17)] as [(CGFloat, CGFloat, CGFloat)] {
      NSBezierPath(ovalIn: NSRect(
        x: c.x + (x - r) * s,
        y: c.y + (y - r) * s,
        width: 2 * r * s,
        height: 2 * r * s
      )).fill()
    }
  }

  static func nsColor(_ rgb: RGB) -> NSColor {
    NSColor(srgbRed: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1)
  }
}
