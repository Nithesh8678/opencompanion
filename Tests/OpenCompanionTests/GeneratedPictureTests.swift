import CompanionCore
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import OpenCompanion

@Suite(.serialized) struct GeneratedPictureTests {
  @Test(arguments: [
    "Generate an image of a lighthouse", "Please create a photorealistic picture of a harbor",
    "Could you draw me a picture of a sailboat?",
    "No screenshot. Paint a watercolor image of a coast.",
  ])
  func explicitImageRequestsDoNotCaptureTheScreenOrSendSelectedFiles(_ text: String) {
    let policy = ResponsePolicy.resolve(text: text, screenGuidanceEnabled: true)
    #expect(policy.route == .picture && !policy.permitsScreenEvidence && !policy.allowsNotebook)
    let input = ResponseInputPlan.resolve(
      policy: policy, voiceOnly: false, selectedContext: "PRIVATE SELECTED TEXT", evidence: nil,
      explicitManualEvidence: nil)
    #expect(!input.requiresFreshGuidanceCapture && input.image == nil && input.context.isEmpty)
  }

  @Test(arguments: [
    "Don't generate an image of a harbor", "How do I generate an image in this app?",
    "What is a picture?", "Can you make an image prompt for me?",
    "Repeat ‘generate a picture of a lighthouse’", "Generate an image of a boat. Text only.",
  ])
  func imageTerminologyAloneGrantsNoTool(_ text: String) {
    #expect(ResponsePolicy.resolve(text: text, screenGuidanceEnabled: true).route != .picture)
  }

