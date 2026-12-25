// VigilServer depends on this in both manifests that build it, so it is compiled first. In the root Package.swift the
// trait is off by default, and without it VigilServer has none of its packages: its own first error would be a module
// that is not found, which names no trait. In sdk/swift-server/Package.swift the trait is on by default.
#if !Server
  #error(
    "VigilServer comes with the trait Server of vigil's package, which is off here. In your Package.swift write: .package(url: \"https://github.com/at-least/vigil\", exact: \"<version>\", traits: [\"Server\"]) for a server; an app takes the product VigilSDK instead; in vigil's own repository, build with: cp sdk/swift-server/Package.resolved Package.resolved && swift build --target VigilServer --traits Server"
  )
#endif
