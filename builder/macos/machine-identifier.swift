// Prints a new Virtualization framework machine identifier for a macOS guest, base64-encoded.
// A copy that gets one boots as a different Mac (new ECID-derived identity); its hardware model stays the same.
import Foundation
import Virtualization
print(VZMacMachineIdentifier().dataRepresentation.base64EncodedString())
