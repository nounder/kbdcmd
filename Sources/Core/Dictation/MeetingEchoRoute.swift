import AppKit
import CoreAudio
import Darwin
import Foundation

public struct MeetingEchoRoute: Codable, Equatable, Hashable, Sendable {
  public let microphoneUID: String
  public let outputUID: String
  public let outputDataSource: UInt32?

  /// Resolves a single active physical output used by the selected app. This
  /// returns nil until the app has an active output stream and its route can
  /// be attributed to the app or one of its helpers.
  public static func current(application: NSRunningApplication, microphoneUID: String) -> Self? {
    guard !application.isTerminated, MicrophoneDevices.audioID(for: microphoneUID) != nil,
      let output = activeOutput(of: application),
      read(kAudioDevicePropertyDeviceIsAlive, of: output, zero: UInt32(0)) == 1,
      let transport = read(kAudioDevicePropertyTransportType, of: output, zero: UInt32(0)),
      physicalTransports.contains(transport),
      let outputUID = string(kAudioDevicePropertyDeviceUID, of: output), !outputUID.isEmpty
    else { return nil }

    var address = propertyAddress(kAudioDevicePropertyDataSource, scope: kAudioObjectPropertyScopeOutput)
    let dataSource: UInt32?
    if AudioObjectHasProperty(output, &address) {
      guard let source = read(kAudioDevicePropertyDataSource, of: output,
        scope: kAudioObjectPropertyScopeOutput, zero: UInt32(0))
      else { return nil }
      dataSource = source
    } else {
      dataSource = nil
    }
    guard !application.isTerminated,
      let running = NSRunningApplication(processIdentifier: application.processIdentifier),
      running == application, running.launchDate == application.launchDate
    else { return nil }
    return Self(microphoneUID: microphoneUID, outputUID: outputUID, outputDataSource: dataSource)
  }

  private static let physicalTransports: Set<UInt32> = [
    kAudioDeviceTransportTypeBuiltIn, kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeBluetooth,
    kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort,
    kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypePCI, kAudioDeviceTransportTypeFireWire,
  ]

  private enum Ownership {
    case selected, unrelated, ambiguous
  }

  private static func activeOutput(of application: NSRunningApplication) -> AudioDeviceID? {
    guard let processes = objectIDs(kAudioHardwarePropertyProcessObjectList,
      of: AudioObjectID(kAudioObjectSystemObject))
    else { return nil }

    let bundlePath = application.bundleURL?.standardizedFileURL.resolvingSymlinksInPath().path
    var outputs = Set<AudioDeviceID>()
    for process in processes {
      guard let running = read(kAudioProcessPropertyIsRunningOutput, of: process, zero: UInt32(0))
      else { return nil }
      guard running == 1 else { continue }
      guard let pid = read(kAudioProcessPropertyPID, of: process, zero: pid_t(0)), pid > 0 else { return nil }
      switch ownership(of: pid, audioProcess: process, application: application, bundlePath: bundlePath) {
      case .unrelated:
        continue
      case .ambiguous:
        return nil
      case .selected:
        guard let devices = objectIDs(kAudioProcessPropertyDevices, of: process,
          scope: kAudioObjectPropertyScopeOutput), !devices.isEmpty
        else { return nil }
        outputs.formUnion(devices)
        guard outputs.count == 1 else { return nil }
      }
    }
    return outputs.first
  }

  private static func ownership(
    of pid: pid_t, audioProcess: AudioObjectID, application: NSRunningApplication, bundlePath: String?
  ) -> Ownership {
    let applicationPID = application.processIdentifier
    if pid == applicationPID { return .selected }

    let executable = executablePath(of: pid)
    let isInsideBundle = bundlePath.map { executable?.hasPrefix($0 + "/") ?? false } ?? false
    // Chromium-based apps can play audio through a utility process. Check
    // ancestry as well as the bundle path in case two instances share a bundle.
    let isChild = isDescendant(pid, of: applicationPID)
    if isInsideBundle && isChild { return .selected }
    if isInsideBundle || isChild { return .ambiguous }

    if executable == nil, let applicationID = application.bundleIdentifier,
      let processID = string(kAudioProcessPropertyBundleID, of: audioProcess),
      processID == applicationID || processID.hasPrefix(applicationID + ".helper")
    {
      return .ambiguous
    }
    return .unrelated
  }

  private static func executablePath(of pid: pid_t) -> String? {
    // Darwin defines PROC_PIDPATHINFO_MAXSIZE as 4 * MAXPATHLEN.
    var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let capacity = UInt32(path.count)
    guard proc_pidpath(pid, &path, capacity) > 0, let executable = String(validatingUTF8: path)
    else { return nil }
    return URL(fileURLWithPath: executable).standardizedFileURL.resolvingSymlinksInPath().path
  }

  private static func isDescendant(_ child: pid_t, of ancestor: pid_t) -> Bool {
    var current = child
    let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
    for _ in 0..<32 {
      var process = proc_bsdshortinfo()
      guard proc_pidinfo(current, PROC_PIDT_SHORTBSDINFO, 0, &process, size) == size,
        let parent = pid_t(exactly: process.pbsi_ppid), parent > 1, parent != current
      else { return false }
      if parent == ancestor { return true }
      current = parent
    }
    return false
  }

  private static func propertyAddress(
    _ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
  ) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
  }

  private static func read<Value: FixedWidthInteger>(
    _ selector: AudioObjectPropertySelector, of object: AudioObjectID,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, zero: Value
  ) -> Value? {
    var address = propertyAddress(selector, scope: scope)
    var value = zero
    let expectedSize = UInt32(MemoryLayout<Value>.size)
    var size = expectedSize
    let status = withUnsafeMutableBytes(of: &value) { bytes in
      AudioObjectGetPropertyData(object, &address, 0, nil, &size, bytes.baseAddress!)
    }
    return status == noErr && size == expectedSize ? value : nil
  }

  private static func string(_ selector: AudioObjectPropertySelector, of object: AudioObjectID) -> String? {
    var address = propertyAddress(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout.size(ofValue: value))
    let status = AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
    guard status == noErr, let value else { return nil }
    return value.takeRetainedValue() as String
  }

  private static func objectIDs(
    _ selector: AudioObjectPropertySelector, of object: AudioObjectID,
    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal
  ) -> [AudioObjectID]? {
    var address = propertyAddress(selector, scope: scope)
    let stride = UInt32(MemoryLayout<AudioObjectID>.stride)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr,
      size.isMultiple(of: stride)
    else { return nil }
    guard size > 0 else { return [] }
    let capacity = size
    var objects = [AudioObjectID](repeating: kAudioObjectUnknown, count: Int(size / stride))
    let status = objects.withUnsafeMutableBytes { bytes in
      AudioObjectGetPropertyData(object, &address, 0, nil, &size, bytes.baseAddress!)
    }
    guard status == noErr, size <= capacity, size.isMultiple(of: stride) else { return nil }
    let result = Array(objects.prefix(Int(size / stride)))
    return result.contains(kAudioObjectUnknown) ? nil : result
  }
}
