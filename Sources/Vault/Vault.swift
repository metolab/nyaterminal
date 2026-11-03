import COpenSSL
import Foundation

/// The OpenSSL this target is linked against.
public enum VaultBuildInfo {
    public static var cryptoVersion: String {
        String(cString: OpenSSL_version(OPENSSL_VERSION))
    }
}
