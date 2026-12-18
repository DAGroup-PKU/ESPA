// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
import AppKit
import ApplicationServices
import CryptoKit
import ScreenCaptureKit

enum Refusal: Error { case message(String) }
let allowedApps = ["wechat":"com.tencent.xinWeChat", "zoom":"us.zoom.xos", "tencent_meeting":"com.tencent.meeting"]
func fail(_ message: String) throws -> Never { throw Refusal.message(message) }
func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
}
func label(_ element: AXUIElement, _ name: String) -> String {
    String(((attribute(element,name) as? String) ?? "").prefix(300))
}
func tree(_ root: AXUIElement) -> [[String:Any]] {
    var result: [[String:Any]]=[]
    func visit(_ element: AXUIElement, _ depth: Int) {
        guard depth<=7, result.count<160 else { return }
        let role=label(element,kAXRoleAttribute), subrole=label(element,kAXSubroleAttribute)
        var row: [String:Any] = ["depth":depth,"role":role,"title":label(element,kAXTitleAttribute),"description":label(element,kAXDescriptionAttribute)]
        if subrole == "AXSecureTextField" { row["value"]="[protected]" }
        else { row["value"]=label(element,kAXValueAttribute) }
        result.append(row)
        for child in (attribute(element,kAXChildrenAttribute) as? [AXUIElement]) ?? [] { visit(child,depth+1) }
    }
    visit(root,0)
    return result
}
func digest(_ value: Any) throws -> String {
    SHA256.hash(data: try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys])).map { String(format:"%02x",$0) }.joined()
}
func permissions() -> [String:Bool] { ["accessibility":AXIsProcessTrusted(),"screen_recording":CGPreflightScreenCaptureAccess()] }
func requirePermissions() throws {
    guard AXIsProcessTrusted() else { try fail("Enable Accessibility for DAPA Mac Control in macOS Privacy & Security.") }
    guard CGPreflightScreenCaptureAccess() else { try fail("Enable Screen & System Audio Recording for DAPA Mac Control in macOS Privacy & Security.") }
}
struct Window {
    let app: NSRunningApplication
    let element: AXUIElement
    let id: UInt32
    let bounds: CGRect
    let rows: [[String:Any]]
    func state(_ width:Int,_ height:Int) throws -> [String:Any] {
        ["pid":Int(app.processIdentifier),"window":id,"x":bounds.origin.x,"y":bounds.origin.y,"width":bounds.width,"height":bounds.height,"imageWidth":width,"imageHeight":height,"treeHash":try digest(rows)]
    }
}
@MainActor func window(_ bundle:String) throws -> Window {
    guard let running=NSWorkspace.shared.frontmostApplication, running.bundleIdentifier==bundle else { try fail("The selected app is not foreground. Activate it and observe again.") }
    let application=AXUIElementCreateApplication(running.processIdentifier)
    AXUIElementSetMessagingTimeout(application,2)
    guard let focused=attribute(application,kAXFocusedWindowAttribute), CFGetTypeID(focused)==AXUIElementGetTypeID() else { try fail("No accessible focused window. The user may need to finish login or open the app.") }
    let element=unsafeBitCast(focused,to:AXUIElement.self)
    guard let position=attribute(element,kAXPositionAttribute), let size=attribute(element,kAXSizeAttribute), CFGetTypeID(position)==AXValueGetTypeID(), CFGetTypeID(size)==AXValueGetTypeID() else { try fail("Cannot verify the target window geometry.") }
    var point=CGPoint.zero, dimensions=CGSize.zero
    guard AXValueGetValue(unsafeBitCast(position,to:AXValue.self),.cgPoint,&point), AXValueGetValue(unsafeBitCast(size,to:AXValue.self),.cgSize,&dimensions), dimensions.width>1, dimensions.height>1 else { try fail("Invalid target window geometry.") }
    let bounds=CGRect(origin:point,size:dimensions)
    let listed=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements],kCGNullWindowID) as? [[String:Any]] ?? []
    let matching=listed.filter { row in
        guard (row[kCGWindowOwnerPID as String] as? Int)==Int(running.processIdentifier), (row[kCGWindowLayer as String] as? Int)==0, let b=row[kCGWindowBounds as String] as? [String:Any], let rect=CGRect(dictionaryRepresentation:b as CFDictionary) else { return false }
        return abs(rect.minX-bounds.minX)<1 && abs(rect.minY-bounds.minY)<1 && abs(rect.width-bounds.width)<1 && abs(rect.height-bounds.height)<1
    }
    guard matching.count==1,let number=matching[0][kCGWindowNumber as String] as? UInt32 else { try fail("Cannot uniquely identify the focused visible window.") }
    return Window(app:running,element:element,id:number,bounds:bounds,rows:tree(element))
}
@MainActor func perform(_ input:[String:Any]) async throws -> [String:Any] {
    let operation=input["operation"] as? String ?? ""
    if operation=="status" {
        return ["status":permissions().values.allSatisfy{$0} ? "available" : "permissions_required","permissions":permissions(),"apps":allowedApps.sorted(by:{$0.key<$1.key}).map { key,bundle in ["app":key,"installed":NSWorkspace.shared.urlForApplication(withBundleIdentifier:bundle) != nil] as [String:Any] },"message":"Desktop actions require both permissions and a freshly observed app window."]
    }
    guard let key=input["app"] as? String,let bundle=allowedApps[key] else { try fail("This application is not allowed.") }
    try requirePermissions()
    if operation=="activate" {
        guard let url=NSWorkspace.shared.urlForApplication(withBundleIdentifier:bundle) else { try fail("This app is not installed on the Mac.") }
        let config=NSWorkspace.OpenConfiguration();config.activates=true
        let app=try await NSWorkspace.shared.openApplication(at:url,configuration:config)
        app.activate()
        return ["status":"activated","message":"App activation requested. Observe before acting; no task has been completed."]
    }
    let current=try window(bundle)
    if operation=="observe" {
        let content=try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true)
        guard let target=content.windows.first(where:{$0.windowID==current.id && $0.owningApplication?.processID==current.app.processIdentifier}) else { try fail("The target window changed. Observe again.") }
        let scale=min(1,1280/max(current.bounds.width,current.bounds.height))
        let width=max(1,Int(current.bounds.width*scale)),height=max(1,Int(current.bounds.height*scale))
        let config=SCStreamConfiguration();config.width=width;config.height=height;config.showsCursor=false;config.ignoreShadowsSingleWindow=true
        let captured=try await SCScreenshotManager.captureImage(contentFilter:SCContentFilter(desktopIndependentWindow:target),configuration:config)
        let after=try window(bundle)
        guard try digest(current.state(width,height))==digest(after.state(width,height)) else { try fail("The app changed during observation. Observe again.") }
        guard let data=NSBitmapImageRep(cgImage:captured).representation(using:.jpeg,properties:[.compressionFactor:0.7]),data.count<2_000_000 else { try fail("The window image is too large.") }
        return ["status":"observed","state":try current.state(captured.width,captured.height),"imageWidth":captured.width,"imageHeight":captured.height,"accessibility":current.rows,"image":["mimeType":"image/jpeg","data":data.base64EncodedString()]]
    }
    guard operation=="act",let expected=input["expected"] as? [String:Any],let width=expected["imageWidth"] as? Int,let height=expected["imageHeight"] as? Int,width>0,height>0 else { try fail("A fresh observation is required.") }
    guard try digest(expected)==digest(current.state(width,height)) else { try fail("The window moved, changed, or lost focus. Observe again.") }
    let action=input["action"] as? String ?? ""
    let source=CGEventSource(stateID:.hidSystemState)
    func post(_ event:CGEvent?) throws {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier==current.app.processIdentifier, let event else { try fail("The target app lost focus. Observe again.") }
        event.postToPid(current.app.processIdentifier)
    }
    if action=="click" || action=="scroll" {
        guard let x=input["x"] as? Double,let y=input["y"] as? Double,x.isFinite,y.isFinite,x>=0,y>=0,x<Double(width),y<Double(height) else { try fail("Coordinates are outside the observed image.") }
        let point=CGPoint(x:current.bounds.minX+x/Double(width)*current.bounds.width,y:current.bounds.minY+y/Double(height)*current.bounds.height)
        if action=="click" {
            try post(CGEvent(mouseEventSource:source,mouseType:.leftMouseDown,mouseCursorPosition:point,mouseButton:.left))
            try post(CGEvent(mouseEventSource:source,mouseType:.leftMouseUp,mouseCursorPosition:point,mouseButton:.left))
        } else {
            guard let delta=input["delta"] as? Int,abs(delta)<=600,delta != 0 else { try fail("Invalid scroll distance.") }
            let event=CGEvent(scrollWheelEvent2Source:source,units:.pixel,wheelCount:1,wheel1:Int32(delta),wheel2:0,wheel3:0);event?.location=point
            try post(event)
        }
    } else if action=="type" || action=="key" {
        let appElement=AXUIElementCreateApplication(current.app.processIdentifier)
        guard let focused=attribute(appElement,kAXFocusedUIElementAttribute),CFGetTypeID(focused)==AXUIElementGetTypeID() else { try fail("No verified focused input. Observe and select the intended field first.") }
        let inputElement=unsafeBitCast(focused,to:AXUIElement.self)
        guard label(inputElement,kAXSubroleAttribute) != "AXSecureTextField" else { try fail("Protected input requires the user to take over.") }
        if action=="type" {
            guard let text=input["text"] as? String,!text.isEmpty,text.count<=2000,!text.unicodeScalars.contains(where:{$0.value<32 || $0.value==127}) else { try fail("Invalid typed text.") }
            let chars=Array(text.utf16)
            for down in [true,false] { let event=CGEvent(keyboardEventSource:source,virtualKey:0,keyDown:down);event?.keyboardSetUnicodeString(stringLength:chars.count,unicodeString:chars);try post(event) }
        } else {
            let keys:[String:CGKeyCode]=["enter":36,"escape":53,"tab":48,"backspace":51,"left":123,"right":124,"up":126,"down":125,"select_all":0]
            guard let key=input["key"] as? String,let code=keys[key] else { try fail("This key is not allowed.") }
            for down in [true,false] { let event=CGEvent(keyboardEventSource:source,virtualKey:code,keyDown:down);if key=="select_all" { event?.flags = .maskCommand };try post(event) }
        }
    } else { try fail("This action is not allowed.") }
    return ["status":"performed","message":"One UI action was dispatched. Observe again and verify the requested result; this does not confirm sending or booking."]
}
@main struct DesktopControl {
    @MainActor static func main() async {
        var output:[String:Any]
        do {
            let data=FileHandle.standardInput.readDataToEndOfFile()
            guard data.count<=64000,let input=try JSONSerialization.jsonObject(with:data) as? [String:Any] else { try fail("Invalid input.") }
            output=try await perform(input)
        } catch Refusal.message(let message) { output=["status":"refused","message":message] }
        catch { output=["status":"uncertain","message":"The desktop operation could not be verified. Observe the app before retrying."] }
        if let data=try? JSONSerialization.data(withJSONObject:output,options:[.sortedKeys]) { FileHandle.standardOutput.write(data) }
    }
}
