// Top-level code, not `async @main`: with an async main on Swift 6.4.2, main-actor tasks started from JS callbacks never run.
// Host contract: set `globalThis.postCoreCommand` before instantiating; call `bicycleCoreHandle(json)` once `bicycleCoreReady`.

#if os(WASI)
import Base
import JavaScriptEventLoop
import JavaScriptKit
import WebRuntime

JavaScriptEventLoop.installGlobalExecutor()
// JavaScriptKit's executor has no timer stall: one `setTimeout` per long sleep.
WASITimers.slicing = false

/// Looked up on each call so the host can replace it and no JS object is captured by a `@Sendable` closure.
@Sendable func postCoreCommand(_ json: String) {
    guard let post = JSObject.global.postCoreCommand.function else {
        print("[core] postCoreCommand is not set; dropped: \(json.prefix(200))")
        return
    }
    _ = post(json)
}

let loop = CoreLoop(post: postCoreCommand) { host in
    AssembledEngine(host: host)
}
Trace.install(loop.host.tracer)
ProductEvents.install(loop.host.productEvents)
loop.start()

JSObject.global.bicycleCoreHandle = .object(JSClosure { arguments in
    guard let json = arguments.first?.string else { return .boolean(false) }
    loop.handle(json: json)
    return .boolean(true)
})
JSObject.global.bicycleCoreProtocolVersion = .number(Double(CoreProtocol.version))
JSObject.global.bicycleCoreReady = .boolean(true)
#else
print("BicycleCore is the WebAssembly entry; build it with scripts/build-wasm.sh")
#endif
