//! The submit path's zones in the profiler (builds that are its client,
//! `larp_tracy::ON`; nothing otherwise): the title's queue calls and
//! present, the frame event wait, the layer's places around a submission
//! ([`enter`]), the stages of a submission one after another inside it
//! ([`submission`], [`to`]), and the waits and host calls inside those
//! ([`within`], [`host`]).
//!
//! A place entered is a zone until its guard goes; a stage is a zone from
//! its [`to`] until the next one or the end of the place it is in. A place
//! entered inside a stage is a zone inside the stage's, its own stages end
//! with it, and the stage goes on after it: zones end in the order they
//! began.
//! A reader of the trace finds the frames by "the title's present".

use std::cell::RefCell;
use larp_tracy::Zone;

/// A place or stage that has a zone.
#[derive(Clone, Copy)]
pub(crate) enum Place {
    // `Host::submit`, stage by stage.
    /// Waiting for the submission lock.
    Lock,
    /// `plan_card_order`.
    Plan,
    /// `late_blocked` and the settle or wait it asks for.
    Blocked,
    /// The sweep, with the settle made for it.
    Sweep,
    /// `make_waiting`, `shadow::preparing`.
    Begin,
    /// The one write-watch asking, its rechecks and the settles they ask for.
    AskOnce,
    /// `run_deferred` of each list (with its planned fills' wait).
    Steps,
    /// `prelude` of each list.
    Preludes,
    /// `Batch::flush`.
    Flush,
    /// `ask_once_end`, `take_snapshots`, the settle for card results.
    Snapshots,
    PiecesSend,
    TextureSend,
    SmallSend,
    /// The fed heap's queued copies (`heap_send`).
    HeapSend,
    /// `heapfeed::cut`: the wait for writes in place to land.
    HeapCut,
    /// Tile mappings of reserved buffers and the alias pool (`sparse::send`,
    /// `poolheap::send`).
    TileMaps,
    /// `texture_send`'s parts: the mip handles' copies (`mips_send`), the
    /// texture events' drain (uploads, and textures made for them), and the
    /// slots flipped to their textures (`mirror_now`) with the lingered ones.
    TexMips,
    /// Inside `mips_send`: its burst preparation and the textures looked up,
    /// made where new (`Hosted::texture`).
    TexMake,
    TexDrain,
    TexFlips,
    CardBefore,
    /// The host's `ExecuteCommandLists` of the lists, its `Signal`, the
    /// card clock's signal.
    Execute,
    /// After the send: the ranges the flight declares, until the return.
    After,
    /// A submission that is waited for: from its execute to the return.
    Sync,
    // Outside `Host::submit`.
    /// The title's `ExecuteCommandLists`, outside what is below.
    Queue,
    /// `execute_late` around its submission: joining the line of flights.
    Join,
    /// `execute_late` after the join: the settle or wait it asks for
    /// (fewer than 256 lists in the air; bottom-of-pipe writes).
    Most,
    /// `land`: landed flights' lists reset and kept.
    Land,
    /// `queue::release_held`, outside the submissions it makes.
    Release,
    /// The title's present, outside the above.
    Present,
    /// The title's queue `Signal`.
    Signal,
    /// The title's queue `Wait`.
    Wait,
    /// The frame event wait (`frame::wait`, sleeping to the tick).
    FrameWait,
}

/// A wait or host call inside a place ([`within`]).
#[derive(Clone, Copy)]
pub(crate) enum Kind {
    /// Waiting for flights to land, or for the card.
    Landings,
    /// Waiting for the submission lock outside a submission.
    Lock,
    /// A host call of the layer's own: list resets and closes,
    /// `ExecuteCommandLists`, `UpdateTileMappings`, signals.
    Host,
}

thread_local! {
    /// The zone of the stage this thread is in.
    static STAGE: RefCell<Option<Zone>> = const { RefCell::new(None) };
}

