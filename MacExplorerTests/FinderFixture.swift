import Foundation
import Testing

@testable import MacExplorer

/// Finder's `StandardViewSettings` as exported from the developer's Mac
/// (`finderspec/finder-prefs.plist`): list part (both record formats), icon and gallery parts.
enum FinderFixture {
    static let standardViewSettingsXML = #"""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
          <key>ExtendedListViewSettingsV2</key>
          <dict>
            <key>calculateAllSizes</key><true/>
            <key>columns</key>
            <array>
              <dict><key>ascending</key><true/><key>identifier</key><string>name</string><key>visible</key><true/><key>width</key><integer>167</integer></dict>
              <dict><key>ascending</key><false/><key>identifier</key><string>ubiquity</string><key>visible</key><false/><key>width</key><integer>35</integer></dict>
              <dict><key>ascending</key><false/><key>identifier</key><string>dateModified</string><key>visible</key><true/><key>width</key><integer>181</integer></dict>
              <dict><key>ascending</key><false/><key>identifier</key><string>dateCreated</string><key>visible</key><false/><key>width</key><integer>181</integer></dict>
              <dict><key>ascending</key><false/><key>identifier</key><string>size</string><key>visible</key><true/><key>width</key><integer>97</integer></dict>
              <dict><key>ascending</key><true/><key>identifier</key><string>kind</string><key>visible</key><true/><key>width</key><integer>115</integer></dict>
              <dict><key>ascending</key><true/><key>identifier</key><string>label</string><key>visible</key><false/><key>width</key><integer>100</integer></dict>
              <dict><key>ascending</key><true/><key>identifier</key><string>version</string><key>visible</key><false/><key>width</key><integer>75</integer></dict>
              <dict><key>ascending</key><true/><key>identifier</key><string>comments</string><key>visible</key><false/><key>width</key><integer>300</integer></dict>
              <dict><key>ascending</key><false/><key>identifier</key><string>dateLastOpened</string><key>visible</key><false/><key>width</key><integer>187</integer></dict>
              <dict><key>ascending</key><false/><key>identifier</key><string>dateAdded</string><key>visible</key><false/><key>width</key><integer>181</integer></dict>
              <dict><key>ascending</key><false/><key>identifier</key><string>shareOwner</string><key>visible</key><false/><key>width</key><integer>210</integer></dict>
              <dict><key>ascending</key><false/><key>identifier</key><string>shareLastEditor</string><key>visible</key><false/><key>width</key><integer>210</integer></dict>
              <dict><key>ascending</key><false/><key>identifier</key><string>invitationStatus</string><key>visible</key><false/><key>width</key><integer>210</integer></dict>
            </array>
            <key>iconSize</key><real>16</real>
            <key>showIconPreview</key><true/>
            <key>sortColumn</key><string>size</string>
            <key>textSize</key><real>13</real>
            <key>useRelativeDates</key><true/>
            <key>viewOptionsVersion</key><integer>1</integer>
          </dict>
          <key>GalleryViewSettings</key>
          <dict><key>arrangeBy</key><string>name</string><key>iconSize</key><real>48</real><key>showIconPreview</key><true/><key>viewOptionsVersion</key><integer>1</integer></dict>
          <key>IconViewSettings</key>
          <dict>
            <key>arrangeBy</key><string>none</string>
            <key>backgroundColorBlue</key><real>1</real>
            <key>backgroundColorGreen</key><real>1</real>
            <key>backgroundColorRed</key><real>1</real>
            <key>backgroundType</key><integer>0</integer>
            <key>gridOffsetX</key><real>0.0</real>
            <key>gridOffsetY</key><real>0.0</real>
            <key>gridSpacing</key><real>100</real>
            <key>iconSize</key><real>512</real>
            <key>labelOnBottom</key><true/>
            <key>showIconPreview</key><true/>
            <key>showItemInfo</key><true/>
            <key>textSize</key><real>12</real>
            <key>viewOptionsVersion</key><integer>1</integer>
          </dict>
          <key>ListViewSettings</key>
          <dict>
            <key>calculateAllSizes</key><true/>
            <key>columns</key>
            <dict>
              <key>comments</key>
              <dict><key>ascending</key><true/><key>index</key><integer>7</integer><key>visible</key><false/><key>width</key><integer>300</integer></dict>
              <key>dateCreated</key>
              <dict><key>ascending</key><false/><key>index</key><integer>2</integer><key>visible</key><false/><key>width</key><integer>181</integer></dict>
              <key>dateLastOpened</key>
              <dict><key>ascending</key><false/><key>index</key><integer>8</integer><key>visible</key><false/><key>width</key><integer>187</integer></dict>
              <key>dateModified</key>
              <dict><key>ascending</key><false/><key>index</key><integer>1</integer><key>visible</key><true/><key>width</key><integer>181</integer></dict>
              <key>kind</key>
              <dict><key>ascending</key><true/><key>index</key><integer>4</integer><key>visible</key><true/><key>width</key><integer>115</integer></dict>
              <key>label</key>
              <dict><key>ascending</key><true/><key>index</key><integer>5</integer><key>visible</key><false/><key>width</key><integer>100</integer></dict>
              <key>name</key>
              <dict><key>ascending</key><true/><key>index</key><integer>0</integer><key>visible</key><true/><key>width</key><integer>167</integer></dict>
              <key>size</key>
              <dict><key>ascending</key><false/><key>index</key><integer>3</integer><key>visible</key><true/><key>width</key><integer>97</integer></dict>
              <key>version</key>
              <dict><key>ascending</key><true/><key>index</key><integer>6</integer><key>visible</key><false/><key>width</key><integer>75</integer></dict>
            </dict>
            <key>iconSize</key><real>16</real>
            <key>showIconPreview</key><true/>
            <key>sortColumn</key><string>size</string>
            <key>textSize</key><real>13</real>
            <key>useRelativeDates</key><true/>
            <key>viewOptionsVersion</key><integer>1</integer>
          </dict>
          <key>SettingsType</key><string>StandardViewSettings</string>
        </dict>
        </plist>
        """#

    static func standardViewSettings() throws -> [String: Any] {
        let object = try PropertyListSerialization.propertyList(
            from: Data(standardViewSettingsXML.utf8), options: [], format: nil)
        return try #require(object as? [String: Any])
    }
}
