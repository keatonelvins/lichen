import Foundation

public enum LichenIdentifiers {
	#if DEBUG
	public static let bundleID = "com.keatonelvins.lichen.debug"
	public static let shareExtensionBundleID = "com.keatonelvins.lichen.debug.share"
	public static let appGroupID = "group.com.keatonelvins.lichen.debug"
	public static let keychainService = "com.keatonelvins.lichen.debug.auth"
	public static let databaseDirectoryName = "Lichen-Debug"
	#else
	public static let bundleID = "com.keatonelvins.lichen"
	public static let shareExtensionBundleID = "com.keatonelvins.lichen.share"
	public static let appGroupID = "group.com.keatonelvins.lichen"
	public static let keychainService = "com.keatonelvins.lichen.auth"
	public static let databaseDirectoryName = "Lichen"
	#endif

	public static let defaultBaseURL = URL(string: "https://lichen.keatonelvins.com")!
}
