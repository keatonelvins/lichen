// swift-tools-version: 6.4
import PackageDescription

let package = Package(
	name: "LichenKit",
	platforms: [
		.macOS(.v26),
		.iOS(.v26),
	],
	products: [
		.library(name: "LichenShared", targets: ["LichenShared"]),
		.library(name: "LichenCore", targets: ["LichenCore"]),
	],
	dependencies: [
		.package(url: "https://github.com/groue/GRDB.swift.git", exact: "7.12.1"),
	],
	targets: [
		.target(
			name: "LichenShared",
			exclude: ["Resources/README.md"],
			resources: [
				.copy("Resources/defuddle.full.js"),
				.copy("Resources/defuddle.LICENSE"),
			],
			swiftSettings: [
				.enableUpcomingFeature("NonisolatedNonsendingByDefault"),
			]
		),
		.target(
			name: "LichenCore",
			dependencies: [
				"LichenShared",
				.product(name: "GRDB", package: "GRDB.swift"),
			],
			swiftSettings: [
				.enableUpcomingFeature("NonisolatedNonsendingByDefault"),
			]
		),
		.testTarget(
			name: "LichenKitTests",
			dependencies: [
				"LichenShared",
				"LichenCore",
			],
			swiftSettings: [
				.enableUpcomingFeature("NonisolatedNonsendingByDefault"),
			]
		),
	]
)
