import Foundation

/// 3.1.2 — was the phone asleep at some time between two readings of its clocks?
///
/// The tunnel's engine measures a line by a request through it and a time limit. A phone that goes to sleep under such a
/// measurement freezes it: the answer waits in the dark with everything else, and what the engine reads when the phone wakes
/// is a time limit that ran out — the "failure" of a line that was never really asked. Until 3.1.1 that failure counted like
/// any other: a failover, a search, a report to the box of a line that had done nothing wrong.
///
/// Two signs, either is enough:
///  - the system said so: a sleep was announced since the measurement began (`sleeps` moved), or one is announced now;
///  - the clocks say so: the engine's clock (`mono`, the time the system has been awake) stands still while the phone sleeps
///    and the wall clock goes on, so a stretch in which the wall clock ran ahead of it by more than `slack` held a sleep,
///    whether or not anything announced it.
/// A measurement the phone slept under is no measurement: nothing is recorded, nothing is held against a line, and what asked
/// for it asks again when the phone is awake. A wall clock that is set forward under a measurement reads as a sleep too: that
/// measurement is taken again, which costs nothing. Pure.
public struct SleepWatch: Equatable {
    /// How far the wall clock may run ahead of the awake clock before the stretch counts as slept through. The two are read one
    /// after the other, and a wall clock is corrected now and then by a fraction of a second: one second is clear of both.
    public static let slack: Double = 1

    public let wall: Double     // seconds since 1970 when the measurement began
    public let mono: Double     // the awake clock then
    public let sleeps: Int      // the sleeps announced until then

    public init(wall: Double, mono: Double, sleeps: Int) {
        self.wall = wall; self.mono = mono; self.sleeps = sleeps
    }

    /// Did the phone sleep between the start and now? `asleepNow`: a sleep has been announced and no wake since.
    public func slept(wall: Double, mono: Double, sleeps: Int, asleepNow: Bool) -> Bool {
        if asleepNow || sleeps != self.sleeps { return true }
        return (wall - self.wall) - (mono - self.mono) > SleepWatch.slack
    }
}