fn of(place: Place) -> Zone {
    use larp_tracy::location as at;
    if !larp_tracy::connected() {
        return Zone::off();
    }
    Zone::at(match place {
        Place::Lock => at!("submit: the submission lock"),
        Place::Plan => at!("submit: plan_card_order"),
        Place::Blocked => at!("submit: late_blocked"),
        Place::Sweep => at!("submit: sweep"),
        Place::Begin => at!("submit: make_waiting"),
        Place::AskOnce => at!("submit: the write-watch asking"),
        Place::Steps => at!("submit: steps (copies, refreshes, fills)"),
        Place::Preludes => at!("submit: preludes"),
        Place::Flush => at!("submit: flushes"),
        Place::Snapshots => at!("submit: snapshots"),
        Place::PiecesSend => at!("submit: pieces_send"),
        Place::TextureSend => at!("submit: texture_send"),
        Place::SmallSend => at!("submit: small_send"),
        Place::HeapSend => at!("submit: heap_send"),
        Place::HeapCut => at!("submit: heapfeed cut"),
        Place::TileMaps => at!("submit: tile mappings"),
        Place::TexMips => at!("submit: texture_send mips"),
        Place::TexMake => at!("submit: texture_send mips, textures made"),
        Place::TexDrain => at!("submit: texture_send drain"),
        Place::TexFlips => at!("submit: texture_send flips"),
        Place::CardBefore => at!("submit: card_before"),
        Place::Execute => at!("submit: execute and signal"),
        Place::After => at!("submit: after the send"),
        Place::Sync => at!("submit: waited-for submission"),
        Place::Queue => at!("the title's ExecuteCommandLists"),
        Place::Join => at!("execute_late: join the line"),
        Place::Most => at!("execute_late: the wait under 256 lists"),
        Place::Land => at!("land: lists reset"),
        Place::Release => at!("release_held"),
        Place::Present => at!("the title's present"),
        Place::Signal => at!("the title's queue Signal"),
        Place::Wait => at!("the title's queue Wait"),
        Place::FrameWait => at!("frame event wait"),
    })
}

/// A place's zone and the stage it interrupts, until the guard goes.
#[must_use]
pub(crate) struct Opened {
    zone: Option<Zone>,
    outer: Option<Zone>,
    /// A submission's guard: ends the stage timing ([`time_stage`]) when it
    /// goes, so the time until the next submission is no stage's.
    submission: bool,
}

/// In `place` until the guard goes.
pub(crate) fn enter(place: Place) -> Opened {
    if !larp_tracy::ON {
        return Opened { zone: None, outer: None, submission: false };
    }
    let zone = of(place);
    let outer = STAGE.with(|s| s.take());
    Opened { zone: Some(zone), outer, submission: false }
}

/// `Host::submit` until the guard goes: its first stage is the lock.
pub(crate) fn submission() -> Opened {
    // Its first stage is the wait for the submission lock.
    time_stage(Place::Lock);
    if !larp_tracy::ON {
        return Opened { zone: None, outer: None, submission: true };
    }
    let zone = larp_tracy::zone!("submission");
    let outer = STAGE.with(|s| s.replace(Some(of(Place::Lock))));
    Opened { zone: Some(zone), outer, submission: true }
}

impl Drop for Opened {
    fn drop(&mut self) {
        if self.submission {
            end_stage();
        }
        if !larp_tracy::ON {
            return;
        }
        // Its last stage, then itself, then the stage it interrupted
        // goes on: zones end in the order they began.
        drop(STAGE.with(|s| s.take()));
        drop(self.zone.take());
        let outer = self.outer.take();
        STAGE.with(|s| *s.borrow_mut() = outer);
    }
}

