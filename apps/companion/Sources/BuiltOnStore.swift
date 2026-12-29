import Foundation

/// Whether a device's games can read a store that was built on the last one (GameStoreCompactor: kept archives with a
/// patch's blocks added). The Mac reads every such store back before it's sent, but only the game on the device can
/// say that it reads it too: when it can't, it quits with "installation is damaged" a few seconds in, and every
/// patch would do that again. So what the game says there is kept, and that device is sent stores packed whole from
/// then on (or the Mac's own files, when it has all of its games), as every device was before any archives were kept.
struct BuiltOnStore {
    let udid: String
    var defaults: UserDefaults = .standard

    private var sentKey: String { "builtOnStoreSent.\(udid)" }
    private var wholeKey: String { "packsWholeSince.\(udid)" }

    /// The store the device has, as last copied, is a built-on one.
    var isThere: Bool { defaults.bool(forKey: sentKey) }

    /// Since when the device is only sent stores packed whole; nil when its games read the others, as far as is known.
    var wholeSince: Date? { defaults.object(forKey: wholeKey) as? Date }

    /// The device has all of a store now.
    func sent(builtOn: Bool) {
        if builtOn { defaults.set(true, forKey: sentKey) } else { defaults.removeObject(forKey: sentKey) }
    }

    enum Next { case sendsWhole, copyAgain }

    /// The game on the device said its data is damaged. A store packed whole that it can't read either wasn't damaged by
    /// building on another, so the device gets those again: whole ones would send it everything at every patch for nothing.
    func gameSaysDamaged(at date: Date = Date()) -> Next {
        guard isThere else {
            defaults.removeObject(forKey: wholeKey)
            return .copyAgain
        }
        // Said again before the next copy: a store packed since the first time will do.
        if wholeSince == nil { defaults.set(date, forKey: wholeKey) }
        return .sendsWhole
    }
}
