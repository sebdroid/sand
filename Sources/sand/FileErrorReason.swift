import Foundation

func fileErrorReason(_ error: Error) -> String {
    let error = error as NSError
    if error.domain == NSCocoaErrorDomain, error.code == CocoaError.fileReadInapplicableStringEncoding.rawValue {
        return "not UTF-8 text"
    }
    if error.domain == NSPOSIXErrorDomain {
        return String(cString: strerror(Int32(error.code))).lowercased()
    }
    if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
        return String(cString: strerror(Int32(underlying.code))).lowercased()
    }
    return error.localizedDescription
}
