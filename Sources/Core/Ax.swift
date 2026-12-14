/**
 * From: https://github.com/nikitabobko/AeroSpace/blob/54ab5d8aaa02742932d2a51fd48f5a74ed481e8c/Sources/AppBundle/util/accessibility.swift
 */
import AppKit

@_silgen_name("_AXUIElementGetWindow")
@discardableResult
func _AXUIElementGetWindow(_ axUiElement: AXUIElement, _ id: inout CGWindowID) -> AXError

public protocol ReadableAttr {
  associatedtype T
  var getter: (AnyObject) -> T? { get }
  var key: String { get }
}

public protocol WritableAttr: ReadableAttr {
  var setter: (T) -> CFTypeRef? { get }
}

// Quick reference:
//
// // informational attributes
// kAXRoleAttribute
// kAXSubroleAttribute
// kAXRoleDescriptionAttribute
// kAXTitleAttribute
// kAXDescriptionAttribute
// kAXHelpAttribute
//
// // hierarchy or relationship attributes
// kAXParentAttribute
// kAXChildrenAttribute
// kAXSelectedChildrenAttribute
// kAXVisibleChildrenAttribute
// kAXWindowAttribute
// kAXTopLevelUIElementAttribute
// kAXTitleUIElementAttribute
// kAXServesAsTitleForUIElementsAttribute
// kAXLinkedUIElementsAttribute
// kAXSharedFocusElementsAttribute
//
// // visual state attributes
// kAXEnabledAttribute
// kAXFocusedAttribute
// kAXPositionAttribute
// kAXSizeAttribute
//
// // value attributes
// kAXValueAttribute
// kAXValueDescriptionAttribute
// kAXMinValueAttribute
// kAXMaxValueAttribute
// kAXValueIncrementAttribute
// kAXValueWrapsAttribute
// kAXAllowedValuesAttribute
//
// // text-specific attributes
// kAXSelectedTextAttribute
// kAXSelectedTextRangeAttribute
// kAXSelectedTextRangesAttribute
// kAXVisibleCharacterRangeAttribute
// kAXNumberOfCharactersAttribute
// kAXSharedTextUIElementsAttribute
// kAXSharedCharacterRangeAttribute
//
// // window, sheet, or drawer-specific attributes
// kAXMainAttribute
// kAXMinimizedAttribute
// kAXCloseButtonAttribute
// kAXZoomButtonAttribute
// kAXMinimizeButtonAttribute
// kAXToolbarButtonAttribute
// kAXProxyAttribute
// kAXGrowAreaAttribute
// kAXModalAttribute
// kAXDefaultButtonAttribute
// kAXCancelButtonAttribute
//
// // menu or menu item-specific attributes
// kAXMenuItemCmdCharAttribute
// kAXMenuItemCmdVirtualKeyAttribute
// kAXMenuItemCmdGlyphAttribute
// kAXMenuItemCmdModifiersAttribute
// kAXMenuItemMarkCharAttribute
// kAXMenuItemPrimaryUIElementAttribute
//
// // application element-specific attributes
// kAXMenuBarAttribute
// kAXWindowsAttribute
// kAXFrontmostAttribute
// kAXHiddenAttribute
// kAXMainWindowAttribute
// kAXFocusedWindowAttribute
// kAXFocusedUIElementAttribute
// kAXExtrasMenuBarAttribute
//
// // date/time-specific attributes
// kAXHourFieldAttribute
// kAXMinuteFieldAttribute
// kAXSecondFieldAttribute
// kAXAMPMFieldAttribute
// kAXDayFieldAttribute
// kAXMonthFieldAttribute
// kAXYearFieldAttribute
//
// // table, outline, or browser-specific attributes
// kAXRowsAttribute
// kAXVisibleRowsAttribute
// kAXSelectedRowsAttribute
// kAXColumnsAttribute
// kAXVisibleColumnsAttribute
// kAXSelectedColumnsAttribute
// kAXSortDirectionAttribute
// kAXColumnHeaderUIElementsAttribute
// kAXIndexAttribute
// kAXDisclosingAttribute
// kAXDisclosedRowsAttribute
// kAXDisclosedByRowAttribute
//
// // matte-specific attributes
// kAXMatteHoleAttribute
// kAXMatteContentUIElementAttribute
//
// // ruler-specific attributes
// kAXMarkerUIElementsAttribute
// kAXUnitsAttribute
// kAXUnitDescriptionAttribute
// kAXMarkerTypeAttribute
// kAXMarkerTypeDescriptionAttribute
//
// // miscellaneous or role-specific attributes
// kAXHorizontalScrollBarAttribute
// kAXVerticalScrollBarAttribute
// kAXOrientationAttribute
// kAXHeaderAttribute
// kAXEditedAttribute
// kAXTabsAttribute
// kAXOverflowButtonAttribute
// kAXFilenameAttribute
// kAXExpandedAttribute
// kAXSelectedAttribute
// kAXSplittersAttribute
// kAXContentsAttribute
// kAXNextContentsAttribute
// kAXPreviousContentsAttribute
// kAXDocumentAttribute
// kAXIncrementorAttribute
// kAXDecrementButtonAttribute
// kAXIncrementButtonAttribute
// kAXColumnTitleAttribute
// kAXURLAttribute
// kAXLabelUIElementsAttribute
// kAXLabelValueAttribute
// kAXShownMenuUIElementAttribute
// kAXIsApplicationRunningAttribute
// kAXFocusedApplicationAttribute
// kAXElementBusyAttribute
// kAXAlternateUIVisibleAttribute
public enum Ax {
  public struct ReadableAttrImpl<T>: ReadableAttr {
    public var key: String
    public var getter: (AnyObject) -> T?
  }

