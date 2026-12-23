// The root Package.swift's VigilServer depends on this, so it is compiled first: without the trait VigilServer has none of
// its packages, and its own first error would be a module that is not found, which names no trait.
#if !Server
  #error(
    "VigilServer comes with the trait Server of vigil's package, which is off here. In your Package.swift write: .package(url: \"https://github.com/at-least/vigil\", exact: \"<version>\", traits: [\"Server\"]) for a server; an app takes the product VigilSDK instead; in vigil's own repository, build with: swift build --target VigilServer --traits Server"
  )
#endif
