// swift-tools-version: 5.9
//
//  UNSUPPORTED — not distributed. Experimental reference code only; see
//  PathChangerCompanion/README.md. Not referenced by the macOS app build.
//

import PackageDescription

let package = Package(
    name: "PathChangerCompanion",
    platforms: [
        .iOS(.v17)
    ],
    products: [
        .executable(name: "PathChangerCompanion", targets: ["PathChangerCompanion"])
    ],
    targets: [
        .executableTarget(
            name: "PathChangerCompanion",
            path: "."
        )
    ]
)
