---
"client-sdk-swift": patch
---

The CocoaPods specs (`LiveKitClient` and the generated `LiveKitClient-XCFramework`) now declare Swift 5.9 and 6.2. CocoaPods compiles the SDK in Swift 6 mode by default, and in Swift 5 mode when the Podfile's `supports_swift_versions` excludes 6. LiveKitFFI is updated to 0.18.0, whose podspec keeps the FFI bindings in Swift 5 mode