  public struct WritableAttrImpl<T>: WritableAttr {
    public var key: String
    public var getter: (AnyObject) -> T?
    public var setter: (T) -> CFTypeRef?
  }

  public static let titleAttr = WritableAttrImpl<String>(
    key: kAXTitleAttribute,
    getter: { $0 as? String },
    setter: { $0 as CFTypeRef }
  )
  public static let roleAttr = WritableAttrImpl<String>(
    key: kAXRoleAttribute,
    getter: { $0 as? String },
    setter: { $0 as CFTypeRef }
  )
  public static let subroleAttr = WritableAttrImpl<String>(
    key: kAXSubroleAttribute,
    getter: { $0 as? String },
    setter: { $0 as CFTypeRef }
  )
  public static let identifierAttr = ReadableAttrImpl<String>(
    key: kAXIdentifierAttribute,
    getter: { $0 as? String }
  )
  public static let modalAttr = ReadableAttrImpl<Bool>(
    key: kAXModalAttribute,
    getter: { $0 as? Bool }
  )
  public static let enabledAttr = ReadableAttrImpl<Bool>(
    key: kAXEnabledAttribute,
    getter: { $0 as? Bool }
  )
  static let numberOfCharactersAttr = ReadableAttrImpl<Int>(
    key: kAXNumberOfCharactersAttribute,
    getter: { $0 as? Int }
  )
  static let selectedTextRangeAttr = WritableAttrImpl<NSRange>(
    key: kAXSelectedTextRangeAttribute,
    getter: {
      guard let value = castToAXValue($0) else { return nil }
      var range = CFRange()
      guard AXValueGetValue(value, .cfRange, &range) else { return nil }
      return NSRange(location: range.location, length: range.length)
    },
    setter: {
      var range = CFRange(location: $0.location, length: $0.length)
      return AXValueCreate(.cfRange, &range)
    }
  )
  public static let enhancedUserInterfaceAttr = WritableAttrImpl<Bool>(
    key: "AXEnhancedUserInterface",
    getter: { $0 as? Bool },
    setter: { $0 as CFTypeRef }
  )
  public static let minimizedAttr = WritableAttrImpl<Bool>(
    key: kAXMinimizedAttribute,
    getter: { $0 as? Bool },
    setter: { $0 as CFTypeRef }
  )
  //static let minimizedAttr = ReadableAttrImpl<Bool>(
  //    key: kAXMinimizedAttribute,
  //    getter: { $0 as? Bool }
  //)
  public static let isFullscreenAttr = WritableAttrImpl<Bool>(
    key: "AXFullScreen",
    getter: { $0 as? Bool },
    setter: { $0 as CFTypeRef }
  )
  public static let isFocused = ReadableAttrImpl<Bool>(
    key: kAXFocusedAttribute,
    getter: { $0 as? Bool }
  )
  public static let isMainAttr = WritableAttrImpl<Bool>(
    key: kAXMainAttribute,
    getter: { $0 as? Bool },
    setter: { $0 as CFTypeRef }
  )
  public static let sizeAttr = WritableAttrImpl<CGSize>(
    key: kAXSizeAttribute,
    getter: {
      guard let value = castToAXValue($0) else { return nil }
      var raw: CGSize = .zero
      return AXValueGetValue(value, .cgSize, &raw) ? raw : nil
    },
    setter: {
      var size = $0
      return AXValueCreate(.cgSize, &size) as CFTypeRef
    }
  )
  public static let topLeftCornerAttr = WritableAttrImpl<CGPoint>(
    key: kAXPositionAttribute,
    getter: {
      guard let value = castToAXValue($0) else { return nil }
      var raw: CGPoint = .zero
      return AXValueGetValue(value, .cgPoint, &raw) ? raw : nil
    },
    setter: {
      var size = $0
      return AXValueCreate(.cgPoint, &size) as CFTypeRef
    }
  )
  /// Returns windows visible on all monitors
  /// If some windows are located on not active macOS Spaces then they won't be returned
  public static let windowsAttr = ReadableAttrImpl<[AXUIElement]>(
    key: kAXWindowsAttribute,
    getter: { ($0 as? NSArray)?.compactMap(tryGetWindow) }
  )
  public static let focusedWindowAttr = ReadableAttrImpl<AXUIElement>(
    key: kAXFocusedWindowAttribute,
    getter: tryGetWindow
  )
  static let focusedUIElementAttr = ReadableAttrImpl<AXUIElement>(
    key: kAXFocusedUIElementAttribute,
    getter: castToAXUIElement
  )
  //static let mainWindowAttr = ReadableAttrImpl<AXUIElement>(
  //    key: kAXMainWindowAttribute,
  //    getter: tryGetWindow
  //)
  public static let closeButtonAttr = ReadableAttrImpl<AXUIElement>(
    key: kAXCloseButtonAttribute,
    getter: castToAXUIElement
  )
  // Note! fullscreen is not the same as "zoom" (green plus)
  public static let fullscreenButtonAttr = ReadableAttrImpl<AXUIElement>(
    key: kAXFullScreenButtonAttribute,
    getter: castToAXUIElement
  )
  public static let zoomButtonAttr = ReadableAttrImpl<AXUIElement>(
    key: kAXZoomButtonAttribute,
    getter: castToAXUIElement
  )
  public static let minimizeButtonAttr = ReadableAttrImpl<AXUIElement>(
    key: kAXMinimizeButtonAttribute,
    getter: castToAXUIElement
  )
  //static let growAreaAttr = ReadableAttrImpl<AXUIElement>(
  //    key: kAXGrowAreaAttribute,
  //    getter: { ($0 as! AXUIElement) }
  //)
  
