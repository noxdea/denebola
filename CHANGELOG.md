# Changelog

## Unreleased

- Keep grapheme clusters whole when an edit changes how the following chunk continues, such as typing half a flag before other flags. `Rope#next_grapheme_offset` and `Rope#previous_grapheme_offset` could stop inside such a cluster.
- Raise `RangeError` when a range passed to `LazyRope#byteslice` or `LazyRope#materialize` splits a character, as `Rope#byteslice` does. It was an `ArgumentError` about invalid text.

## 0.4.2 — 2026-12-28

- Build large sheets in less than half the time. The index for partial summaries is built only when many summaries need it, and the others read the cells.
- Write the edits of `Rope#apply_edits` that fall into the same chunks together. 100,000 edits take a thirtieth of the time.

## 0.4.1 — 2026-12-24

- Keep rope chunks evenly filled, so typing at one position no longer leaves a one-byte chunk per edit.
- Apply large edit batches up to 25 times faster and build non-ASCII ropes about 7 times faster.
- Stop ropes from retaining the complete source string.
- Make `LazyRope` edits about 80 times faster on files with many lines, and rescan at most 64 KiB before an edit instead of a complete chunk. Views returned by `apply_edits` keep the index before their first change.
- Speed up line indexes, positions, and UTF-16 conversions of non-ASCII and CRLF text.
- Fix partial `Sheet` summaries that ignored existing cells after inserting columns into a single-column sheet.
- Fix `Sheet` keeping `1` when `set_many` replaced it with `1.0`, and partial summaries counting the previous class after `set`.
- Fix partial `Sheet` sums staying `NaN` or losing small values after a `NaN`, infinite, or very large cell was removed.
- Accept rounded float sums in `Sheet#check_invariants!`.
- Add `character_offset_at` and `offset_at_character` to `Rope` and `LazyRope` for converting between byte and codepoint offsets.
- Add `Rope#next_grapheme_offset` and `Rope#previous_grapheme_offset` for moving a cursor by whole grapheme clusters.
- Build the `Sheet` range index in bulk, making large `set_many` imports about 5 times faster.

## 0.4.0 — 2026-09-25

- Add a rope-backed buffer adapter for Zaniah CodeEditor.

## 0.3.0 — 2026-09-23

- Add persistent sparse two-dimensional sheets with range summaries.
- Add efficient batch writes for importing sparse or dense cell ranges.

## 0.2.2 — 2026-09-18

- Add persistent batched edits and bounded line-window access to `LazyRope`; related snapshots share one backing-file close lifecycle.

## 0.2.1 — 2026-09-16

- Keep same-offset batch edit ordering deterministic across ropes and anchors.
- Transform right-biased anchors after every insertion and replacement at their boundary.

## 0.2.0 — 2026-09-15

- Add `LazyRope` for bounded-memory access to very large UTF-8 files.
- Build line, character, and UTF-16 indexes incrementally.
- Keep edits as in-memory overlays while untouched bytes remain file-backed.
- Detect files changed or replaced after opening.

## 0.1.0 — 2026-09-10

- Initial release.
