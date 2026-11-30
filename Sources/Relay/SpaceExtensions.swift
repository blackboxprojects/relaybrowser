import SwiftUI

/// Fork: spaces whose pages load with no extension at all.
///
/// Extensions are the whole app's: one engine, every profile and space
/// (Profiles.swift says why). What can be chosen per space is whether its
/// tabs are handed to that engine when they are made, as a private tab is
/// not. A space switched off here gets none of any extension's scripts, the
/// layer Relay puts under them, or their blocking rules: its pages are only
/// the page and Relay's own. An extension's button still shows; on a tab of
/// such a space it finds nothing to work on.
///
/// The engine is given to a tab when its page view is made and cannot be
/// added or taken away after, so a change here reaches a tab the next time
/// it is opened, woken from sleep, or Relay starts.
enum SpaceExtensions {
    static let key = "fork.spaces.noExtensions"

    /// The spaces switched off, read from what is saved.
    static func off(in store: UserDefaults = Store.settings) -> Set<UUID> {
        Set((store.stringArray(forKey: key) ?? []).compactMap(UUID.init))
    }

    static func isOff(_ space: UUID, in store: UserDefaults = Store.settings) -> Bool {
        off(in: store).contains(space)
    }

    static func set(_ space: UUID, off: Bool, in store: UserDefaults = Store.settings) {
        var spaces = self.off(in: store)
        if off { spaces.insert(space) } else { spaces.remove(space) }
        store.set(spaces.map(\.uuidString).sorted(), forKey: key)
    }

    /// Whether a tab being made is handed to the extensions. A private tab
    /// only when an extension was let into private tabs, as before; any
    /// other unless its space is switched off.
    static func attaches(shy: Bool, letIntoPrivate: Bool, spaceOff: Bool) -> Bool {
        shy ? letIntoPrivate : !spaceOff
    }
}

/// Settings › Custom › Extensions by space.
struct SpaceExtensionsSettings: View {
    @State private var spaces = Spaces.read()
    @State private var off = SpaceExtensions.off()

    var body: some View {
        GroupBlock(title: "Extensions by space", icon: "puzzlepiece.extension") {
            Card {
                SettingRow(icon: "bolt", title: "Spaces without extensions",
                           detail: "A space switched off here loads its pages with no extension at all: nothing of Keeper's or any other's is put into them. Takes effect on tabs opened from then on, and on every tab after Relay restarts.") {
                    EmptyView()
                }
                ForEach(spaces) { space in
                    Rule()
                    SettingRow(icon: space.symbol, title: space.name,
                               detail: off.contains(space.id) ? "No extensions" : "Extensions run here") {
                        Switch(on: Binding(get: { !off.contains(space.id) }, set: { on in
                            SpaceExtensions.set(space.id, off: !on)
                            off = SpaceExtensions.off()
                        }))
                    }
                }
            }
        }
        .onAppear {
            spaces = Spaces.read()
            off = SpaceExtensions.off()
        }
    }
}