/// The submission stages timed for the hitch line ([`prep_taken`]): those
/// from the lock up to the card copies' sends, each ended by the next stage
/// inside the same submission.
const TIMED: [(Place, &str); 20] = [
    (Place::Lock, "lock"),
    (Place::Plan, "plan"),
    (Place::Blocked, "blocked"),
    (Place::Sweep, "sweep"),
    (Place::Begin, "begin"),
    (Place::AskOnce, "ask_once"),
    (Place::Steps, "steps"),
    (Place::Preludes, "preludes"),
    (Place::Flush, "flush"),
    (Place::Snapshots, "snapshots"),
    (Place::PiecesSend, "pieces_send"),
    (Place::TextureSend, "texture_send"),
    (Place::SmallSend, "small_send"),
    (Place::HeapSend, "heap_send"),
    (Place::HeapCut, "heap_cut"),
    (Place::TileMaps, "tile_maps"),
    (Place::TexMips, "tex_mips"),
    (Place::TexMake, "tex_make"),
    (Place::TexDrain, "tex_drain"),
    (Place::TexFlips, "tex_flips"),
];

/// [`PREP_US`]'s slot of `CardBefore`, after the [`TIMED`] stages.
const CARD_SLOT: usize = 20;

/// Microseconds in each [`TIMED`] stage (by its place's number, and
/// `CardBefore` at the end) since the last [`prep_taken`].
static PREP_US: [std::sync::atomic::AtomicU64; CARD_SLOT + 1] = [const { std::sync::atomic::AtomicU64::new(0) }; CARD_SLOT + 1];

thread_local! {
    /// The timed stage this thread is in and when it began.
    static TIMED_AT: std::cell::Cell<Option<(usize, std::time::Instant)>> = const { std::cell::Cell::new(None) };
}

/// The slot of [`PREP_US`] a place is timed in, if it is.
fn timed_slot(place: Place) -> Option<usize> {
    let n = place as usize;
    if n <= Place::TexFlips as usize {
        Some(n)
    } else if matches!(place, Place::CardBefore) {
        Some(CARD_SLOT)
    } else {
        None
    }
}

/// The stage's time since its start goes to its slot, and `place` starts.
/// Only while long frames are reported (`LARP_HITCH_MS`): a clock read per
/// stage, a dozen a submission.
fn time_stage(place: Place) {
    if !crate::host::hitch_enabled() {
        return;
    }
    let now = std::time::Instant::now();
    if let Some((slot, began)) = TIMED_AT.get() {
        PREP_US[slot].fetch_add(now.saturating_duration_since(began).as_micros() as u64, std::sync::atomic::Ordering::Relaxed);
    }
    TIMED_AT.set(timed_slot(place).map(|slot| (slot, now)));
}

/// The timed stage open on this thread, if any, ends now.
fn end_stage() {
    if let Some((slot, began)) = TIMED_AT.take() {
        PREP_US[slot].fetch_add(began.elapsed().as_micros() as u64, std::sync::atomic::Ordering::Relaxed);
    }
}

/// The submission stages' microseconds since the last call, taken (every
/// frame; [`prep_top`] names the longest when the frame was long).
pub(crate) fn prep_taken() -> [u64; CARD_SLOT + 1] {
    let us: [u64; CARD_SLOT + 1] = std::array::from_fn(|i| PREP_US[i].swap(0, std::sync::atomic::Ordering::Relaxed));
    for (total, v) in PREP_TOTAL_US.iter().zip(us) {
        total.fetch_add(v, std::sync::atomic::Ordering::Relaxed);
    }
    us
}

/// Every frame's [`prep_taken`], summed until [`prep_average`] takes them.
static PREP_TOTAL_US: [std::sync::atomic::AtomicU64; CARD_SLOT + 1] =
    [const { std::sync::atomic::AtomicU64::new(0) }; CARD_SLOT + 1];

/// The submission stages' milliseconds per frame over `frames`, longest
/// first, as `name:ms` with the sum first (`total:ms`); the stages under
/// 0.05 ms left out. Empty when nothing was timed (`LARP_HITCH_MS` unset).
pub(crate) fn prep_average(frames: f64) -> String {
    let us: [u64; CARD_SLOT + 1] = std::array::from_fn(|i| PREP_TOTAL_US[i].swap(0, std::sync::atomic::Ordering::Relaxed));
    prep_average_of(&us, frames)
}

