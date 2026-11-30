// Reproducible vector-drawn app icon. Run: swift scripts/generate_icon.swift
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("HapticApp/Assets.xcassets/AppIcon.appiconset")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
var entries: [[String: String]] = []
for (idiom, size, scales) in [("iphone",20,[2,3]),("iphone",29,[2,3]),("iphone",40,[2,3]),("iphone",60,[2,3]),("ipad",20,[1,2]),("ipad",29,[1,2]),("ipad",40,[1,2]),("ipad",76,[1,2]),("ipad",83.5,[2]),("ios-marketing",1024,[1])] as [(String,Double,[Int])] {
    for scale in scales {
        let pixels = Int(size * Double(scale))
        let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.scaleBy(x: CGFloat(pixels)/1024, y: CGFloat(pixels)/1024)
        let colors = [CGColor(red:0.03,green:0.07,blue:0.09,alpha:1), CGColor(red:0.09,green:0.23,blue:0.22,alpha:1)] as CFArray
        let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0,1])!
        ctx.drawLinearGradient(gradient, start: CGPoint(x:0,y:0), end: CGPoint(x:1024,y:1024), options: [])
        ctx.setStrokeColor(CGColor(red:0.53,green:0.96,blue:0.77,alpha:0.16))
        ctx.setLineWidth(4)
        for radius in [330.0, 410.0] { ctx.strokeEllipse(in: CGRect(x:512-radius,y:512-radius,width:2*radius,height:2*radius)) }
        ctx.setStrokeColor(CGColor(red:0.53,green:0.96,blue:0.77,alpha:1))
        ctx.setLineWidth(45); ctx.setLineCap(.round); ctx.setLineJoin(.round)
        let pts: [(Double,Double)] = [(190,512),(320,512),(385,665),(460,300),(545,790),(630,360),(700,512),(834,512)]
        ctx.move(to:CGPoint(x:pts[0].0,y:pts[0].1))
        for p in pts.dropFirst() { ctx.addLine(to:CGPoint(x:p.0,y:p.1)) }
        ctx.strokePath()
        let filename = "icon-\(pixels).png"
        let destination = CGImageDestinationCreateWithURL(folder.appendingPathComponent(filename) as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, ctx.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        entries.append(["idiom":idiom,"size":"\(size == floor(size) ? String(Int(size)) : String(size))x\(size == floor(size) ? String(Int(size)) : String(size))","scale":"\(scale)x","filename":filename])
    }
}
let json: [String:Any] = ["images":entries,"info":["author":"xcode","version":1]]
try JSONSerialization.data(withJSONObject:json, options:[.prettyPrinted,.sortedKeys]).write(to:folder.appendingPathComponent("Contents.json"))
try Data("{\"info\":{\"author\":\"xcode\",\"version\":1}}".utf8).write(to: folder.deletingLastPathComponent().appendingPathComponent("Contents.json"))
