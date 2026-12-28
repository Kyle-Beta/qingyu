import AppKit
import ScreenCaptureKit

@main @MainActor
struct SnipCaptureTests {
  static func main() {
    let app = NSApplication.shared; app.setActivationPolicy(.accessory)
    Task { @MainActor in
      do { try await run(); exit(0) }
      catch { print("FAIL · SnipCapture: \(error)"); exit(1) }
    }
    // The first Vision request may compile its local recognition model.
    DispatchQueue.main.asyncAfter(deadline: .now() + 60) { print("FAIL · screenshot test timeout"); exit(1) }
    app.run(); fatalError("AppKit event loop stopped before tests finished")
  }
  static func run() async throws {
    // Fake 2× display: four distinguishable quadrants. No private screen capture.
    let size = CGSize(width: 800, height: 550)
    let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:1600,pixelsHigh:1100,bitsPerSample:8,samplesPerPixel:4,
      hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
    for row in 0..<1100 { for col in 0..<1600 {
      let p = row*bitmap.bytesPerRow+col*4
      let colors:[UInt8] = row<550 ? (col<800 ? [255,0,0,255]:[0,255,0,255]) : (col<800 ? [0,0,255,255]:[255,255,255,255])
      for i in 0..<4 { bitmap.bitmapData![p+i]=colors[i] }
    }}
    let frame = CGRect(origin:CGPoint(x:40,y:40),size:size)
    let visibleWindow = CGRect(x:90,y:80,width:320,height:180)
    let snapshot = SnipCapture.Snapshot(frame:frame,image:bitmap.cgImage!,windows:[visibleWindow])
    let pixelRect = SnipCapture.Snapshot.pixelRect(CGRect(x:100,y:50,width:300,height:100),points:size,pixels:CGSize(width:1600,height:1100))
    precondition(pixelRect == CGRect(x:200,y:800,width:600,height:200))
    let bottom = snapshot.document(CGRect(x:20,y:20,width:100,height:100))!
    precondition(bottom.size == CGSize(width:200,height:200) && abs(bottom.pixelScale-2)<0.05)
    let blue = NSBitmapImageRep(data:bottom.png()!)!.colorAt(x:100,y:100)!.usingColorSpace(.deviceRGB)!
    precondition(blue.blueComponent > 0.9 && blue.redComponent < 0.1)
    let top = snapshot.document(CGRect(x:20,y:430,width:100,height:100))!
    let red = NSBitmapImageRep(data:top.png()!)!.colorAt(x:100,y:100)!.usingColorSpace(.deviceRGB)!
    precondition(red.redComponent > 0.9 && red.blueComponent < 0.1)
    let bounds = CGRect(origin:.zero,size:size)
    print("PASS · Retina pixel crop orientation and native dimensions")

    // Exercise the actual borderless capture session with synthetic display pixels.
    let folder = FileManager.default.temporaryDirectory
    let controller = SnipCapture(preferPin:false,folder:folder)
    let result = Task { await controller.select([snapshot]) }
    try await Task.sleep(for:.milliseconds(250))
    guard let view = NSApp.windows.filter({ $0.isVisible }).compactMap({$0.contentView as? SnipView}).first,let window=view.window else { fatalError("Capture overlay not opened") }
    precondition(window.isVisible && !window.styleMask.contains(.titled))
    func event(_ type:NSEvent.EventType,_ p:CGPoint,_ click:Int=1, modifiers:NSEvent.ModifierFlags=[])->NSEvent {
      NSEvent.mouseEvent(with:type,location:view.convert(p,to:nil),modifierFlags:modifiers,timestamp:0,
        windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:click,pressure:1)!
    }
    func drag(_ a:CGPoint,_ b:CGPoint, modifiers:NSEvent.ModifierFlags=[]) {
      view.mouseDown(with:event(.leftMouseDown,a,modifiers:modifiers));view.mouseDragged(with:event(.leftMouseDragged,b,modifiers:modifiers));view.mouseUp(with:event(.leftMouseUp,b,modifiers:modifiers))
    }
    view.mouseDown(with:event(.leftMouseDown,.init(x:150,y:100)));view.mouseUp(with:event(.leftMouseUp,.init(x:150,y:100)))
    precondition(view.selection == visibleWindow,"Click must select detected window")
    view.resetSelection()
    drag(.init(x:430,y:340),.init(x:100,y:100))
    precondition(view.selection == CGRect(x:100,y:100,width:330,height:240));precondition(view.document?.size == CGSize(width:660,height:480))
    drag(.init(x:200,y:200),.init(x:220,y:220))
    precondition(view.selection == CGRect(x:120,y:120,width:330,height:240),"Move selection")
    drag(.init(x:450,y:360),.init(x:470,y:380))
    precondition(view.selection == CGRect(x:120,y:120,width:350,height:260),"Resize selection")
    func findButton(_ name:String, in root:NSView)->NSButton? {
      if let b=root as? NSButton,b.toolTip==name { return b }
      for child in root.subviews { if let b=findButton(name,in:child) {return b} }
      return nil
    }
    let ocrTitle = "识别文字 ⇧⌘O"
    let toolbar = findButton(ocrTitle,in:view)!.superview!
    for region in [CGRect(x:1,y:1,width:120,height:110),CGRect(x:720,y:490,width:80,height:60),bounds] {
      let tool = SnipView.toolbarFrame(selection:region,in:bounds,size:toolbar.frame.size)
      precondition(bounds.contains(tool),"Toolbar off screen: \(tool)")
    }
    for button in toolbar.subviews.compactMap({ $0 as? NSButton }) {
      precondition(toolbar.bounds.contains(button.frame))
    }
    precondition(findButton("上岛 / OCR",in:view) != nil)
    print("PASS · OCR and shelf remain separate actions and the full toolbar fits at screen edges")
    for tool in ["矩形","椭圆","箭头","画笔","荧光笔","马赛克"] {
      findButton(tool,in:view)!.performClick(nil)
      drag(.init(x:150,y:160),.init(x:260,y:250),modifiers:[.option])
    }
    precondition(view.document?.marks.count == 6)
    findButton("撤销 ⌘Z",in:view)!.performClick(nil)
    precondition(view.document?.marks.count == 5)
    if let option = CommandLine.arguments.firstIndex(of: "--preview"), CommandLine.arguments.count > option+1 {
      view.layoutSubtreeIfNeeded(); view.displayIfNeeded()
      let rep=view.bitmapImageRepForCachingDisplay(in:view.bounds)!
      view.cacheDisplay(in:view.bounds,to:rep)
      try rep.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:CommandLine.arguments[option+1]))
    }
    findButton("文字",in:view)!.performClick(nil)
    view.mouseDown(with:event(.leftMouseDown,.init(x:200,y:300)))
    let field=view.subviews.compactMap{$0 as? NSTextField}.first!
    guard let editor=field.currentEditor() as? NSTextView else {fatalError("Text field did not obtain a native field editor")}
    precondition(window.firstResponder === editor)
    // Native AppKit key events, unlike directly assigning field.stringValue, verify the actual text entry route.
    for (char,code) in [("I",UInt16(34)),("s",UInt16(1)),("l",UInt16(37)),("e",UInt16(14)),("t",UInt16(17)),(" ",UInt16(49))] {
      let key=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,
        context:nil,characters:char,charactersIgnoringModifiers:char,isARepeat:false,keyCode:code)!
      precondition(!view.handleKey(key));window.sendEvent(key)
    }
    precondition(editor.string=="Islet ")
    editor.setMarkedText("zhong",selectedRange:NSRange(location:5,length:0),replacementRange:NSRange(location:NSNotFound,length:0))
    precondition(editor.hasMarkedText())
    func ocrShortcut(in window:NSWindow) -> NSEvent {
      NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[.command,.shift],timestamp:0,
        windowNumber:window.windowNumber,context:nil,characters:"O",charactersIgnoringModifiers:"O",isARepeat:false,keyCode:31)!
    }
    precondition(!view.handleKey(ocrShortcut(in:window)) && editor.hasMarkedText(), "OCR must leave active IME input alone")
    let esc=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,
      context:nil,characters:"\u{1b}",charactersIgnoringModifiers:"\u{1b}",isARepeat:false,keyCode:53)!
    precondition(!view.handleKey(esc),"Esc must be owned by an active IME")
    editor.insertText("中文测试",replacementRange:NSRange(location:NSNotFound,length:0))
    precondition(editor.string=="Islet 中文测试" && !editor.hasMarkedText())
    let enter=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,
      context:nil,characters:"\r",charactersIgnoringModifiers:"\r",isARepeat:false,keyCode:36)!
    precondition(!view.handleKey(enter));window.sendEvent(enter)
    precondition(view.document?.marks.last?.text == "Islet 中文测试", "Return did not commit annotation")
    print("PASS · native keyboard typing, IME marked-text Escape and Chinese commit, Return in field editor")
    // Lose focus to the selection tool and empty background, then grab the old text.
    let textMark=view.document!.marks.last!
    let sel=view.selection!
    func screenPoint(_ p:CGPoint)->CGPoint { CGPoint(x:sel.minX+p.x/2,y:sel.minY+p.y/2) }
    func center(_ b:CGRect)->CGPoint { CGPoint(x:b.midX,y:b.midY) }
    findButton("选择/移动标记或选区",in:view)!.performClick(nil)
    let blank=CGPoint(x:440,y:355)
    view.mouseDown(with:event(.leftMouseDown,blank));view.mouseUp(with:event(.leftMouseUp,blank))
    precondition(view.selectedMarkID==nil)
    let textPoint=screenPoint(center(view.document!.markBounds(textMark)))
    let movedPoint=CGPoint(x:textPoint.x+25,y:textPoint.y-20)
    drag(textPoint,movedPoint)
    guard let moved=view.document?.mark(id:textMark.id) else { fatalError("Lost text annotation") }
    precondition(moved.id==textMark.id && moved.text==textMark.text && view.selectedMarkID==textMark.id)
    precondition(moved.points[0] == CGPoint(x:textMark.points[0].x+50,y:textMark.points[0].y-40),"Retina drag must transform pixel coordinates correctly")
    for (flags,step) in [([ ] as NSEvent.ModifierFlags,CGFloat(1)),([.shift] as NSEvent.ModifierFlags,CGFloat(10))] {
      let right=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:0,windowNumber:window.windowNumber,
        context:nil,characters:"\u{f703}",charactersIgnoringModifiers:"\u{f703}",isARepeat:false,keyCode:124)!
      precondition(view.handleKey(right));precondition(view.document!.mark(id:textMark.id)!.points==moved.points.map{CGPoint(x:$0.x+step,y:$0.y)})
      findButton("撤销 ⌘Z",in:view)!.performClick(nil);precondition(view.document!.mark(id:textMark.id)!.points==moved.points)
    }
    print("PASS · selected annotation arrow-key movement in exact pixels, Shift x10, undo")
    let exportedWhileSelected=view.document!.png()!
    // Clicking blank space deselects without ending capture; Escape exits.
    view.mouseDown(with:event(.leftMouseDown,blank));view.mouseUp(with:event(.leftMouseUp,blank))
    precondition(view.selectedMarkID==nil && view.document!.png() == exportedWhileSelected,"Selection UI must not be exported")
    // Move the same mark again, then undo the movement rather than deleting the mark.
    drag(movedPoint,CGPoint(x:movedPoint.x-15,y:movedPoint.y+5))
    precondition(view.document!.mark(id:textMark.id)!.points != moved.points)
    findButton("撤销 ⌘Z",in:view)!.performClick(nil)
    precondition(view.document!.mark(id:textMark.id)!.points==moved.points)
    let del=NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,
      context:nil,characters:"\u{7f}",charactersIgnoringModifiers:"\u{7f}",isARepeat:false,keyCode:51)!
    precondition(view.handleKey(del) && view.document!.mark(id:textMark.id)==nil)
    findButton("撤销 ⌘Z",in:view)!.performClick(nil)
    precondition(view.document!.marks.last?.id == textMark.id && view.document!.mark(id:textMark.id)!.points == moved.points)
    print("PASS · refocus after deselect, move existing text twice, Retina displacement, undo movement and delete, selection chrome excluded")
    // Destination commits pending inline text as well as drawn marks.
    findButton("完成 Enter",in:view)!.performClick(nil)
    guard let done=await result.value else {fatalError("Missing completion")}
    if case .shelf=done.destination {} else { fatalError("Wrong default destination") }
    precondition(controller.redactions.savedBoxes.count == 1, "Only the pen exclusion remains after undoing mosaic")
    precondition(view.document?.marks.last?.tool == .text && view.document?.marks.last?.text == "Islet 中文测试", "Inline text was not committed")
    let exported=NSBitmapImageRep(data:done.data)!
    precondition(exported.pixelsWide==700 && exported.pixelsHigh==520)
    precondition(done.data != snapshot.document(CGRect(x:120,y:120,width:350,height:260))!.png()!)
    precondition(!window.isVisible)
    print("PASS · real overlay window, window selection, reverse drag, move/resize, six drawing tools, inline text, undo, default OCR destination and closed overlay")
    // Each shape must remain editable after drawing, deselecting and changing tool.
    let textBoard = NSPasteboard.withUniqueName()
    defer { textBoard.releaseGlobally() }
    let editController=SnipCapture(preferPin:false,folder:folder,board:textBoard)
    let editSession=Task { await editController.select([snapshot]) }
    try await Task.sleep(for:.milliseconds(120))
    let ev=NSApp.windows.filter{$0.isVisible}.compactMap{$0.contentView as? SnipView}.first!
    let ew=ev.window!
    func ee(_ kind:NSEvent.EventType,_ p:CGPoint)->NSEvent {
      NSEvent.mouseEvent(with:kind,location:ev.convert(p,to:nil),modifierFlags:[],timestamp:0,windowNumber:ew.windowNumber,
        context:nil,eventNumber:4,clickCount:1,pressure:1)!
    }
    func resultKey(_ code:UInt16, _ characters:String, _ flags:NSEvent.ModifierFlags = []) -> NSEvent {
      NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:flags,timestamp:0,
        windowNumber:ew.windowNumber,context:nil,characters:characters,charactersIgnoringModifiers:characters,
        isARepeat:false,keyCode:code)!
    }
    func checkDraft() {
      // Observe the actions without opening a save panel or committing the test session.
      let finish = ev.onFinish, save = ev.onSave
      defer { ev.onFinish = finish; ev.onSave = save }
      var submitted = false
      ev.onFinish = { _ in submitted = true }
      ev.onSave = { submitted = true }
      let current = ev.document?.marks.map(\.points)
      for key in [resultKey(8, "c", .command), resultKey(1, "s", .command), resultKey(36, "\r"),
                  resultKey(76, "\r"), ocrShortcut(in: ew), resultKey(6, "z", .command)] {
        precondition(ev.handleKey(key))
      }
      for title in ["贴图", "上岛 / OCR", "保存", "复制 ⌘C", "完成 Enter"] {
        findButton(title, in: ev)!.performClick(nil)
      }
      if ev.selectedMarkID != nil {
        precondition(ev.handleKey(resultKey(124, "")))
        precondition(ev.handleKey(resultKey(51, "")))
      }
      precondition(!submitted && CaptureOCRView.current(in: ev) == nil && ev.document?.marks.map(\.points) == current,
                   "Unfinished edits cannot export an older crop or change the committed marks")
    }
    func edrag(_ a:CGPoint,_ b:CGPoint, checkPending: Bool = false) {
      ev.mouseDown(with:ee(.leftMouseDown,a));ev.mouseDragged(with:ee(.leftMouseDragged,b))
      if checkPending { checkDraft() }
      ev.mouseUp(with:ee(.leftMouseUp,b))
    }
    for (name,hit) in [("矩形",CGPoint(x:180,y:170)),("椭圆",CGPoint(x:220,y:170)),("箭头",CGPoint(x:220,y:205)),
                       ("画笔",CGPoint(x:220,y:205)),("荧光笔",CGPoint(x:220,y:205)),("马赛克",CGPoint(x:220,y:205))] {
      ev.resetSelection();edrag(CGPoint(x:100,y:100),CGPoint(x:500,y:420))
      findButton(name,in:ev)!.performClick(nil)
      edrag(CGPoint(x:180,y:170),CGPoint(x:260,y:240),checkPending:name == "马赛克")
      let originalMark=ev.document!.marks[0]
      findButton("选择/移动标记或选区",in:ev)!.performClick(nil)
      precondition(ev.selectedMarkID==nil)
      let oldPNG=ev.document!.png()!
      edrag(hit,CGPoint(x:hit.x+12,y:hit.y+8),checkPending:name == "马赛克")
      let moved=ev.document!.marks[0]
      precondition(moved.id==originalMark.id && ev.selectedMarkID==originalMark.id && ev.document!.marks.count==1,"Failed to reselect \(name)")
      precondition(moved.points==originalMark.points.map{CGPoint(x:$0.x+24,y:$0.y+16)},"Incorrect displacement for \(name)")
      precondition(ev.document!.png() != oldPNG || name=="马赛克","Moved mark not rendered")
      findButton("撤销 ⌘Z",in:ev)!.performClick(nil)
      precondition(ev.document!.marks[0].points==originalMark.points,"Undo removed or failed to restore \(name)")
      findButton("画笔",in:ev)!.performClick(nil) // switch to a different tool, then regrab the original mark
      edrag(hit,CGPoint(x:hit.x+12,y:hit.y+8))
      precondition(ev.document!.marks.count==1 && ev.document!.marks[0].points==moved.points,"Failed after changing drawing tool: \(name)")
      print("PASS · native refocus, move and undo \(name)")
    }
    print("PASS · classic screenshot blocks export, undo and OCR until a mosaic drag or move is committed")
    // Use just the white quadrant. All text comes from the editor, so reading
    // the unannotated crop instead of the rendered selection cannot pass.
    ev.resetSelection()
    edrag(CGPoint(x:420,y:20),CGPoint(x:780,y:260))
    let crop = ev.document!, region = ev.selection!
    for (label,y) in [("PUBLIC NOTICE",CGFloat(420)),("PRIVATE BALANCE",CGFloat(270)),("PRIVATE ACCOUNT",CGFloat(120))] {
      crop.append(.init(tool:.text,points:[CGPoint(x:40,y:y)],color:.black,text:label))
    }
    // Thin strokes leave the words readable. Exclude each intersecting line.
    findButton("马赛克",in:ev)!.performClick(nil)
    edrag(CGPoint(x:464,y:125),CGPoint(x:466,y:160))
    findButton("画笔",in:ev)!.performClick(nil)
    edrag(CGPoint(x:465,y:50),CGPoint(x:465,y:85))
    precondition(crop.marks.suffix(2).map(\.tool) == [.mosaic,.pen])
    let oldClipboard = textBoard.changeCount
    findButton(ocrTitle,in:ev)!.performClick(nil)
    guard let ocr = CaptureOCRView.current(in:ev) else { fatalError("Missing OCR results") }
    while ocr.isReading { try await Task.sleep(for:.milliseconds(25)) }
    precondition(ocr.recognizedText.lowercased() == "public notice", "OCR must exclude both pen and mosaic lines")
    guard let ocrEditor = ew.firstResponder as? NSTextView, ocrEditor.isEditable else {
      fatalError("The OCR result must focus its editable text view")
    }
    let original = ocr.recognizedText
    ocrEditor.setSelectedRange(NSRange(location:original.utf16.count,length:0))
    let newline = resultKey(36,"\r")
    precondition(!ev.handleKey(newline), "Return must reach the editor without submitting the crop")
    ew.sendEvent(newline)
    precondition(ocr.recognizedText == original + "\n" && ew.isVisible)
    let resultEscape = resultKey(53,"\u{1b}")
    let atCursor = NSRange(location:NSNotFound,length:0)
    ocrEditor.setMarkedText("zhong",selectedRange:NSRange(location:5,length:0),replacementRange:atCursor)
    precondition(ocrEditor.hasMarkedText() && !ev.handleKey(resultEscape))
    precondition(CaptureOCRView.current(in:ev) === ocr && ocrEditor.hasMarkedText())
    ocrEditor.insertText("中文修订",replacementRange:atCursor)
    precondition(ocr.recognizedText == original + "\n中文修订" && !ocrEditor.hasMarkedText())
    precondition(textBoard.changeCount == oldClipboard, "Editing OCR text must not copy automatically")
    let copyKey = resultKey(8,"c",.command)
    ocrEditor.setSelectedRange((ocr.recognizedText as NSString).range(of:"中文"))
    precondition(ev.handleKey(copyKey) && textBoard.string(forType:.string) == "中文")
    precondition(textBoard.types?.contains(.init("org.nspasteboard.TransientType")) == true)
    ocrEditor.setSelectedRange(NSRange(location:ocr.recognizedText.utf16.count,length:0))
    precondition(ev.handleKey(copyKey) && textBoard.string(forType:.string) == ocr.recognizedText)
    precondition(textBoard.types?.contains(.init("org.nspasteboard.TransientType")) == true)
    precondition(textBoard.data(forType:.png) == nil && ew.isVisible)
    ocr.dismiss()
    precondition(CaptureOCRView.current(in:ev) == nil)
    precondition(ocr.recognizedText.isEmpty && ev.document === crop && ev.selection == region && ew.firstResponder === ev)
    findButton("撤销 ⌘Z",in:ev)!.performClick(nil)
    precondition(crop.marks.count == 4)
    let ocrKey = ocrShortcut(in:ew)
    precondition(ev.handleKey(ocrKey) && CaptureOCRView.current(in:ev) != nil)
    ev.resetSelection()
    precondition(CaptureOCRView.current(in:ev) == nil && ev.document == nil)
    edrag(CGPoint(x:420,y:20),CGPoint(x:780,y:260))
    precondition(ev.handleKey(ocrKey) && CaptureOCRView.current(in:ev) != nil)
    precondition(ev.handleKey(resultEscape))
    let edited=await editSession.value;precondition(edited==nil)
    precondition(CaptureOCRView.current(in:ev) == nil && !ew.isVisible)
    print("PASS · classic OCR filters annotations, edits multiline text with IME, copies selection or full text and restores editing")
    let cancelController=SnipCapture(preferPin:true,folder:folder)
    let cancelled=Task { await cancelController.select([snapshot]) }
    try await Task.sleep(for:.milliseconds(100))
    guard let cancelWindow = NSApp.windows.first(where: { $0.isVisible && $0.contentView is SnipView }) else {
      fatalError("missing screenshot window")
    }
    let beforeSelectionEscape = NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,
      windowNumber:cancelWindow.windowNumber,context:nil,characters:"\u{1b}",charactersIgnoringModifiers:"\u{1b}",
      isARepeat:false,keyCode:53)!
    cancelWindow.sendEvent(beforeSelectionEscape)
    let value=await cancelled.value;precondition(value==nil)
    print("PASS · window-level Escape before selection cleans overlay and produces no image")

    // Actual classic session with two synthetic display snapshots; the other
    // overlay must be ordered out even before either region is selected.
    let other = SnipCapture.Snapshot(frame: frame.offsetBy(dx: frame.width + 20, dy: 0),
      image: bitmap.cgImage!, windows: [visibleWindow])
    let dual = SnipCapture(preferPin: false, folder: folder)
    let dualResult = Task { await dual.select([snapshot, other]) }
    try await Task.sleep(for: .milliseconds(150))
    let shown = NSApp.windows.filter { $0.isVisible && $0.contentView is SnipView }
    precondition(shown.count == 1, "Only one display overlay should be ordered in")
    if let active = shown.first?.contentView as? SnipView, let win = active.window {
      let p = CGPoint(x: 150, y: 100)
      active.mouseDown(with: NSEvent.mouseEvent(with: .leftMouseDown, location: active.convert(p, to: nil),
        modifierFlags: [], timestamp: 0, windowNumber: win.windowNumber, context: nil,
        eventNumber: 1, clickCount: 1, pressure: 1)!)
      active.mouseUp(with: NSEvent.mouseEvent(with: .leftMouseUp, location: active.convert(p, to: nil),
        modifierFlags: [], timestamp: 0, windowNumber: win.windowNumber, context: nil,
        eventNumber: 1, clickCount: 1, pressure: 1)!)
      precondition(active.selection != nil && !active.canSwitchDisplays)
    }
    precondition(NSApp.windows.filter { $0.isVisible && $0.contentView is SnipView }.count == 1)
    if let win = shown.first {
      win.sendEvent(NSEvent.keyEvent(with:.keyDown,location:.zero,modifierFlags:[],timestamp:0,
        windowNumber:win.windowNumber,context:nil,characters:"\u{1b}",charactersIgnoringModifiers:"\u{1b}",
        isARepeat:false,keyCode:53)!)
    }
    let dualValue = await dualResult.value
    precondition(dualValue == nil && NSApp.windows.filter { $0.isVisible && $0.contentView is SnipView }.isEmpty)
    print("PASS · actual classic dual-display session orders only its target overlay and cleans up")


    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    for (label, expected) in [("复制 ⌘C", "copy"), ("贴图", "pin"), ("保存", "save")] {
      let picker=SnipCapture(preferPin:true,folder:folder,board:board)
      let work=Task { await picker.select([snapshot]) }
      try await Task.sleep(for:.milliseconds(100))
      let v=NSApp.windows.filter { $0.isVisible }.compactMap { $0.contentView as? SnipView }.first!
      let w=v.window!
      func e(_ kind:NSEvent.EventType,_ p:CGPoint)->NSEvent {
        NSEvent.mouseEvent(with:kind,location:v.convert(p,to:nil),modifierFlags:[],timestamp:0,windowNumber:w.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:1)!
      }
      let p=CGPoint(x:150,y:100);v.mouseDown(with:e(.leftMouseDown,p));v.mouseUp(with:e(.leftMouseUp,p))
      let generation = board.changeCount
      let url = folder.appendingPathComponent("test-\(UUID()).png")
      if expected == "save" {
        // Simulate the save panel accepting a URL. No event loop turn is
        // needed to inject a screen change during the pending encoding task.
        v.onFinish(.save(url))
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
      } else {
        findButton(label,in:v)!.performClick(nil)
      }
      if expected == "copy" {
        board.clearContents()
        precondition(board.setString("newer", forType: .string))
      }
      guard let output=await work.value else {fatalError("No destination: \(expected)")}
      switch output.destination {
      case .copy:
        precondition(expected=="copy" && output.tiff != nil && output.copyGeneration == generation)
        precondition(!ScreenshotMarkup.write(png: output.data, tiff: output.tiff, to: board,
                                             ifUnchangedSince: output.copyGeneration))
        precondition(board.string(forType: .string) == "newer")
      case .save(let target): precondition(expected == "save" && target == url)
      case .pin:precondition(expected=="pin" && output.tiff == nil)
      default:fatalError("Wrong destination")
      }
      precondition(NSBitmapImageRep(data:output.data)!.pixelsWide==640)
    }
    print("PASS · actual copy/pin toolbar actions return cropped PNG (no user clipboard changes)")
    print("PASS · submitted save survives screen changes, delayed copy preserves newer content")

    if CommandLine.arguments.contains("--save-smoke") {
      let picker=SnipCapture(preferPin:false,folder:folder)
      let work=Task { await picker.select([snapshot]) }
      try await Task.sleep(for:.milliseconds(100))
      let v=NSApp.windows.filter { $0.isVisible }.compactMap { $0.contentView as? SnipView }.first!
      let w=v.window!
      let p=CGPoint(x:150,y:100)
      for type in [NSEvent.EventType.leftMouseDown,.leftMouseUp] {
        let event=NSEvent.mouseEvent(with:type,location:v.convert(p,to:nil),modifierFlags:[],timestamp:0,
          windowNumber:w.windowNumber,context:nil,eventNumber:0,clickCount:1,pressure:1)!
        if type == .leftMouseDown { v.mouseDown(with:event) } else { v.mouseUp(with:event) }
      }
      findButton("保存",in:v)!.performClick(nil)
      try await Task.sleep(for:.milliseconds(500))
      guard let panel=NSApp.windows.compactMap({$0 as? NSSavePanel}).first(where:{$0.isVisible}) else {fatalError("Save panel not visible")}
      precondition(!w.isVisible && panel.nameFieldStringValue.hasSuffix(".png"))
      panel.cancel(nil)
      try await Task.sleep(for:.milliseconds(400));precondition(w.isVisible && v.document != nil)
      picker.abort();let output=await work.value;precondition(output==nil)
      print("PASS · actual save picker opens, dismiss restores frozen selection and cancellation leaves no output")
    }

    // Optional real ScreenCaptureKit smoke uses only its own synthetic window.
    if CommandLine.arguments.contains("--capture-smoke") {
      guard CGPreflightScreenCaptureAccess() else { throw NSError(domain:"Screen capture not permitted",code:1) }
      NSApp.setActivationPolicy(.regular)
      let win=NSWindow(contentRect:CGRect(x:100,y:100,width:400,height:300),styleMask:[.titled],backing:.buffered,defer:false)
      win.title="Islet Synthetic Screenshot QA";win.isReleasedWhenClosed=false;win.backgroundColor = .systemBlue;win.makeKeyAndOrderFront(nil)
      NSApp.activate(ignoringOtherApps:true);defer{win.close()}
      try await Task.sleep(for:.milliseconds(500))
      let content=try await SCShareableContent.excludingDesktopWindows(true,onScreenWindowsOnly:true)
      guard let own=content.windows.first(where:{$0.windowID==UInt32(win.windowNumber) && $0.owningApplication?.processID==ProcessInfo.processInfo.processIdentifier}) else { throw NSError(domain:"Synthetic window not shareable",code:2) }
      let filter=SCContentFilter(desktopIndependentWindow:own), config=SCStreamConfiguration()
      config.width=400;config.height=300;config.showsCursor=false
      let image=try await SCScreenshotManager.captureImage(contentFilter:filter,configuration:config)
      precondition(image.width==400 && image.height==300)
      print("PASS · native ScreenCaptureKit screenshot of synthetic window only")
      guard let display=content.displays.first(where:{$0.displayID == (win.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? UInt32)}) else {throw NSError(domain:"Fixture display missing",code:3)}
      let displayFilter=SCContentFilter(display:display,including:[own]); displayFilter.includeMenuBar=false
      let cfg=SCStreamConfiguration();cfg.width=display.width;cfg.height=display.height;cfg.showsCursor=false
      let full=try await SCScreenshotManager.captureImage(contentFilter:displayFilter,configuration:cfg)
      precondition(full.width==display.width && full.height==display.height)
      print("PASS · native display screenshot filter restricted to synthetic content")
    }
  }
}