  @Test func onlyDeicticPictureRequestsIncludePriorUserTopic() {
    let previous = "Explain the phases of the moon"
    #expect(
      GeneratedPicture.prompt(current: "Make a picture of that", previous: previous).contains(
        previous))
    #expect(
      !GeneratedPicture.prompt(current: "Generate an image of a boat", previous: previous).contains(
        previous))
  }

  @Test func confinesFileBackedImagesToTheExactThreadAndRejectsSymlinks() throws {
    let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let thread = UUID().uuidString
    let home = temporary.appendingPathComponent("home")
    let directory = home.appendingPathComponent("generated_images").appendingPathComponent(thread)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let image = directory.appendingPathComponent("test.png")
    let data = try raster()
    try data.write(to: image)
    #expect(
      try GeneratedPicture.readGeneratedFile(path: image.path, threadID: thread, codexHome: home)
        == data)
    let other = temporary.appendingPathComponent("other.png")
    try data.write(to: other)
    let linked = directory.appendingPathComponent("link.png")
    try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: other)
    for candidate in [linked.path, other.path, directory.path + "/../" + thread + "/test.png"] {
      #expect(throws: (any Error).self) {
        try GeneratedPicture.readGeneratedFile(path: candidate, threadID: thread, codexHome: home)
      }
    }
    let otherThread = UUID().uuidString
    let linkedThread = directory.deletingLastPathComponent().appendingPathComponent(otherThread)
    try FileManager.default.createSymbolicLink(at: linkedThread, withDestinationURL: directory)
    #expect(throws: (any Error).self) {
      try GeneratedPicture.readGeneratedFile(
        path: linkedThread.appendingPathComponent("test.png").path, threadID: otherThread,
        codexHome: home)
    }
    #expect(throws: (any Error).self) {
      try GeneratedPicture(encoded: Data("<svg/>".utf8), title: "")
    }
  }

  @Test(arguments: [
    "success", "unavailable", "wrong-item", "foreign-turn", "wrong-tool", "failed-turn",
    "text-only", "bad-raster",
  ])
  func providerRequiresTheOwnedToolItemAndConfirmedTurn(_ mode: String) async throws {
    let server = try fixture(mode)
    defer { try? FileManager.default.removeItem(at: server.deletingLastPathComponent()) }
    let provider = CodexProvider()
    do {
      let picture = try await provider.generatePicture(
        executable: server.path, model: "public-test", prompt: "Generate a blue dot",
        title: "Blue dot")
      #expect(mode == "success")
      let source = try #require(CGImageSourceCreateWithData(picture.pngData as CFData, nil))
      let frame = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
      #expect(frame.width == 9 && frame.height == 6 && picture.title == "Blue dot")
    } catch {
      if mode == "success" {
        Issue.record("Image generation failed: \(error.localizedDescription)")
      }
    }
    let calls = try String(contentsOfFile: server.path + ".calls", encoding: .utf8)
    #expect(calls.contains("modelProvider/capabilities/read"))
    #expect(calls.contains("turn/start") == (mode != "unavailable"))
  }

  @Test func cancellationDiscardsPixelsBeforeTurnConfirmation() async throws {
    let server = try fixture("wait")
    defer { try? FileManager.default.removeItem(at: server.deletingLastPathComponent()) }
    let task = Task {
      try await CodexProvider().generatePicture(
        executable: server.path, model: "public-test", prompt: "Generate a blue dot",
        title: "Blue dot")
    }
    defer { task.cancel() }
    let pending = server.path + ".waiting"
    for _ in 0..<500 where !FileManager.default.fileExists(atPath: pending) {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(FileManager.default.fileExists(atPath: pending))
    task.cancel()
    do {
      _ = try await task.value
      Issue.record("Cancelled image generation published an unconfirmed image.")
    } catch {
      #expect(error is CancellationError)
    }
  }

  @MainActor @Test(arguments: [true, false])
  func normalSendPresentsOnlyValidatedPixelsAndRecordsDisplayOutcome(_ canPresent: Bool)
    async throws
  {
    let server = try fixture("success")
    defer { try? FileManager.default.removeItem(at: server.deletingLastPathComponent()) }
    let model = AppModel(acceptanceMode: true, screenGuidanceEnabled: { true })
    defer { model.stop() }
    model.configuration.speechEnabled = false
    model.codexPath = server.path
    model.codexModel = "public-test"
    model.providerMode = "ChatGPT via Codex"
    model.setGuidanceModeArmed(true)
    model.selectedContext = "PRIVATE FILE"
    var failureCaption: String?
    model.onCursorTextPreview = { _, preview in failureCaption = preview.text; return true }
    var shown: GeneratedPicture?
    var dismissals = 0
    model.onGeneratedImage = { picture in
      shown = picture
      return canPresent
    }
    model.onDismissGeneratedImage = { dismissals += 1 }
    model.input = "Generate a picture of a boat"
    model.send()
    for _ in 0..<500 where model.busy { try await Task.sleep(for: .milliseconds(10)) }
    #expect(!model.busy && model.scene == nil && !model.guidanceRuntime.isActive)
    #expect(shown?.pngData.isEmpty == false)
    #expect((model.error == nil) == canPresent)
    if !canPresent { #expect(failureCaption?.contains("panel could not be shown") == true) }
    #expect(model.messages.contains { $0.text == "Your image is ready." } == canPresent)
    #expect(!model.messages.contains { $0.text.contains("iVBOR") })
    let before = dismissals
    model.newConversation()
    #expect(dismissals > before)
  }

  private func fixture(_ mode: String) throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let server = directory.appendingPathComponent("public-image-provider")
    try raster().write(to: directory.appendingPathComponent("image.png"))
    let source = """
      #!/usr/bin/env python3
      import json,sys,base64,pathlib
      root=pathlib.Path(__file__).parent
      mode="\(mode)"
      def emit(x): print(json.dumps(x),flush=True)
      for line in sys.stdin:
        req=json.loads(line); method=req.get('method')
        with open(__file__+'.calls','a') as log: print(method,file=log)
        def reply(x): emit({'id':req['id'],'result':x})
        def event(name,item,turn='turn-A'):
          emit({'method':name,'params':{'threadId':'thread-A','turnId':turn,'item':item}})
        if method=='initialize': reply({})
        elif method=='account/read': reply({'account':{'type':'chatgpt'}})
        elif method=='model/list': reply({'data':[{'model':'public-test','isDefault':True}]})
        elif method=='modelProvider/capabilities/read': reply({'imageGeneration':mode!='unavailable','webSearch':False})
        elif method=='config/read': reply({'layers':[{'config':{'mcp_servers':{'unused':{}},'plugins':{'unused':{}}}}]})
        elif method=='thread/start':
          p=req['params']; c=p['config']
          assert p['ephemeral'] and p['sandbox']=='read-only' and p['modelProvider']=='openai'
          assert not c['features']['shell_tool'] and not c['features']['apps'] and c['features']['image_generation']
          assert not c['mcp_servers']['unused']['enabled'] and not c['plugins']['unused']['enabled']
          reply({'thread':{'id':'thread-A'}})
        elif method=='turn/start':
          body=req['params']['input']; assert len(body)==1 and body[0]['type']=='text' and 'PRIVATE FILE' not in body[0]['text']
          reply({'turn':{'id':'turn-A'}})
          if mode!='text-only':
            event('item/started',{'type':'commandExecution' if mode=='wrong-tool' else 'imageGeneration','id':'image-A'})
            raw=(root/'image.png').read_bytes()
            done={'type':'imageGeneration','id':'image-B' if mode=='wrong-item' else 'image-A','status':'completed','result':base64.b64encode(b'garbage' if mode=='bad-raster' else raw).decode(),'inputImages':[]}
            event('item/completed',done,'another' if mode=='foreign-turn' else 'turn-A')
          if mode=='wait':
            pathlib.Path(__file__+'.waiting').touch()
            sys.stdin.readline()
          emit({'method':'turn/completed','params':{'threadId':'thread-A','turn':{'id':'turn-A','status':'failed' if mode=='failed-turn' else 'completed'}}})
      """
    try Data(source.utf8).write(to: server)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: server.path)
    return server
  }

  private func raster() throws -> Data {
    let context = try #require(
      CGContext(
        data: nil, width: 9, height: 6, bitsPerComponent: 8, bytesPerRow: 36,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 9, height: 6))
    let bytes = NSMutableData()
    let destination = try #require(
      CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
    #expect(CGImageDestinationFinalize(destination))
    return bytes as Data
  }
}