fn prep_average_of(us: &[u64; CARD_SLOT + 1], frames: f64) -> String {
    if frames <= 0.0 || us.iter().all(|&v| v == 0) {
        return String::new();
    }
    let ms = |v: u64| v as f64 / 1e3 / frames;
    let mut named: Vec<(&str, u64)> =
        TIMED.iter().map(|&(p, name)| (name, us[p as usize])).chain([("card_before", us[CARD_SLOT])]).collect();
    named.sort_by_key(|&(_, v)| std::cmp::Reverse(v));
    let total: u64 = us.iter().sum();
    std::iter::once(format!("total:{:.2}", ms(total)))
        .chain(named.iter().filter(|&&(_, v)| ms(v) >= 0.05).map(|&(name, v)| format!("{name}:{:.2}", ms(v))))
        .collect::<Vec<_>>()
        .join(",")
}

/// The three longest stages of `us` as `name:ms`; empty when none took 1 ms.
pub(crate) fn prep_top(us: &[u64; CARD_SLOT + 1]) -> String {
    let mut named: Vec<(&str, u64)> =
        TIMED.iter().map(|&(p, name)| (name, us[p as usize])).chain([("card_before", us[CARD_SLOT])]).collect();
    named.sort_by_key(|&(_, v)| std::cmp::Reverse(v));
    named
        .iter()
        .take(3)
        .filter(|&&(_, v)| v >= 1000)
        .map(|&(name, v)| format!("{name}:{:.1}", v as f64 / 1e3))
        .collect::<Vec<_>>()
        .join(",")
}

/// The next stage of a submission (or the next part of a place).
pub(crate) fn to(place: Place) {
    time_stage(place);
    if !larp_tracy::ON {
        return;
    }
    drop(STAGE.with(|s| s.take()));
    let next = of(place);
    STAGE.with(|s| *s.borrow_mut() = Some(next));
}

/// A wait or host call, a zone until it goes.
pub(crate) fn within(kind: Kind) -> Zone {
    use larp_tracy::location as at;
    if !larp_tracy::connected() {
        return Zone::off();
    }
    Zone::at(match kind {
        Kind::Landings => at!("wait: landings or the card"),
        Kind::Lock => at!("wait: the submission lock"),
        Kind::Host => at!("host call"),
    })
}

/// `f`, a host call of the layer's own ([`Kind::Host`]).
pub(crate) fn host<R>(f: impl FnOnce() -> R) -> R {
    let _host = within(Kind::Host);
    f()
}

#[cfg(test)]
mod timed_tests {
    use super::{CARD_SLOT, Place, TIMED, prep_top, timed_slot};

    #[test]
    fn the_average_is_per_frame_longest_first_with_the_total() {
        let mut us = [0u64; CARD_SLOT + 1];
        us[Place::Preludes as usize] = 6000;
        us[Place::Steps as usize] = 2000;
        us[Place::Lock as usize] = 10;
        assert_eq!(super::prep_average_of(&us, 2.0), "total:4.00,preludes:3.00,steps:1.00");
        assert_eq!(super::prep_average_of(&[0; CARD_SLOT + 1], 2.0), "");
    }

    #[test]
    fn every_timed_stage_has_its_own_slot_in_place_order() {
        for (i, &(place, _)) in TIMED.iter().enumerate() {
            assert_eq!(timed_slot(place), Some(i));
        }
        assert_eq!(timed_slot(Place::CardBefore), Some(CARD_SLOT));
        assert_eq!(timed_slot(Place::Execute), None);
        assert_eq!(timed_slot(Place::FrameWait), None);
    }

    #[test]
    fn top_names_the_three_longest_over_a_millisecond() {
        let mut us = [0u64; CARD_SLOT + 1];
        us[Place::Steps as usize] = 12_300;
        us[Place::Flush as usize] = 8_100;
        us[CARD_SLOT] = 20_000;
        us[Place::Lock as usize] = 900;
        assert_eq!(prep_top(&us), "card_before:20.0,steps:12.3,flush:8.1");
        assert_eq!(prep_top(&[0; CARD_SLOT + 1]), "");
    }
}
