import CoreAudio
import Foundation

public struct MicrophoneDevice: Identifiable, Hashable {
  public let id: String
  public let name: String
}

public enum MicrophoneDevices {
  public static func selectedUID() throws -> String {
    if let uid = DictationSettings.microphoneUID {
      try requireAvailable(uid)
      return uid
    }

    guard let id = defaultInputID(), hasInput(id),
      let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID)
    else { throw DictationError.invalidAudio("No default microphone is available. Select a microphone in Dictation settings.") }
    return uid
  }

  static func defaultInputID() -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultInputDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    var id = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
      id != kAudioObjectUnknown
    else { return nil }
    return id
  }

  @discardableResult
  public static func requireAvailable(_ uid: String) throws -> AudioDeviceID {
    guard let deviceID = audioID(for: uid) else {
      throw DictationError.invalidAudio("The selected microphone is unavailable. Reconnect it or select another in Dictation settings and start a new recording.")
    }
    return deviceID
  }

  public static func available() -> [MicrophoneDevice] {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDevices,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
    else { return [] }

    let count = Int(size) / MemoryLayout<AudioDeviceID>.size
    var ids = [AudioDeviceID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(
      AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
    else { return [] }

    return ids.compactMap { id in
      guard hasInput(id), let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
        let name = stringProperty(id, selector: kAudioObjectPropertyName)
      else { return nil }
      return MicrophoneDevice(id: uid, name: name)
    }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  static func audioID(for uid: String) -> AudioDeviceID? {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var uidValue: CFString = uid as CFString
    var id = AudioDeviceID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioDeviceID>.size)
    let status = withUnsafePointer(to: &uidValue) { pointer in
      AudioObjectGetPropertyData(
        AudioObjectID(kAudioObjectSystemObject), &address,
        UInt32(MemoryLayout<CFString>.size), pointer, &size, &id)
    }
    guard status == noErr, id != kAudioObjectUnknown, hasInput(id) else { return nil }
    address.mSelector = kAudioDevicePropertyDeviceIsAlive
    var alive: UInt32 = 0
    size = UInt32(MemoryLayout<UInt32>.size)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &alive) == noErr, alive != 0
    else { return nil }
    return id
  }

  private static func hasInput(_ id: AudioDeviceID) -> Bool {
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioDevicePropertyStreamConfiguration,
      mScope: kAudioDevicePropertyScopeInput,
      mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr,
      size >= MemoryLayout<AudioBufferList>.size
    else { return false }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return false }
    let buffers = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return buffers.contains { $0.mNumberChannels > 0 }
  }

  private static func stringProperty(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
    var address = AudioObjectPropertyAddress(
      mSelector: selector,
      mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain
    )
    var value: CFString = "" as CFString
    var size = UInt32(MemoryLayout<CFString>.size)
    let status = withUnsafeMutablePointer(to: &value) { pointer in
      AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer)
    }
    guard status == noErr else { return nil }
    return value as String
  }
}
