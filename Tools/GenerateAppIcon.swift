// 在项目根目录运行：swift Tools/GenerateAppIcon.swift，由 design/huan-icon.svg 生成各尺寸图标。
import AppKit
let i=NSImage(contentsOfFile:"design/huan-icon.svg")!
for n in [16,32,64,128,256,512,1024] {
 let r=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:n,pixelsHigh:n,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
 let c=NSGraphicsContext(bitmapImageRep:r)!; NSGraphicsContext.current=c; c.imageInterpolation = .high
 let k=CGFloat(n)/1024, s=NSShadow(); s.shadowColor=NSColor(white:0,alpha:0.28); s.shadowBlurRadius=24*k; s.shadowOffset=NSSize(width:0,height:-10*k); s.set()
 c.cgContext.beginTransparencyLayer(auxiliaryInfo:nil); i.draw(in:NSRect(x:0,y:0,width:n,height:n)); c.cgContext.endTransparencyLayer(); c.flushGraphics()
 try! r.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:"SpatialRelay/Assets.xcassets/AppIcon.appiconset/AppIcon-\(n).png"))
}
