---
"client-sdk-swift": patch
---

The CocoaPods specs (`LiveKitClient` and the generated `LiveKitClient-XCFramework`) now declare Swift 6.2, so CocoaPods compiles the SDK in Swift 6 mode. LiveKitFFI is updated to 0.18.0, whose podspec keeps the FFI bindings in Swift 5 mode