  // Optimized child traversal attributes - returns only visible elements in containers
  public static let visibleChildrenAttr = ReadableAttrImpl<[AXUIElement]>(
    key: kAXVisibleChildrenAttribute as String,
    getter: { ($0 as? NSArray)?.compactMap(castToAXUIElement) }
  )
  public static let visibleRowsAttr = ReadableAttrImpl<[AXUIElement]>(
    key: kAXVisibleRowsAttribute as String,
    getter: { ($0 as? NSArray)?.compactMap(castToAXUIElement) }
  )

  public static func setGlobalMessagingTimeout(_ seconds: Float) {
    AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), seconds)
  }
}

private func castToAXValue(_ any: AnyObject) -> AXValue? {
  guard CFGetTypeID(any) == AXValueGetTypeID() else { return nil }
  return (any as! AXValue)
}

private func castToAXUIElement(_ any: Any?) -> AXUIElement? {
  guard let any else { return nil }
  guard CFGetTypeID(any as CFTypeRef) == AXUIElementGetTypeID() else { return nil }
  return (any as! AXUIElement)
}

private func tryGetWindow(_ any: Any?) -> AXUIElement? {
  guard let potentialWindow = castToAXUIElement(any) else { return nil }
  // Filter out non-window objects (e.g. Finder's desktop)
  return potentialWindow.containingWindowId() != nil ? potentialWindow : nil
}

public extension AXUIElement {
  func get<Attr: ReadableAttr>(_ attr: Attr) -> Attr.T? {
    var raw: AnyObject?
    guard AXUIElementCopyAttributeValue(self, attr.key as CFString, &raw) == .success,
      let raw
    else { return nil }
    return attr.getter(raw)
  }

  @discardableResult func set<Attr: WritableAttr>(_ attr: Attr, _ value: Attr.T) -> Bool {
    guard let value = attr.setter(value) else { return false }
    return AXUIElementSetAttributeValue(self, attr.key as CFString, value) == .success
  }

  func containingWindowId() -> CGWindowID? {
    var cgWindowId = CGWindowID()
    return _AXUIElementGetWindow(self, &cgWindowId) == .success ? cgWindowId : nil
  }

  var center: CGPoint? {
    guard let topLeft = get(Ax.topLeftCornerAttr) else { return nil }
    guard let size = get(Ax.sizeAttr) else { return nil }
    return CGPoint(x: topLeft.x + size.width / 2, y: topLeft.y + size.height)
  }

  func raise() -> Bool {
    AXUIElementPerformAction(self, kAXRaiseAction as CFString) == AXError.success
  }
}
